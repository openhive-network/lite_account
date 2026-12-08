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
  default editors  : update_authority honors each role's editor roles (an app-defined
                     'battle' role edited by posting; owner/posting edited by owner).
  device members   : did:lite:devacct, a posting member with `expires` and `meta` --
                     lazy expiry at the first block whose time reaches it, no expires on
                     owner, meta shape/size refused, renewal by restatement, a posting
                     key removing only itself (anything else posting-signed is
                     auth_failed), and authority_view's history.
  link             : an owner-signed `link` naming l1deleg's keys binds soloacct to that
                     L1 account once (linked_account() reads it, the lite keys still
                     resolve); a posting-signed link is auth_failed; a re-link, a target
                     that is no L1 account, keys that do not exactly hold the target
                     (another key, a second owner key, an owner account member), missing
                     or malformed keys are refused; a link with the old keys of an
                     account whose owner key rotated applies before the rotation block
                     and is refused from it on.
  sync stages      : a fresh install's context has the MASSIVE_PROCESSING + live stages,
                     and an upgrade gives them to a context created without.
  range == blocks  : (test_range_matches_block_by_block) process_blocks over multi-block
                     ranges, one of them crossing an L2 expiration between a tx and its
                     duplicate, leaves the app's tables as block-by-block processing does.
  upgrade          : (test_upgrade_from_91ef0ffc) accounts registered under the schema of
                     master 91ef0ffc (tests/fixtures/schema-91ef0ffc.sql, no key-member
                     expires/meta) survive re-running the current installer on the
                     live context: same verdicts, authority_view shows them unexpiring, the
                     app keeps processing blocks, lite_accounts gains the link columns
                     with every existing account unlinked; a second run is a no-op.

register_account requires no L2 signature (L1-broadcaster-authorized, spec §A.3), so
the L2 txs carry an empty signatures list and are posted under the relay's L1 posting
auth.
"""
from __future__ import annotations

import json
import os
from datetime import datetime, timedelta
import subprocess
import tempfile
from pathlib import Path
from typing import Any

import test_tools as tt
from schemas.operations.custom_json_operation import CustomJsonOperation
from sqlalchemy.orm import Session
from sqlalchemy.sql import text

from haf_local_tools.haf_node import HafNode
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
# db/lite_account.sql as deployed nodes installed it before lite_authority_key gained
# expires/meta (master 91ef0ffc), for the upgrade test.
OLD_SCHEMA_SQL = REPO_ROOT / "tests" / "fixtures" / "schema-91ef0ffc.sql"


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
def install_framework(url: str) -> None:
    subprocess.run([str(L2_FRAMEWORK_DIR / "scripts" / "install_app.sh"), f"--postgres-url={url}"], check=True)


def install_app(url: str) -> None:
    """Run this checkout's installer (a fresh install, or the upgrade of an installed one)."""
    subprocess.run([str(REPO_ROOT / "scripts" / "install_app.sh"), f"--postgres-url={url}", f"--app-id={APP}"], check=True)


def install_old_app(url: str) -> None:
    """Install lite_account as master 91ef0ffc did: its SQL, run the way its (unchanged
    since) scripts/install_app.sh runs it."""
    settings = (f"SET custom.is_forking = 'true'; SET custom.app_id = '{APP}'; "
                f"SET custom.start_block = ''; SET SEARCH_PATH TO {SCHEMA};")
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-c", f"CREATE SCHEMA IF NOT EXISTS {SCHEMA};"], check=True)
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-c", settings, "-f", str(OLD_SCHEMA_SQL)], check=True)


def install_apps(haf_node) -> None:
    """Install the l2_framework (schema `l2`) then the lite_account consumer."""
    install_framework(haf_node.database_url)
    install_app(haf_node.database_url)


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
def key_member(stm_key: str, weight: int = 1, expires: datetime | None = None,
               meta: object = None) -> dict:
    member = {"member": {"type": "secp256k1", "value": stm_key}, "weight": weight}
    if expires is not None:
        member["expires"] = iso_seconds(expires)
    if meta is not None:
        member["meta"] = meta
    return member


def iso_seconds(t: datetime) -> str:
    """The L2 timestamp format: UTC seconds, no zone."""
    return t.strftime("%Y-%m-%dT%H:%M:%S")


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


def link_keys(owner: str, active: str, posting: str, memo: str) -> dict[str, str]:
    return {"owner": owner, "active": active, "posting": posting, "memo": memo}


def link_op(name: str, account: str, keys: dict[str, str] | None) -> dict[str, object]:
    args: dict[str, object] = {"name": name, "account": account}
    if keys is not None:
        args["keys"] = keys
    return {"method": "link", "args": args}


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


def head_block_time(node) -> datetime:
    """The head block's time as a naive UTC datetime (how HAF stores created_at)."""
    return tt.Time.parse(node.api.database.get_dynamic_global_properties().time).replace(tzinfo=None)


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


def block_time(session, block: int) -> datetime:
    return session.execute(
        text("SELECT created_at FROM hive.blocks_view WHERE num = :b"), {"b": block}
    ).scalar()


def first_block_at_or_after(session, t: datetime) -> int:
    return session.execute(
        text("SELECT min(num) FROM hive.blocks_view WHERE created_at >= :t"), {"t": t}
    ).scalar()


def receipts_after(session, block: int) -> list:
    return session.execute(text(
        "SELECT block_num, status, error FROM lite_account.l2_receipts WHERE block_num > :b ORDER BY l1_op_id"),
        {"b": block}).fetchall()


def authority_view(session, name: str) -> list:
    return session.execute(
        text("SELECT * FROM lite_account.authority_view(:n)"), {"n": name}
    ).mappings().fetchall()


def linked_account(session: Session, name: str) -> list[tuple[object, ...]]:
    return [tuple(r) for r in session.execute(
        text("SELECT account, block_num FROM lite_account.linked_account(:n)"), {"n": name}).fetchall()]


def columns(session, table: str) -> list[str]:
    """The app columns of a lite_account table, in order (HAF's hive_rowid excluded)."""
    return list(session.execute(text(
        "SELECT column_name FROM information_schema.columns WHERE table_schema = :s AND table_name = :t"
        " AND column_name <> 'hive_rowid' ORDER BY ordinal_position"), {"s": SCHEMA, "t": table}).scalars())


def context_stages(session: Session) -> list[str]:
    return list(session.execute(text(
        "SELECT (s).name FROM hafd.contexts c, unnest(c.stages) WITH ORDINALITY AS u(s, i)"
        " WHERE c.name = :c ORDER BY i"), {"c": SCHEMA}).scalars())


# The tables block processing writes (the app's own and the framework's per-app ones).
PROCESSED_TABLES = ["lite_accounts", "lite_authority_threshold", "lite_authority_key",
                    "lite_authority_account", "lite_key_types",
                    "l2_seen_digests", "l2_receipts", "l2_multipart_parts"]


def processed_state(session: Session) -> dict[str, list[dict[str, Any]]]:
    """The rows of PROCESSED_TABLES, without HAF's hive_rowid (it numbers inserts)."""
    return {t: session.execute(text(
        f"SELECT COALESCE(jsonb_agg(to_jsonb(r) - 'hive_rowid' ORDER BY (to_jsonb(r) - 'hive_rowid')::text), '[]')"
        f" FROM {SCHEMA}.{t} r")).scalar() for t in PROCESSED_TABLES}


def reprocess(session: Session, ranges: list[tuple[int, int]]) -> dict[str, list[dict[str, Any]]]:
    """processed_state after emptying PROCESSED_TABLES and CALLing process_blocks over
    `ranges` in order; rolled back, so the app's real state is left as it was."""
    session.commit()
    for t in PROCESSED_TABLES:
        session.execute(text(f"DELETE FROM {SCHEMA}.{t}"))
    for first, last in ranges:
        session.execute(text(f"CALL {SCHEMA}.process_blocks(ROW(:f, :l)::hive.blocks_range)"),
                        {"f": first, "l": last})
    state = processed_state(session)
    session.rollback()
    return state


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
    assert sorted(context_stages(session)) == ["MASSIVE_PROCESSING", "live"]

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
    dev_root = tt.Account("dev", secret="root")          # devacct's passkey-derived owner
    dev_a = tt.Account("dev", secret="device-a")         # browser device keys (posting)
    dev_b = tt.Account("dev", secret="device-b")
    for acct in (solo_owner, solo_post, solo_post2, dev_root, dev_a, dev_b):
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
    # rejected as name taken; the original keys must stay in place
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
    assert sum("name taken: soloacct is already a lite account" in e for e in errors) == 1, errors
    assert not any("pk_lite_accounts" in e for e in errors), errors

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

    # ----------------------------------------------------------------------- #
    # Device members: a posting key member with `expires` (lazy, block-time) and `meta`
    # (uninterpreted client object). expires is chosen ahead on the 3-second block grid
    # and checked at the block before and the first block at or after it.
    # ----------------------------------------------------------------------- #
    meta_b = {"kind": "device", "signer": "https://signer.hive.blog", "label": "Chrome on Mac"}
    expires_b = head_block_time(init_node) + timedelta(seconds=90)

    def devacct_posting(*members: dict, threshold: int = 1) -> dict:
        return {"weight_threshold": threshold, "key_auths": list(members), "account_auths": []}

    a_member = key_member(dev_a.public_key)
    b_member = key_member(dev_b.public_key, expires=expires_b, meta=meta_b)

    # every tx gets its own expiration: a refused posting-signed edit has already claimed
    # its digest, so an identical op signed by someone else must not share it
    exp_minutes = iter(range(20, 60))

    def update(role: str, auth: dict, signing_keys: list[str]) -> None:
        broadcast(signed_tx(session, sign, [update_authority_op("devacct", role, auth)],
                            future_iso(init_node, next(exp_minutes)), signing_keys))

    broadcast(register_tx("devacct", owner=authority([dev_root.public_key]),
                          posting=authority([dev_a.public_key]), expiration=future_iso(init_node)))
    # 1. owner adds device B with expires + meta -> applied
    update("posting", devacct_posting(a_member, b_member), [dev_root.public_key])
    # 2. expires on owner -> rejected (an account must never lock itself out)
    update("owner", devacct_posting(key_member(dev_root.public_key, expires=expires_b)),
           [dev_root.public_key])
    # 3. meta that is not an object -> rejected
    update("posting", devacct_posting(a_member, key_member(dev_b.public_key, meta="laptop")),
           [dev_root.public_key])
    # 4. meta over 2048 JCS bytes -> rejected
    update("posting", devacct_posting(a_member, key_member(dev_b.public_key, meta={"label": "x" * 2100})),
           [dev_root.public_key])

    while head_block_time(init_node) <= expires_b + timedelta(seconds=6):
        init_node.wait_number_of_blocks(1)
    head3 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head3)
    drive_to_head(haf_node, head3)

    phase3 = receipts_after(session, head2)
    assert [r[1] for r in phase3] == ["applied", "applied", "rejected", "rejected", "rejected"], phase3
    added_at = phase3[1][0]
    assert "owner key member may not carry expires" in phase3[2][2], phase3
    assert "meta must be an object" in phase3[3][2], phase3
    assert "meta exceeds 2048 bytes" in phase3[4][2], phase3

    # lazy expiry: B counts while the block's time is before expires_b, not from the
    # first block whose time reaches it; nothing else about the account changes
    expiry_block = first_block_at_or_after(session, expires_b)
    assert expiry_block - 1 >= added_at, (expiry_block, added_at)
    assert block_time(session, expiry_block - 1) < expires_b <= block_time(session, expiry_block)
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], expiry_block - 1) is True
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], expiry_block) is False
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], head3) is False
    assert resolve(session, "did:lite:devacct", "posting", [dev_a.public_key], head3) is True
    assert resolve(session, "did:lite:devacct", "owner", [dev_root.public_key], head3) is True
    # the refused edits left owner and posting at their last applied versions
    view = authority_view(session, "devacct")
    assert [(r["public_key"], r["valid_to"]) for r in view if r["role"] == "owner"] == [(dev_root.public_key, None)]
    assert sorted((r["public_key"], r["valid_from"]) for r in view
                  if r["role"] == "posting" and r["valid_to"] is None) == \
        sorted([(dev_a.public_key, added_at), (dev_b.public_key, added_at)])

    # renewal: the owner restates the member set with a later expires for B
    renewed_b = key_member(dev_b.public_key, expires=expires_b + timedelta(days=1), meta=meta_b)
    update("posting", devacct_posting(a_member, renewed_b), [dev_root.public_key])
    # posting-signed edits other than a key removing itself -> auth_failed:
    stranger_member = key_member(stranger.public_key)
    update("posting", devacct_posting(a_member, renewed_b, stranger_member), [dev_a.public_key])  # adds a key
    update("posting", devacct_posting(renewed_b, threshold=2), [dev_a.public_key])  # removes itself + threshold
    extended_b = key_member(dev_b.public_key, expires=expires_b + timedelta(days=2), meta=meta_b)
    update("posting", devacct_posting(a_member, extended_b), [dev_b.public_key])  # extends its expires
    update("posting", devacct_posting(a_member), [dev_a.public_key])  # removes a key that did not sign
    # ... and B removing itself -> applied
    update("posting", devacct_posting(a_member), [dev_b.public_key])

    init_node.wait_number_of_blocks(3)
    head4 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head4)
    drive_to_head(haf_node, head4)

    phase4 = receipts_after(session, head3)
    assert [r[1] for r in phase4] == \
        ["applied", "auth_failed", "auth_failed", "auth_failed", "auth_failed", "applied"], phase4
    renewed_at, removed_at = phase4[0][0], phase4[5][0]

    # renewal: B resolves again from the renewal block on; the expired row closed there
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], renewed_at - 1) is False
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], renewed_at) is True
    # self-removal: B no longer resolves from that block on; A is untouched
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], removed_at - 1) is True
    assert resolve(session, "did:lite:devacct", "posting", [dev_b.public_key], removed_at) is False
    assert resolve(session, "did:lite:devacct", "posting", [dev_a.public_key], head4) is True
    assert resolve(session, "did:lite:devacct", "posting", [stranger.public_key], head4) is False

    view = authority_view(session, "devacct")
    posting = [r for r in view if r["role"] == "posting"]
    # the auth_failed edits wrote no version: only the renewal and the removal did
    assert sorted({r["valid_from"] for r in posting if r["valid_from"] > added_at}) == [renewed_at, removed_at]
    assert [r["public_key"] for r in posting if r["valid_from"] == removed_at] == [dev_a.public_key]

    b_rows = sorted((r for r in posting if r["public_key"] == dev_b.public_key), key=lambda r: r["valid_from"])
    assert [(r["valid_from"], r["valid_to"]) for r in b_rows] == [(added_at, renewed_at), (renewed_at, removed_at)]
    for row in b_rows:
        assert row["meta"] == meta_b
        assert row["member_type"] == "secp256k1" and row["weight"] == 1 and row["weight_threshold"] == 1
        assert row["active"] is False
    # effective_until = the earlier of expires and the rotation block's time
    assert b_rows[0]["expires"] == expires_b
    assert b_rows[0]["effective_until"] == expires_b               # expired before its rotation
    assert b_rows[1]["expires"] == expires_b + timedelta(days=1)
    assert b_rows[1]["effective_until"] == block_time(session, removed_at)   # removed before expiry

    a_now = [r for r in posting if r["public_key"] == dev_a.public_key and r["valid_to"] is None]
    assert len(a_now) == 1 and a_now[0]["active"] is True
    assert a_now[0]["expires"] is None and a_now[0]["meta"] is None and a_now[0]["effective_until"] is None
    a_rotated = [r for r in posting if r["public_key"] == dev_a.public_key and r["valid_to"] == renewed_at]
    assert len(a_rotated) == 1 and a_rotated[0]["active"] is False
    assert a_rotated[0]["effective_until"] == block_time(session, renewed_at)

    # ----------------------------------------------------------------------- #
    # link: a lite account names the L1 account it graduated to, once, owner-signed, and
    # only an account held by the keys the signed op names (owner/active/posting single-key
    # authorities and the memo key, at the link's block).
    # ----------------------------------------------------------------------- #
    l1rot_k1, l1rot_k2 = tt.Account("l1rot", secret="k1"), tt.Account("l1rot", secret="k2")
    l1multi = tt.Account("l1multi", secret="k")
    rot_owner, rot_post = tt.Account("rot", secret="owner"), tt.Account("rot", secret="posting")
    for acct in (l1rot_k1, l1multi, rot_owner):
        wallet.api.import_key(acct.private_key)
    wallet.api.create_account_with_keys("initminer", "l1rot", "{}", l1rot_k1.public_key, l1rot_k1.public_key,
                                        l1rot_k1.public_key, l1rot_k1.public_key)
    for name in ("l1multikey", "l1multiacct"):
        wallet.api.create_account_with_keys("initminer", name, "{}", l1multi.public_key, l1multi.public_key,
                                            l1multi.public_key, l1multi.public_key)
    # owner keeps threshold 1 but gains a second key member / an account member
    wallet.api.update_account_auth_key("l1multikey", "owner", stranger.public_key, 1)
    wallet.api.update_account_auth_account("l1multiacct", "owner", "initminer", 1)
    for name in ("rotbefore", "rotafter"):
        broadcast(register_tx(name, owner=authority([rot_owner.public_key]),
                              posting=authority([rot_post.public_key]), expiration=future_iso(init_node)))

    def link(name: str, account: str, keys: dict[str, str] | None, signing_keys: list[str]) -> None:
        broadcast(signed_tx(session, sign, [link_op(name, account, keys)],
                            future_iso(init_node, next(exp_minutes)), signing_keys))

    l1deleg_keys = link_keys(l1deleg_owner.public_key, l1deleg_owner.public_key, l1deleg.public_key,
                             l1deleg_owner.public_key)
    l1multi_keys = link_keys(*[l1multi.public_key] * 4)
    l1rot_keys = link_keys(*[l1rot_k1.public_key] * 4)
    assert linked_account(session, "soloacct") == []
    link("soloacct", "l1deleg", l1deleg_keys, [solo_post2.public_key])     # posting, not owner -> auth_failed
    link("soloacct", "l1deleg", l1deleg_keys, [solo_owner.public_key])     # applied
    link("soloacct", "initminer", l1deleg_keys, [solo_owner.public_key])   # re-link -> rejected
    link("devacct", "nosuchacct", l1deleg_keys, [dev_root.public_key])     # no such L1 account -> rejected
    link("devacct", "msacct", l1deleg_keys, [dev_root.public_key])         # a lite name, not L1 -> rejected
    link("devacct", "l1deleg", {**l1deleg_keys, "owner": stranger.public_key}, [dev_root.public_key])
    link("devacct", "l1multikey", l1multi_keys, [dev_root.public_key])     # second owner key -> rejected
    link("devacct", "l1multiacct", l1multi_keys, [dev_root.public_key])    # owner account member -> rejected
    link("devacct", "l1deleg", None, [dev_root.public_key])                # no keys -> rejected
    link("devacct", "l1deleg", {k: v for k, v in l1deleg_keys.items() if k != "memo"}, [dev_root.public_key])
    link("devacct", "l1deleg", {**l1deleg_keys, "owner": "STMnotakey"}, [dev_root.public_key])
    link("rotbefore", "l1rot", l1rot_keys, [rot_owner.public_key])         # applied
    # l1rot's owner key changes; the old keys no longer hold it, the new ones do
    wallet.api.update_account("l1rot", "{}", l1rot_k2.public_key, l1rot_k1.public_key,
                              l1rot_k1.public_key, l1rot_k1.public_key)
    link("rotafter", "l1rot", l1rot_keys, [rot_owner.public_key])          # rejected
    link("rotafter", "l1rot", {**l1rot_keys, "owner": l1rot_k2.public_key}, [rot_owner.public_key])  # applied

    init_node.wait_number_of_blocks(3)
    head5 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head5)
    drive_to_head(haf_node, head5)

    phase5 = receipts_after(session, head4)
    assert [r[1] for r in phase5] == ["applied", "applied"] + ["auth_failed", "applied"] + ["rejected"] * 9 \
        + ["applied", "rejected", "applied"], phase5
    links = phase5[2:]
    linked_at = links[1][0]
    assert "soloacct is already linked to l1deleg" in links[2][2], links
    assert "link target nosuchacct is not a Hive account" in links[3][2], links
    assert "link target msacct is not a Hive account" in links[4][2], links
    assert "link target l1deleg is not held by the signed keys" in links[5][2], links
    assert "link target l1multikey is not held by the signed keys" in links[6][2], links
    assert "link target l1multiacct is not held by the signed keys" in links[7][2], links
    assert "link requires keys" in links[8][2], links
    assert "link requires keys.memo" in links[9][2], links
    assert "link target l1rot is not held by the signed keys" in links[12][2], links

    # the rotation boundary: applied before the new owner key's block, rejected from it on
    rotated_at = session.execute(text(
        "SELECT k.valid_from FROM l2.authority_key k JOIN hive.accounts_view a ON a.id = k.account_id"
        " WHERE a.name = 'l1rot' AND k.role = 'owner' AND k.public_key = hive.l2_pubkey_to_bytea(:k)"),
        {"k": l1rot_k2.public_key}).scalar()
    assert links[11][0] < rotated_at <= links[12][0], (links, rotated_at)

    # the first binding stands; the refused links bound nothing
    assert linked_account(session, "soloacct") == [("l1deleg", linked_at)]
    assert linked_account(session, "rotbefore") == [("l1rot", links[11][0])]
    assert linked_account(session, "rotafter") == [("l1rot", links[13][0])]
    assert linked_account(session, "devacct") == []
    assert linked_account(session, "dotted.acct") == []
    assert linked_account(session, "nope") == []
    # the lite identity stays valid after the link
    assert resolve(session, "did:lite:soloacct", "posting", [solo_post2.public_key], head5) is True
    assert resolve(session, "did:lite:soloacct", "owner", [solo_owner.public_key], head5) is True

def test_range_matches_block_by_block(haf_node: HafNode) -> None:
    """process_blocks over multi-block ranges (massive sync) ends where block-by-block
    processing (live sync) does, including a duplicate tx whose expiration falls inside
    the range that carries it."""
    init_node = tt.InitNode()
    apply_block_log_type_to_monolithic_workaround(init_node)
    init_node.run()
    connect_nodes(init_node, haf_node)
    haf_node.run(wait_for_live=True)
    session = haf_node.session
    install_apps(haf_node)

    wallet = tt.Wallet(attach_to=init_node)
    owner = tt.Account("range", secret="owner")
    post = tt.Account("range", secret="posting")

    def broadcast(tx: dict[str, object]) -> None:
        op = CustomJsonOperation(required_auths=[], required_posting_auths=["initminer"],
                                 id_=APP, json_=json.dumps(tx))
        wallet.send([op], broadcast=True, blocking=True)

    # a tx that expires ~30 s (10 blocks) ahead, and the same tx (same digest) again a
    # block later, before it expires: a duplicate, whatever range the two fall into
    short_lived = register_tx("shortlived", authority([owner.public_key]), authority([post.public_key]),
                              iso_seconds(head_block_time(init_node) + timedelta(seconds=30)))
    broadcast(short_lived)
    broadcast(short_lived)
    broadcast(register_tx("rangeacct", authority([owner.public_key]), authority([post.public_key]),
                          future_iso(init_node)))
    broadcast(register_tx("BadName!", authority([owner.public_key]), authority([post.public_key]),
                          future_iso(init_node)))
    init_node.wait_number_of_blocks(12)
    # past its expiration the same tx is refused as expired
    broadcast(short_lived)
    broadcast(register_tx("lateacct", authority([owner.public_key]), authority([post.public_key]),
                          future_iso(init_node)))
    init_node.wait_number_of_blocks(3)
    head = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head)
    drive_to_head(haf_node, head)
    assert block_time(session, head) > datetime.fromisoformat(short_lived["expiration"])

    driven = processed_state(session)
    statuses = [r["status"] for r in driven["l2_receipts"]]
    assert sorted(statuses) == sorted(["applied", "duplicate", "applied", "rejected", "expired", "applied"]), statuses

    first_block = min(r["block_num"] for r in driven["l2_receipts"])
    assert [r["block_num"] > first_block for r in driven["l2_receipts"] if r["status"] == "duplicate"] == [True]
    by_block = reprocess(session, [(b, b) for b in range(1, head + 1)])
    # the second range starts after the tx and ends past its expiration, with the
    # duplicate inside it
    by_range = reprocess(session, [(1, first_block), (first_block + 1, head)])
    assert by_block == driven
    assert by_range == by_block


def test_upgrade_from_91ef0ffc(haf_node) -> None:
    """Re-running the installer over the pre-expires/meta schema upgrades it in place."""
    init_node = tt.InitNode()
    apply_block_log_type_to_monolithic_workaround(init_node)
    init_node.run()
    connect_nodes(init_node, haf_node)
    haf_node.run(wait_for_live=True)
    session = haf_node.session
    url = haf_node.database_url
    install_framework(url)
    install_old_app(url)
    assert columns(session, "lite_authority_key") == \
        ["name", "role", "member_type", "public_key", "weight", "valid_from", "valid_to"]
    assert columns(session, "lite_accounts") == ["name", "created_block"]
    assert context_stages(session) == []
    session.commit()

    wallet = tt.Wallet(attach_to=init_node)
    old_owner = tt.Account("old", secret="owner")
    old_post = tt.Account("old", secret="posting")
    ms1, ms2 = tt.Account("oldms", secret="k1"), tt.Account("oldms", secret="k2")
    stranger = tt.Account("stranger")
    # registered and processed by the old revision (the framework still drives its
    # two-argument l2_apply)
    registrations = [
        register_tx("oldsolo", authority([old_owner.public_key]), authority([old_post.public_key]),
                    future_iso(init_node)),
        register_tx("oldms", authority([ms1.public_key]),
                    authority([ms1.public_key, ms2.public_key], threshold=2), future_iso(init_node)),
        register_tx("olddeleg", authority([old_owner.public_key]),
                    authority([], account_auths=[{"member": "did:lite:oldsolo", "weight": 1}]),
                    future_iso(init_node)),
    ]
    def broadcast(tx: dict) -> None:
        op = CustomJsonOperation(required_auths=[], required_posting_auths=["initminer"],
                                 id_=APP, json_=json.dumps(tx))
        wallet.send([op], broadcast=True, blocking=True)

    for tx in registrations:
        broadcast(tx)
    init_node.wait_number_of_blocks(3)
    head = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head)
    drive_to_head(haf_node, head)
    assert [r[0] for r in receipt_status(session, None)] == ["applied"] * 3
    created = dict(session.execute(text("SELECT name, created_block FROM lite_account.lite_accounts")).fetchall())
    session.commit()

    cases = [
        ("did:lite:oldsolo", "posting", [old_post.public_key], True),
        ("did:lite:oldsolo", "posting", [stranger.public_key], False),
        ("did:lite:oldsolo", "owner", [old_owner.public_key], True),
        ("did:lite:oldsolo", "owner", [old_post.public_key], False),
        ("did:lite:oldms", "posting", [ms1.public_key], False),
        ("did:lite:oldms", "posting", [ms1.public_key, ms2.public_key], True),
        ("did:lite:olddeleg", "posting", [old_post.public_key], True),
        ("did:lite:olddeleg", "posting", [old_owner.public_key], False),
    ]

    def verdicts() -> list:
        return [(did, role, keys, resolve(session, did, role, keys, head)) for did, role, keys, _ in cases]

    assert verdicts() == cases
    # the installer's ALTER TABLE needs this session's locks on the app tables released
    session.commit()

    install_app(url)
    assert columns(session, "lite_authority_key")[-2:] == ["expires", "meta"]
    assert columns(session, "lite_accounts") == ["name", "created_block", "linked_account", "linked_block"]
    assert sorted(context_stages(session)) == ["MASSIVE_PROCESSING", "live"]
    # the upgraded schema is a fresh install's: the old two-argument l2_apply is gone
    assert session.execute(text(
        "SELECT to_regprocedure('lite_account.l2_apply(jsonb, integer)') IS NULL")).scalar() is True
    session.commit()

    # The upgrade detached the context (rewinding it to its last irreversible block);
    # the next loop run re-attaches it and reprocesses the rest with the current code,
    # here together with a new registration.
    broadcast(register_tx("newacct", authority([old_owner.public_key]), authority([old_post.public_key]),
                          future_iso(init_node)))
    init_node.wait_number_of_blocks(3)
    head2 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(head2)
    drive_to_head(haf_node, head2)
    assert [r[1] for r in receipts_after(session, head)] == ["applied"]
    assert resolve(session, "did:lite:newacct", "posting", [old_post.public_key], head2) is True

    view = {name: authority_view(session, name) for name in ("oldsolo", "oldms", "olddeleg")}
    assert sorted((r["role"], r["public_key"]) for r in view["oldsolo"]) == \
        sorted([("owner", old_owner.public_key), ("posting", old_post.public_key)])
    assert sorted((r["role"], r["public_key"]) for r in view["oldms"]) == \
        sorted([("owner", ms1.public_key), ("posting", ms1.public_key), ("posting", ms2.public_key)])
    assert [(r["role"], r["member_type"], r["ref_did"]) for r in view["olddeleg"] if r["role"] == "posting"] == \
        [("posting", "account", "did:lite:oldsolo")]
    for name, rows in view.items():
        for row in rows:
            assert row["expires"] is None and row["meta"] is None, row
            assert row["active"] is True and row["effective_until"] is None, row
            assert row["valid_from"] == created[name] and row["valid_to"] is None, row
    assert [r["weight_threshold"] for r in view["oldms"] if r["role"] == "posting"] == [2, 2]
    assert verdicts() == cases
    for name in created:
        assert linked_account(session, name) == [], name
    assert session.execute(text(
        "SELECT count(*) FROM lite_account.lite_accounts WHERE linked_account IS NOT NULL OR linked_block IS NOT NULL"
    )).scalar() == 0
    session.commit()

    # a second run over the now-current schema, on the attached live context, changes nothing
    install_app(url)
    assert {name: authority_view(session, name) for name in view} == view
    assert verdicts() == cases
