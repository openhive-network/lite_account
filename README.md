# lite_account — a lite-account HAF app on the L2 framework

Lite accounts are L2-native accounts (issue [hive/haf#214](https://gitlab.syncad.com/hive/haf/-/issues/214))
that are **not** L1 Hive accounts. They are identified by a DID `did:lite:<name>` and
carry the same expressive authority model as L1 accounts (per-role `weight_threshold`,
weighted key members, weighted account members that may delegate to any account type).

This is a **separate, optional app** that runs on top of the
[`l2_framework`](../l2_framework). The framework provides the L2-transaction envelope,
JCS digest, signer recovery, dedup/receipts, the generic consumer loop, and — crucially
— a **pluggable authority-resolver registry**. This app registers a resolver for the
DID method `lite`, so that `l2.resolve_authority('did:lite:<name>', …)` dispatches into
this app's recursive verifier over its own temporal authority tables.

## Dependencies

- A HAF instance built with the l2_framework crypto C functions
  (`hive.l2_transaction_digest` / `hive.l2_pubkey_to_bytea`).
- The **l2_framework app installed first** (schema/context `l2`): this app calls
  `l2.app_main`, `l2.setup_app_tables`, and `l2.register_resolver`.

## Install

```bash
# 1. install the framework (see l2_framework/scripts/install_app.sh), then:
scripts/install_app.sh --postgres-url=postgresql://haf_admin@haf:5432/haf_block_log
# options: --app-id=NAME (custom_json id, e.g. lite_account_test for a test namespace);
#          --start-block=NUMBER|head (first block to scan; only for a fresh deployment or a
#          new namespace -- earlier blocks are never processed. L1 authorities come from the
#          framework, which always syncs from genesis)
```

The schema, HAF context, custom_json id, and in-body `app` field are all `lite_account`
(the framework driver requires them equal). The resolver is registered under the DID
**method** `lite` (`did:lite:<name>`).

### Upgrading an installed node

Re-run `scripts/install_app.sh` with the same options (haf_api_node's `lite_account.yaml`
does this on every `docker compose up`). It keeps the existing context and data, replaces
the functions, and applies the schema upgrades listed in `db/lite_account.sql`. For
example, `lite_authority_key` gains `expires` and `meta` with `NULL` in existing rows, so
already-registered members stay unexpiring. Only an upgrade that is actually needed
changes anything. HAF refuses structure changes to registered tables while reversible
blocks are unrewound, so the installer first detaches the context. That rewinds the
context to its last irreversible block, and the app re-attaches it and reprocesses those
blocks on its next run. Re-running the installer on a current schema changes nothing.

The installer runs `db/lite_account.sql` in one transaction. An install stopped part-way
(SIGTERM/SIGINT) or failing leaves no context behind and exits non-zero (143 on SIGTERM,
130 on SIGINT), so a dependent service gated on its success does not start, and the next
run installs from scratch.

A context installed before it had synchronization stages (`hafd.contexts.stages` empty)
is handed one block per iteration, so a sync from far behind head crawls. HAF has no API
to change a context's stages, so the installer sets them directly (the same
`MASSIVE_PROCESSING` + `live` stages a fresh install creates: ranges of up to 10k blocks
while more than 101 blocks behind head). No reinstall or resync is needed; a running app
picks them up at its next iteration. The installer also opts the context into HAF's early
block processing where the HAF has it.

A change that adds a column or constraint to an existing table must add it to that
upgrade block as well. Changing only the `CREATE TABLE` never reaches an installed node.

## Scope (M1 — authority layer first)

Implemented: the `register_account` op, the temporal lite authority tables
(`owner`/`posting` roles, polymorphic `(type,value)` key members — secp256k1 — and
`account_auths` delegation), and the recursive `lite` resolver (cross-type delegation
through the framework dispatcher).

Name rule (consensus, enforced by `register_account`): a lite name must satisfy hived's
account-name grammar (`check_account_name`: 3–16 chars, dot-separated segments of at
least 3, letter first, letter/digit last, hyphens inside) and must not be the name of an
L1 account that exists as of the registration block, so a lite account can later be
carried over to L1 under the same name. The L1 check is fork-aware and independent of
the block range in flight (the context `accounts_view` joined with the framework's
block-stamped authority rows). Uniqueness is one-way: L1 does not know lite names, so an
L1 account of the same name may still appear later. Violations yield a `rejected` receipt.

Deferred to M2: `attest_post` + `content_hash` (instant-comment spec §A.4–A.6),
same-tx lazy registration, additional proof-typed members, and the hivemind attestation
integration.

## Authority members: expiry, provenance, self-removal

`update_authority` (`args: {name, role, authority}`) replaces the role's authority with
the supplied object as a new block-versioned version. A key member may carry two optional
fields, both part of the signed authority object and so of the version:

```
{ "member": { "type": "secp256k1", "value": "STM…" }, "weight": 1,
  "expires": "2027-01-21T12:00:00",
  "meta": { "kind": "device", "signer": "https://signer.hive.blog", "label": "Chrome on Mac" } }
```

- `expires` — UTC, seconds, no zone (the L2 `expiration` format). Refused on role
  `owner`, so an account can never lock itself out.
- `meta` — any JSON object of at most 2048 bytes in JCS (RFC 8785) form, stored verbatim
  and never interpreted. The client convention is `kind` (passkey / device / backup),
  `signer` (the signer origin) and `label`; never a credential id.

A malformed `expires` or `meta` (or either on an `account_auths` member) yields a
`rejected` receipt.

**Expiry is lazy**: nothing runs per block. The resolver counts a member only while the
time of the block it is evaluated at is before `expires`; an expired member contributes no
weight, and a role whose remaining members cannot meet its threshold is unsatisfiable
until an editor rotates it. The expired row stays open until the next rotation of the
role closes it, so the version history is exact. Renewal is a restatement of the member
set with a later `expires`; removal is a restatement without the key.

**Posting self-removal**: besides owner, a posting-signed `update_authority` on role
`posting` is accepted when it is exactly the current posting authority with the key
members whose keys signed removed (same `weight_threshold`, every other member identical
in weight, `expires` and `meta`, account members unchanged) — sign-out removes a device
key with that key alone. Any other posting-signed edit (an addition, a replacement, a
changed `expires` or threshold, removing a key that did not sign) yields an `auth_failed`
receipt and changes nothing. This uses the l2_framework's three-argument
`l2_apply(op, block_num, signer_keys)`; the refusal raised there is recorded as
`auth_failed` by this app's `process_blocks`.

**Read**: `lite_account.authority_view(name)` returns one row per current or historical
member: `role`, `member_type`, `public_key` (STM text; account members have
`member_type = 'account'` and `ref_did` instead), `weight`, `weight_threshold`,
`valid_from`, `valid_to`, `expires`, `meta`, `effective_until` (the earlier of the
rotation block's time and `expires`) and `active` (in the current version and not expired
at the time of the app's last processed block).

## Linking a graduated lite account

When a lite account graduates to an L1 account, `link` records which L1 account it became:

```
{ "method": "link", "args": { "name": "<lite name>", "account": "<L1 name>",
    "keys": { "owner": "STM…", "active": "STM…", "posting": "STM…", "memo": "STM…" } } }
```

- Authorized by the lite account's `owner` authority: the binding is permanent, so a
  posting (device) key cannot make it. Any other signer yields an `auth_failed` receipt.
- `keys` names the L1 account's public keys inside the signed payload. All four are
  required; a missing `keys` or role, or a malformed key, yields a `rejected` receipt.
- Applied only if the lite account exists, `account` is an existing L1 account as of
  the op's block (the same fork-aware check as the register-name rule), and the account
  is held by exactly those keys at that block: its owner, active and posting authorities
  are each `weight_threshold` 1 with the single key member `keys.<role>` of weight 1 and
  no account member, and its memo key is `keys.memo`. The authorities are read from the
  l2_framework's block-versioned mirror (`l2.authority_threshold` / `authority_key` /
  `authority_account`, memo included), so a link before a key rotation and one after it
  get different answers whatever the sync mode. Otherwise the receipt is `rejected`
  (`link target <account> is not held by the signed keys` for a key mismatch), so a link
  signed for one set of keys cannot bind an account a relay or gateway created with others.
- One binding per lite account. A second `link` is `rejected`, and the first binding stands.
- The lite identity stays valid. `did:lite:<name>` keeps resolving through its own keys,
  and `authority_view` is unchanged.

**Upgrade precondition**: the owner + `keys` rule applies at every block. Earlier
revisions applied a posting-signed `link` without `keys`, so a node re-indexing such a
link under this revision would refuse it. Before upgrading a node, confirm that no link
has been applied in the namespace it indexes:
`SELECT count(*) FROM lite_account.lite_accounts WHERE linked_account IS NOT NULL` must
return 0.

**Read**: `lite_account.linked_account(name)` returns `(account, block_num)`, the linked L1
account and the block of the link. It returns no row while the account is unlinked. The
binding is stored in `lite_accounts.linked_account` / `linked_block`, and an upgraded node
adds those columns with `NULL` (unlinked) in existing rows.

## Test

`tests/integration/test_lite_account.py` runs under the HAF test-tools harness against
a testnet HAF image. See `scripts/run_e2e_test.sh` (set `HAF_TESTNET_IMAGE`,
`HAF_SRC_DIR`, and `L2_FRAMEWORK_DIR`).
