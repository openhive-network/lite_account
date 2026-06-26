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
```

The schema, HAF context, custom_json id, and in-body `app` field are all `lite_account`
(the framework driver requires them equal). The resolver is registered under the DID
**method** `lite` (`did:lite:<name>`).

## Scope (M1 — authority layer first)

Implemented: the `register_account` op, the temporal lite authority tables
(`owner`/`posting` roles, polymorphic `(type,value)` key members — secp256k1 — and
`account_auths` delegation), and the recursive `lite` resolver (cross-type delegation
through the framework dispatcher).

Deferred to M2: `attest_post` + `content_hash` (instant-comment spec §A.4–A.6),
same-tx lazy registration, `update_authority`, additional proof-typed members, and the
hivemind attestation integration.

## Test

`tests/integration/test_lite_account.py` runs under the HAF test-tools harness against
a testnet HAF image. See `scripts/run_e2e_test.sh` (set `HAF_TESTNET_IMAGE`,
`HAF_SRC_DIR`, and `L2_FRAMEWORK_DIR`).
