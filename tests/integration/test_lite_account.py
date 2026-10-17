"""Testnet integration test for the lite_account app (M1 — authority layer).

Exercises the framework's pluggable resolver seam end to end: install the framework
(schema `l2`) and the lite_account app (schema `lite_account`), register lite
accounts via `register_account` L2 transactions carried in custom_json ops, drive
both loops, and assert that authority is verified through l2.resolve_authority —
which dispatches `did:lite:<name>` to the app's registered `lite` resolver.

Scenarios:
  single-key       : did:lite:soloacct, one posting key — right key passes, wrong fails;
                     owner role is separate from posting.
  multisig         : did:lite:msacct, 2-of-2 posting — one key fails, both pass.
  cross-type deleg : did:lite:delegacct posting delegates to an L1 account (did:hive:),
                     so the L1 account's posting key satisfies the lite authority via
                     recursion through the dispatcher (resolver seam working both ways).
  rejected         : names outside hived's account-name grammar (so they could never be
                     carried over to L1) and names of EXISTING L1 accounts yield a
                     'rejected' receipt (and no account); a dotted L1-style name is fine.
  name taken       : a second register_account for an existing lite name is rejected
                     and leaves the original account's keys in place.

register_account requires no L2 signature (L1-broadcaster-authorized, spec §A.3), so
the L2 txs carry an empty signatures list and are posted under the relay's L1 posting
auth.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path

import test_tools as tt
from schemas.operations.custom_json_operation import CustomJsonOperation
from sqlalchemy.sql import text

from haf_local_tools.haf_node.monolithic_workaround import apply_block_log_type_to_monolithic_workaround
from haf_local_tools.system.haf import connect_nodes

# This repo's own root, and the l2_framework checkout (lite_account is a consumer of the
# framework -- the framework must be installed first). Both come from env vars because
# run_e2e_test.sh COPIES this test out of the repo into the HAF tree, so __file__ no
# longer points inside this repo. LITE_ACCOUNT_DIR -> this repo; L2_FRAMEWORK_DIR -> the
# framework checkout (CI clones it). Both default to sibling dirs for in-place local runs.
REPO_ROOT = Path(os.getenv("LITE_ACCOUNT_DIR", Path(__file__).resolve().parents[2]))
L2_FRAMEWORK_DIR = Path(os.getenv("L2_FRAMEWORK_DIR", REPO_ROOT.parent / "l2_framework"))
SCHEMA = "lite_account"   # schema / HAF context (fixed)
# custom_json id (= in-body `app`); overridable so the test can run in a separate
# on-chain namespace (e.g. lite_account_test), exactly as a test deployment would.
APP = os.getenv("LITE_ACCOUNT_APP_ID", SCHEMA)


def l2_signed_fields(app: str, operations: list, expiration: str, nonce: str | None = None,
                     version: int = 1) -> dict:
    """The L2 digest input: the transaction without its signatures (framework §4.5)."""
    sf = {"app": app, "version": version, "operations": operations, "expiration": expiration}
    if nonce is not None:
        sf["nonce"] = nonce
    return sf


# --------------------------------------------------------------------------- #
# install / drive
# --------------------------------------------------------------------------- #
def install_apps(haf_node) -> None:
    """Install the l2_framework (schema `l2`) then the lite_account consumer."""
    url = haf_node.database_url
    subprocess.run([str(L2_FRAMEWORK_DIR / "scripts" / "install_app.sh"), f"--postgres-url={url}"], check=True)
    subprocess.run([str(REPO_ROOT / "scripts" / "install_app.sh"), f"--postgres-url={url}", f"--app-id={APP}"], check=True)


def _run_loop(url: str, schema: str, head: int) -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as f:
        f.write(f"SET search_path TO {schema}, hive, hafd, public;\n")
        f.write(f"CALL main('{schema}'::hive.context_name, {head});\n")
        path = f.name
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-f", path], check=True)


def drive_to_head(haf_node, head: int) -> None:
    # framework first (so any L1 authority a lite account delegates to is current),
    # then the lite_account loop.
    _run_loop(haf_node.database_url, "l2", head)
    _run_loop(haf_node.database_url, SCHEMA, head)


# --------------------------------------------------------------------------- #
# op / authority builders
# --------------------------------------------------------------------------- #
def key_member(stm_key: str, weight: int = 1) -> dict:
    return {"member": {"type": "secp256k1", "value": stm_key}, "weight": weight}


def authority(key_stm_keys: list[str], threshold: int = 1, account_auths: list | None = None) -> dict:
    return {"weight_threshold": threshold,
            "key_auths": [key_member(k) for k in key_stm_keys],
            "account_auths": account_auths or []}


def register_op(name: str, owner: dict, posting: dict) -> dict:
    return {"method": "register_account", "args": {"name": name, "owner": owner, "posting": posting}}


def register_tx(name: str, owner: dict, posting: dict, expiration: str) -> dict:
    """A register_account L2 tx with no L2 signature (L1-broadcaster-authorized)."""
    sf = l2_signed_fields(APP, [register_op(name, owner, posting)], expiration)
    return {**sf, "signatures": []}


def update_authority_op(name: str, role: str, auth: dict) -> dict:
    return {"method": "update_authority", "args": {"name": name, "role": role, "authority": auth}}


def create_key_type_op(role: str, editor_roles: list[str]) -> dict:
    return {"method": "create_new_key_type", "args": {"role": role, "editor_roles": editor_roles}}


def unsigned_tx(operations: list, expiration: str) -> dict:
    """An L2 tx with no signature (L1-broadcaster-authorized ops: register_account,
    create_new_key_type)."""
    return {**l2_signed_fields(APP, operations, expiration), "signatures": []}


def signer(wallet):
    """sign_digest(digest_hex, public_key) -> signature_hex via the wallet's beekeeper.
    The matching private key must already be imported into `wallet`."""
    from test_tools.__private.user_handles.get_implementation import get_implementation
    from test_tools.__private.wallet.wallet import Wallet
    beekeeper_wallet = get_implementation(wallet, Wallet).beekeeper_wallet

    def _sign(digest_hex: str, public_key: str) -> str:
        return beekeeper_wallet.sign_digest(sig_digest=digest_hex, key=public_key)
    return _sign


def signed_tx(session, sign, operations: list, expiration: str, signing_keys: list[str]) -> dict:
    """Build an L2 tx signed over its digest (computed by the same HAF C function the
    verifier uses, so signer and verifier agree on chain_id by construction)."""
    sf = l2_signed_fields(APP, operations, expiration)
    digest = session.execute(
        text("SELECT encode(hive.l2_transaction_digest(CAST(:sf AS jsonb), NULL), 'hex')"),
        {"sf": json.dumps(sf)},
    ).scalar()
    return {**sf, "signatures": [sign(digest, pk) for pk in signing_keys]}


def future_iso(node, minutes: int = 30) -> str:
    head_time = tt.Time.parse(node.api.database.get_dynamic_global_properties().time)
    return tt.Time.serialize(head_time + tt.Time.minutes(minutes),
                             format_=tt.TimeFormats.DEFAULT_FORMAT_WITH_MILLIS)[:19]


# --------------------------------------------------------------------------- #
# queries
# --------------------------------------------------------------------------- #
def resolve(session, did: str, role: str, stm_keys: list[str], block: int) -> bool:
    """l2.resolve_authority(did, role, signer_keys, block) with STM keys converted to
    the stored 33-byte form. Returns the dispatcher's verdict (routes did:lite: to the
    lite resolver, did:hive:/bare to the L1 verifier)."""
    return session.execute(
        text("""
            SELECT l2.resolve_authority(
                :did, :role,
                (SELECT COALESCE(array_agg(hive.l2_pubkey_to_bytea(k)), '{}')
                 FROM unnest(CAST(:keys AS text[])) AS k),
                :blk)
        """),
        {"did": did, "role": role, "keys": list(stm_keys), "blk": block},
    ).scalar()


def receipt_status(session, name_in_op: str):
    """The receipt status for the register tx of `name_in_op` (matched via the op json)."""
    return session.execute(
        text("SELECT status, error FROM lite_account.l2_receipts ORDER BY l1_op_id")
    ).fetchall()


def lite_account_exists(session, name: str) -> bool:
    return session.execute(
        text("SELECT 1 FROM lite_account.lite_accounts WHERE name = :n"), {"n": name}
    ).scalar() is not None


# --------------------------------------------------------------------------- #
# test
# --------------------------------------------------------------------------- #
def test_lite_account_authority(haf_node) -> None:
    init_node = tt.InitNode()
    apply_block_log_type_to_monolithic_workaround(init_node)
    init_node.run()
    connect_nodes(init_node, haf_node)
    haf_node.run(wait_for_live=True)
    session = haf_node.session
    install_apps(haf_node)

    wallet = tt.Wallet(attach_to=init_node)
    relay = "initminer"

    # an L1 account a lite account will delegate to (cross-type). Its posting key must
    # be tracked by the framework, so create it on L1 and drive the l2 loop.
    l1deleg = tt.Account("l1deleg", secret="posting")
    l1deleg_owner = tt.Account("l1deleg", secret="owner")
    wallet.api.create_account_with_keys("initminer", "l1deleg", "{}",
                                        l1deleg_owner.public_key, l1deleg_owner.public_key,
                                        l1deleg.public_key, l1deleg_owner.public_key)

    # lite-account keys. register_account needs no signature (public keys only); the
    # update_authority phase below signs with the lite OWNER key, so import the owner
    # private keys into the wallet's beekeeper.
    solo_owner = tt.Account("solo", secret="owner")
    solo_post = tt.Account("solo", secret="posting")
    solo_post2 = tt.Account("solo", secret="posting2")   # rotated-in posting key
    battle_key = tt.Account("solo", secret="battle")     # app-defined 'battle' role key
    battle_key2 = tt.Account("solo", secret="battle2")   # owner's rejected battle change
    ms1, ms2 = tt.Account("mskey", secret="k1"), tt.Account("mskey", secret="k2")
    deleg_owner = tt.Account("deleg", secret="owner")
    stranger = tt.Account("stranger")
    squat_owner = tt.Account("squat", secret="owner")    # re-registers soloacct's name
    squat_post = tt.Account("squat", secret="posting")
    for acct in (solo_owner, solo_post, solo_post2):
        wallet.api.import_key(acct.private_key)

    def broadcast(tx: dict) -> None:
        op = CustomJsonOperation(required_auths=[], required_posting_auths=[relay],
                                 id_=APP, json_=json.dumps(tx))
        wallet.send([op], broadcast=True, blocking=True)

    exp = future_iso(init_node)

    # single-key account: distinct owner + posting roles
    broadcast(register_tx("soloacct",
                          owner=authority([solo_owner.public_key]),
                          posting=authority([solo_post.public_key]), expiration=exp))

    # 2-of-2 posting multisig
    broadcast(register_tx("msacct",
                          owner=authority([ms1.public_key]),
                          posting=authority([ms1.public_key, ms2.public_key], threshold=2),
                          expiration=exp))

    # cross-type delegation: posting delegates to the L1 account (account_auths only)
    broadcast(register_tx("delegacct",
                          owner=authority([deleg_owner.public_key]),
                          posting=authority([], threshold=1,
                                            account_auths=[{"member": "did:hive:l1deleg", "weight": 1}]),
                          expiration=exp))

    # a dotted name: valid under hived's grammar, so valid here too
    broadcast(register_tx("dotted.acct",
                          owner=authority([solo_owner.public_key]),
                          posting=authority([solo_post.public_key]), expiration=exp))

    # an EXISTING lite name (soloacct, registered above) from a different key pair ->
    # rejected by the lite_accounts primary key; the original keys must stay in place
    broadcast(register_tx("soloacct",
                          owner=authority([squat_owner.public_key]),
                          posting=authority([squat_post.public_key]), expiration=exp))

    # invalid names -> rejected receipt, no account. The grammar is hived's
    # check_account_name (3..16 chars, segments >= 3, letter first, letter/digit last).
    bad_names = ["BadName!", "4823-otter", "seventeen-chars-x", "ab.cde"]
    for bad in bad_names:
        broadcast(register_tx(bad,
                              owner=authority([solo_owner.public_key]),
                              posting=authority([solo_post.public_key]), expiration=exp))

    # an EXISTING L1 account's name (l1deleg, created above) -> rejected: lite names may
    # not collide with L1 accounts that exist as of the registration block
    broadcast(register_tx("l1deleg",
                          owner=authority([solo_owner.public_key]),
                          posting=authority([solo_post.public_key]), expiration=exp))
    # ... but a genesis account's too (initminer: authority rows at block 1)
    broadcast(register_tx("initminer",
                          owner=authority([solo_owner.public_key]),
                          posting=authority([solo_post.public_key]), expiration=exp))

    init_node.wait_number_of_blocks(3)
    head = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head)
    drive_to_head(haf_node, head)

    # --- receipts: 4 applied + 7 rejected, with the reason recorded ---
    receipts = receipt_status(session, None)
    statuses = [r[0] for r in receipts]
    assert statuses.count("applied") == 4, statuses
    assert statuses.count("rejected") == 7, statuses
    errors = [r[1] for r in receipts if r[0] == "rejected"]
    assert sum("invalid name" in e for e in errors) == len(bad_names), errors
    assert sum("is an existing Hive account" in e for e in errors) == 2, errors
    assert sum('duplicate key value violates unique constraint "pk_lite_accounts"' in e
               for e in errors) == 1, errors

    assert lite_account_exists(session, "soloacct")
    assert lite_account_exists(session, "msacct")
    assert lite_account_exists(session, "delegacct")
    assert lite_account_exists(session, "dotted.acct")
    for bad in bad_names + ["l1deleg", "initminer"]:
        assert not lite_account_exists(session, bad), bad

    # --- single-key: right key passes, wrong key fails; roles are separate ---
    assert resolve(session, "did:lite:soloacct", "posting", [solo_post.public_key], head) is True
    assert resolve(session, "did:lite:soloacct", "posting", [stranger.public_key], head) is False
    assert resolve(session, "did:lite:soloacct", "owner", [solo_owner.public_key], head) is True
    # the posting key does not satisfy owner, nor the owner key posting (distinct roles)
    assert resolve(session, "did:lite:soloacct", "owner", [solo_post.public_key], head) is False
    assert resolve(session, "did:lite:soloacct", "posting", [solo_owner.public_key], head) is False
    # the rejected re-registration did not re-key it
    assert resolve(session, "did:lite:soloacct", "posting", [squat_post.public_key], head) is False
    assert resolve(session, "did:lite:soloacct", "owner", [squat_owner.public_key], head) is False

    # --- multisig: one of two fails, both pass ---
    assert resolve(session, "did:lite:msacct", "posting", [ms1.public_key], head) is False
    assert resolve(session, "did:lite:msacct", "posting", [ms1.public_key, ms2.public_key], head) is True

    # --- cross-type delegation: the L1 account's posting key satisfies the lite
    #     account's posting authority by recursion through the dispatcher ---
    assert resolve(session, "did:lite:delegacct", "posting", [l1deleg.public_key], head) is True
    assert resolve(session, "did:lite:delegacct", "posting", [stranger.public_key], head) is False
    # delegation is role-scoped: the L1 owner key (not its posting) does not satisfy it
    assert resolve(session, "did:lite:delegacct", "posting", [l1deleg_owner.public_key], head) is False

    # --- a non-existent lite account never resolves ---
    assert resolve(session, "did:lite:nope", "posting", [solo_post.public_key], head) is False

    # ----------------------------------------------------------------------- #
    # update_authority + default editor keys: who may edit a role is data-driven, not
    # "owner gates everything". A new 'battle' key type declares posting as its editor,
    # so the routine posting key (not owner) manages battle keys -- while owner/posting
    # stay owner-edited.
    # ----------------------------------------------------------------------- #
    before_update = head   # registration-era block: the original posting key is valid here
    sign = signer(wallet)

    # 1. declare the 'battle' key type, editable by the 'posting' role (permissionless)
    broadcast(unsigned_tx([create_key_type_op("battle", ["posting"])], future_iso(init_node)))

    # 2. the POSTING key (battle's declared editor, NOT owner) sets soloacct's battle key
    broadcast(signed_tx(session, sign,
                        [update_authority_op("soloacct", "battle", authority([battle_key.public_key]))],
                        future_iso(init_node), [solo_post.public_key]))

    # 3. OWNER is NOT a declared editor of 'battle' -> may not change it (data-driven)
    broadcast(signed_tx(session, sign,
                        [update_authority_op("soloacct", "battle", authority([battle_key2.public_key]))],
                        future_iso(init_node), [solo_owner.public_key]))

    # 4. POSTING may NOT edit the 'posting' role (its editor is owner) -> auth_failed
    broadcast(signed_tx(session, sign,
                        [update_authority_op("soloacct", "posting", authority([stranger.public_key]))],
                        future_iso(init_node), [solo_post.public_key]))

    # 5. OWNER rotates the posting key solo_post -> solo_post2 (owner edits posting)
    broadcast(signed_tx(session, sign,
                        [update_authority_op("soloacct", "posting", authority([solo_post2.public_key]))],
                        future_iso(init_node), [solo_owner.public_key]))

    # 6. re-declaring an existing key type is first-come -> rejected
    broadcast(unsigned_tx([create_key_type_op("battle", ["owner"])], future_iso(init_node)))

    init_node.wait_number_of_blocks(3)
    head2 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head2)
    drive_to_head(haf_node, head2)

    # default editor keys honored: posting (battle's editor) set battle to battle_key;
    # owner's attempt (not an editor) did NOT take effect.
    assert resolve(session, "did:lite:soloacct", "battle", [battle_key.public_key], head2) is True
    assert resolve(session, "did:lite:soloacct", "battle", [battle_key2.public_key], head2) is False
    # a key from one role doesn't satisfy another (battle != posting != owner)
    assert resolve(session, "did:lite:soloacct", "battle", [solo_post2.public_key], head2) is False

    # posting rotation is block-versioned: new key valid now, old key no longer; and AS OF
    # the pre-rotation block the old key was valid (temporal time-travel preserved).
    assert resolve(session, "did:lite:soloacct", "posting", [solo_post2.public_key], head2) is True
    assert resolve(session, "did:lite:soloacct", "posting", [solo_post.public_key], head2) is False
    assert resolve(session, "did:lite:soloacct", "posting", [solo_post.public_key], before_update) is True
    assert resolve(session, "did:lite:soloacct", "posting", [solo_post2.public_key], before_update) is False
    assert resolve(session, "did:lite:soloacct", "owner", [solo_owner.public_key], head2) is True

    # receipts for this phase: 3 applied (create battle type, posting-sets-battle, owner-
    # rotates-posting), 2 auth_failed (owner-edits-battle, posting-edits-posting), 1
    # rejected (re-declare existing key type)
    phase2 = [r[0] for r in session.execute(text(
        "SELECT status FROM lite_account.l2_receipts WHERE block_num > :b ORDER BY l1_op_id"),
        {"b": head}).fetchall()]
    assert phase2.count("applied") == 3, phase2
    assert phase2.count("auth_failed") == 2, phase2
    assert phase2.count("rejected") == 1, phase2
