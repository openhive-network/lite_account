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
same-tx lazy registration, `update_authority`, additional proof-typed members, and the
hivemind attestation integration.

## Test

`tests/integration/test_lite_account.py` runs under the HAF test-tools harness against
a testnet HAF image. See `scripts/run_e2e_test.sh` (set `HAF_TESTNET_IMAGE`,
`HAF_SRC_DIR`, and `L2_FRAMEWORK_DIR`).
