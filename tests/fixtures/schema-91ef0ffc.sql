-- FIXTURE: db/lite_account.sql verbatim at master 91ef0ffc (the schema before
-- lite_account#3 added lite_authority_key.expires/meta), the install a deployed node
-- may still carry. tests/integration/test_lite_account.py installs it and then upgrades
-- it with the current installer. Do not edit: it must stay what was deployed.

-- lite_account — a lite-account app built on the l2_framework (issue hive/haf#214).
--
-- Lite accounts are L2-native accounts that are NOT L1 Hive accounts. They are
-- identified by a DID `did:lite:<name>` (method `lite`, name globally unique in the
-- lite namespace, instant-comment spec §A.1) and carry the SAME expressive authority
-- model as L1 accounts: per-role weight_threshold + weighted key members + weighted
-- account members that may delegate to any account type (recursive, cross-type).
--
-- Scope (authority layer): the `register_account` and `update_authority` ops +
-- temporal lite authority tables + the `lite` resolver registered with the framework,
-- exercised through l2.resolve_authority. Roles are app-extensible (see below).
-- attest_post / content_hash / same-tx lazy registration / hivemind integration are a
-- separate topic, out of scope here.
--
-- App-defined roles + default editor keys: a lite account's roles are free-form TEXT.
-- Besides the standard 'owner' + 'posting' that register_account creates (spec §A.3), a
-- new role/key type (e.g. a game's 'battle' key) is declared globally with
-- create_new_key_type, which specifies its `editor_roles` -- the roles whose authority
-- may update that role on any account ("default editor keys", #214 / framework §6.7).
-- update_authority honors those editors instead of always requiring owner: owner/posting
-- stay owner-edited, but 'battle' can be edited by e.g. 'posting'. The new role then
-- resolves like any other (l2.resolve_authority(did, 'battle', ...)). No framework change
-- is needed per new role; that is the extensibility point. (Per-account overrides of the
-- default editors are deferred.)
--
-- This is a CONSUMER of the framework (own schema/context, own loop = l2.app_main).
-- It declares two callbacks (l2_op_authority / l2_apply); the framework driver does
-- the envelope/digest/expiration/dedup/recover/receipts/loop work.
--
-- The schema, the HAF context, the custom_json id, and the in-body `app` field are
-- all `lite_account` (the generic driver requires them equal). The DID *method* is
-- the separate, shorter `lite` (did:lite:<name>); the resolver is registered under it.

-- ---------------------------------------------------------------------------
-- Context + tables
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  __schema VARCHAR;
  __is_forking BOOLEAN;
  __start_block TEXT;
  __first_block INT;
BEGIN
  SHOW SEARCH_PATH INTO __schema;
  __is_forking := COALESCE(current_setting('custom.is_forking', true), 'true')::BOOLEAN;

  IF hive.app_context_exists(__schema) THEN
    RAISE NOTICE 'Context % already exists; skipping install.', __schema;
    RETURN;
  END IF;

  -- Optional start block (custom.start_block = block number, or 'head' for HAF's current
  -- irreversible block): blocks before it are never scanned. Only sound when no op of this
  -- app can precede it (a fresh deployment, or a new custom_json namespace); L1 history the
  -- app relies on (authorities, accounts) comes from the framework, which always syncs from
  -- genesis. HAF lets the block be set only while the context is detached; the first
  -- app_next_iteration attaches it.
  __start_block := NULLIF(current_setting('custom.start_block', true), '');
  IF __start_block IS NOT NULL THEN
    IF __start_block = 'head' THEN
      SELECT consistent_block INTO __first_block FROM hafd.hive_state;
    ELSE
      __first_block := __start_block::INT;
    END IF;
  END IF;

  PERFORM hive.app_create_context(
    _name => __schema, _schema => __schema, _is_forking => __is_forking,
    _is_attached => (__first_block IS NULL OR __first_block <= 1)
  );
  IF __first_block IS NOT NULL AND __first_block > 1 THEN
    PERFORM hive.app_set_current_block_num(__schema, __first_block - 1);
    RAISE NOTICE 'Context % starts at block % (earlier blocks are not scanned).', __schema, __first_block;
  END IF;

  -- the lite-account registry: one row per created lite account (name uniqueness)
  CREATE TABLE IF NOT EXISTS lite_accounts (
    name          TEXT NOT NULL,
    created_block INT  NOT NULL,
    CONSTRAINT pk_lite_accounts PRIMARY KEY (name)
  );
  PERFORM hive.app_register_table(__schema, 'lite_accounts', __schema);

  -- Temporal authority tables, mirroring the framework's L1 store but keyed by the
  -- lite NAME (lite accounts are not in hive.accounts_view). Block-versioned
  -- closed-open intervals [valid_from, valid_to); current rows have valid_to = NULL.
  --
  -- role is free-form TEXT, not the L1 authority_role enum: lite accounts carry the
  -- standard 'owner' + 'posting' (spec §A.3) AND any app-defined role (e.g. a game's
  -- 'battle' key role), introduced/rotated via update_authority. This is what makes
  -- lite-account key types app-extensible without a framework type change.

  -- weight_threshold per (name, role)
  CREATE TABLE IF NOT EXISTS lite_authority_threshold (
    name             TEXT  NOT NULL,
    role             TEXT  NOT NULL,
    weight_threshold INT   NOT NULL,
    valid_from       INT   NOT NULL,
    valid_to         INT,
    CONSTRAINT pk_lite_authority_threshold PRIMARY KEY (name, role, valid_from)
  );
  PERFORM hive.app_register_table(__schema, 'lite_authority_threshold', __schema);

  -- direct key members. member_type is the polymorphic proof type (spec §6.6); M1
  -- supports 'secp256k1' (stored as the 33-byte compressed pubkey, like the L1 store).
  CREATE TABLE IF NOT EXISTS lite_authority_key (
    name         TEXT   NOT NULL,
    role         TEXT   NOT NULL,
    member_type  TEXT   NOT NULL,   -- 'secp256k1' (others later)
    public_key   BYTEA  NOT NULL,   -- 33-byte compressed secp256k1 pubkey
    weight       INT    NOT NULL,
    valid_from   INT    NOT NULL,
    valid_to     INT,
    CONSTRAINT pk_lite_authority_key PRIMARY KEY (name, role, member_type, public_key, valid_from)
  );
  PERFORM hive.app_register_table(__schema, 'lite_authority_key', __schema);

  -- account members: delegate to any account type by DID (did:hive:..., did:lite:...,
  -- or a bare L1 name). Resolution recurses through l2.resolve_authority (the
  -- dispatcher), so a lite account may delegate to an L1 account or another lite one.
  CREATE TABLE IF NOT EXISTS lite_authority_account (
    name        TEXT  NOT NULL,
    role        TEXT  NOT NULL,
    ref_did     TEXT  NOT NULL,   -- the delegated-to account's DID / bare name
    weight      INT   NOT NULL,
    valid_from  INT   NOT NULL,
    valid_to    INT,
    CONSTRAINT pk_lite_authority_account PRIMARY KEY (name, role, ref_did, valid_from)
  );
  PERFORM hive.app_register_table(__schema, 'lite_authority_account', __schema);

  -- Global key-type registry for APP-DEFINED roles. Each declares its `editor_roles`:
  -- the roles whose authority (on the SAME account) may update that role -- the design's
  -- "default editor keys" (#214 create_new_key_type / framework §6.7 data-driven
  -- substitution). This is what replaces "owner gates everything": the built-in
  -- owner/posting roles stay owner-edited (handled in editor_roles_for, not stored here
  -- -- a registered table cannot be seeded at install), and an app-defined role (e.g.
  -- 'battle') can name a routine role like 'posting' as its editor. Per-account overrides
  -- of these defaults are deferred. Registered, so a forked-away create_new_key_type is
  -- rewound; rows are written only by l2_apply during block processing.
  CREATE TABLE IF NOT EXISTS lite_key_types (
    role_name     TEXT    NOT NULL,
    editor_roles  TEXT[]  NOT NULL,   -- roles allowed to update this role's authority
    created_block INT     NOT NULL,
    CONSTRAINT pk_lite_key_types PRIMARY KEY (role_name)
  );
  PERFORM hive.app_register_table(__schema, 'lite_key_types', __schema);

  -- standardized framework dedup + receipt + multi-part buffer tables
  PERFORM l2.setup_app_tables(__schema);

  -- On-chain identity of this app: the custom_json id it listens on (= the in-body
  -- `app` field). Defaults to the schema name; a deployment can override it at install
  -- (psql: SET custom.app_id = '...'; installer: --app-id=NAME) so test traffic lives in
  -- its own namespace and never collides with the release names. Install-time config,
  -- not chain state, so this table is deliberately NOT registered with HAF.
  CREATE TABLE IF NOT EXISTS app_config (
    key   TEXT NOT NULL,
    value TEXT NOT NULL,
    CONSTRAINT pk_app_config PRIMARY KEY (key)
  );
  INSERT INTO app_config (key, value)
  VALUES ('custom_json_id', COALESCE(NULLIF(current_setting('custom.app_id', true), ''), __schema))
  ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

  -- index to find our custom_jsons quickly
  PERFORM hive.create_custom_json_type_index(ARRAY[(SELECT value FROM app_config WHERE key = 'custom_json_id')]);
END
$$;

-- The custom_json id this installation listens on (see app_config above).
CREATE OR REPLACE FUNCTION custom_json_id()
RETURNS TEXT
LANGUAGE sql
STABLE
SET search_path TO lite_account, public
AS $$
  SELECT value FROM app_config WHERE key = 'custom_json_id'
$$;

CREATE INDEX IF NOT EXISTS idx_lite_authority_key_pubkey ON lite_authority_key (public_key);

-- The default editor keys for a role: which roles may update its authority. The built-in
-- owner/posting roles are owner-edited (not stored -- a registered table can't be seeded
-- at install); app-defined roles use the editor_roles they declared via
-- create_new_key_type. Returns NULL for an unknown (never-declared) role.
CREATE OR REPLACE FUNCTION editor_roles_for(_role TEXT)
RETURNS TEXT[]
LANGUAGE sql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  SELECT CASE
    WHEN _role IN ('owner', 'posting') THEN ARRAY['owner']
    ELSE (SELECT editor_roles FROM lite_key_types WHERE role_name = _role)
  END;
$$;

-- ---------------------------------------------------------------------------
-- Authority parsing: write one §6.3 authority object as the (name, role) version
-- effective from _block, block-versioning the temporal tables. Any prior open version
-- of (name, role) is closed at _block (valid_to = _block); the new members open at
-- _block. Used for both register_account (fresh account: nothing to close) and
-- update_authority (rotate an existing role, or introduce a new app-defined role).
-- An as-of query for block < _block sees the old authority; for block >= _block, new.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION store_authority(
    _name  TEXT,
    _role  TEXT,
    _auth  JSONB,
    _block INT
)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
DECLARE
  __threshold INT;
  __ka        JSONB;
  __aa        JSONB;
  __type      TEXT;
  __n_members INT := 0;
BEGIN
  IF _auth IS NULL OR jsonb_typeof(_auth) <> 'object' THEN
    RAISE EXCEPTION 'lite_account: % authority is not an object', _role;
  END IF;
  __threshold := (_auth->>'weight_threshold')::INT;
  IF __threshold IS NULL OR __threshold < 1 THEN
    RAISE EXCEPTION 'lite_account: % authority has an invalid weight_threshold', _role;
  END IF;

  -- close any open prior version of this (name, role) at this block
  UPDATE lite_authority_threshold SET valid_to = _block
    WHERE name = _name AND role = _role AND valid_to IS NULL AND valid_from < _block;
  UPDATE lite_authority_key SET valid_to = _block
    WHERE name = _name AND role = _role AND valid_to IS NULL AND valid_from < _block;
  UPDATE lite_authority_account SET valid_to = _block
    WHERE name = _name AND role = _role AND valid_to IS NULL AND valid_from < _block;

  -- the new version opens at _block (DO UPDATE handles a same-block re-write)
  INSERT INTO lite_authority_threshold(name, role, weight_threshold, valid_from)
    VALUES (_name, _role, __threshold, _block)
  ON CONFLICT (name, role, valid_from) DO UPDATE
    SET weight_threshold = EXCLUDED.weight_threshold, valid_to = NULL;

  FOR __ka IN SELECT * FROM jsonb_array_elements(COALESCE(_auth->'key_auths', '[]'::jsonb)) LOOP
    __type := __ka->'member'->>'type';
    IF __type <> 'secp256k1' THEN
      RAISE EXCEPTION 'lite_account: unsupported key member type % (M1 supports secp256k1)', __type;
    END IF;
    INSERT INTO lite_authority_key(name, role, member_type, public_key, weight, valid_from)
      VALUES (_name, _role, __type,
              hive.l2_pubkey_to_bytea(__ka->'member'->>'value'),
              (__ka->>'weight')::INT, _block)
    ON CONFLICT (name, role, member_type, public_key, valid_from) DO UPDATE
      SET weight = EXCLUDED.weight, valid_to = NULL;
    __n_members := __n_members + 1;
  END LOOP;

  FOR __aa IN SELECT * FROM jsonb_array_elements(COALESCE(_auth->'account_auths', '[]'::jsonb)) LOOP
    INSERT INTO lite_authority_account(name, role, ref_did, weight, valid_from)
      VALUES (_name, _role, __aa->>'member', (__aa->>'weight')::INT, _block)
    ON CONFLICT (name, role, ref_did, valid_from) DO UPDATE
      SET weight = EXCLUDED.weight, valid_to = NULL;
    __n_members := __n_members + 1;
  END LOOP;

  IF __n_members = 0 THEN
    RAISE EXCEPTION 'lite_account: % authority has no members', _role;
  END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- App callbacks — the only business logic.
-- ---------------------------------------------------------------------------

-- Authority each operation requires from the L2 signatures.
--   register_account     : a creation op authorized solely by the broadcaster's L1
--                          posting auth on the custom_json (spec §A.3 / framework §3) ->
--                          NO L2 signature (zero rows). (When register_account is later
--                          sent standalone, M2 will require an L2 sig satisfying owner.)
--   create_new_key_type  : declares a global role/key type -> permissionless for now
--                          (L1-broadcaster-authorized, first-come), no L2 signature.
--                          (Governance belongs in the on-chain app/requirements registry,
--                          framework §8B.1 -- deferred; flagged.)
--   update_authority     : authorized by the TARGET ROLE's default editor keys -- any of
--                          the editor_roles declared for that key type, on the same
--                          account (an OR group). owner/posting are owner-edited; an
--                          app-defined role uses whatever editors it declared. Evaluated
--                          AS OF the op's block against the authority BEFORE the change.
CREATE OR REPLACE FUNCTION l2_op_authority(_op JSONB)
RETURNS TABLE(account TEXT, role TEXT, alt_group INT)
LANGUAGE plpgsql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
DECLARE
  __editors TEXT[];
BEGIN
  IF _op->>'method' = 'register_account' THEN
    RETURN;   -- no L2 signature required (L1-broadcaster-authorized)

  ELSIF _op->>'method' = 'create_new_key_type' THEN
    RETURN;   -- no L2 signature required (permissionless, first-come)

  ELSIF _op->>'method' = 'update_authority' THEN
    __editors := editor_roles_for(_op->'args'->>'role');
    IF __editors IS NULL THEN
      RAISE EXCEPTION 'lite_account: update_authority for unknown key type %', _op->'args'->>'role';
    END IF;
    -- any one of the editor roles (on this account) suffices -> a single OR-group (0)
    RETURN QUERY
      SELECT 'did:lite:' || (_op->'args'->>'name'), er, 0
      FROM unnest(__editors) AS er;

  ELSE
    RAISE EXCEPTION 'unknown lite_account method: %', _op->>'method';
  END IF;
END
$$;

-- hived's account-name grammar (libraries/protocol/authority.cpp check_account_name):
-- HIVE_MIN/MAX_ACCOUNT_NAME_LENGTH 3..16; '.'-separated segments of at least 3 chars,
-- each [a-z] first, [a-z0-9] last, [a-z0-9-] in between.
CREATE OR REPLACE FUNCTION is_valid_name(_name TEXT)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT length(_name) BETWEEN 3 AND 16
     AND _name ~ '^[a-z][a-z0-9-]+[a-z0-9](\.[a-z][a-z0-9-]+[a-z0-9])*$'
$$;

-- Does an L1 account named _name exist as of block _block_num? Fork-aware AND independent
-- of the block range being processed: the context's accounts_view scopes names to this
-- app's fork (but to the END of the range in flight, so it alone would make the answer
-- depend on range size); the framework's block-stamped authority rows pin existence to
-- the account's creation block (genesis/account_create*/claimed/pow all open an authority
-- in that block). A consensus rule must give the same answer in massive and live sync.
CREATE OR REPLACE FUNCTION l1_account_exists(_name TEXT, _block_num INT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM accounts_view a                                      -- context view (fork-aware)
    JOIN l2.authority_threshold t ON t.account_id = a.id
    WHERE a.name = _name AND t.valid_from <= _block_num
  )
$$;

-- Apply one already-authorized operation.
CREATE OR REPLACE FUNCTION l2_apply(_op JSONB, _block_num INT)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
DECLARE
  __name    TEXT;
  __role    TEXT;
  __editors TEXT[];
BEGIN
  IF _op->>'method' = 'register_account' THEN
    __name := _op->'args'->>'name';
    -- name grammar = hived's check_account_name (so a lite name can later be carried over
    -- to L1 at graduation): 3..16 chars, dot-separated segments of >= 3 chars, each
    -- starting with a letter and ending with a letter or digit, hyphens allowed inside.
    IF __name IS NULL OR NOT is_valid_name(__name) THEN
      RAISE EXCEPTION 'lite_account: invalid name %', __name;
    END IF;
    -- no collision with an L1 account that exists as of this block (one-way only: L1
    -- does not know lite names, so a later L1 account of the same name is possible and
    -- graduation may then need a different name)
    IF l1_account_exists(__name, _block_num) THEN
      RAISE EXCEPTION 'lite_account: name % is an existing Hive account', __name;
    END IF;
    -- uniqueness in the global lite namespace
    INSERT INTO lite_accounts(name, created_block) VALUES (__name, _block_num);  -- PK conflict => name_taken
    -- the two roles (spec §A.3): a precious owner + a routine posting
    PERFORM store_authority(__name, 'owner',   _op->'args'->'owner',   _block_num);
    PERFORM store_authority(__name, 'posting', _op->'args'->'posting', _block_num);

  ELSIF _op->>'method' = 'create_new_key_type' THEN
    __role := _op->'args'->>'role';
    -- role grammar: a role/key-type name (lowercase, <= 32 chars)
    IF __role IS NULL OR __role !~ '^[a-z][a-z0-9_]{0,31}$' THEN
      RAISE EXCEPTION 'lite_account: invalid role %', __role;
    END IF;
    -- the built-in roles are reserved (owner-edited; not redefinable)
    IF __role IN ('owner', 'active', 'posting', 'memo') THEN
      RAISE EXCEPTION 'lite_account: role % is reserved', __role;
    END IF;
    __editors := ARRAY(SELECT jsonb_array_elements_text(COALESCE(_op->'args'->'editor_roles', '[]'::jsonb)));
    IF array_length(__editors, 1) IS NULL THEN
      RAISE EXCEPTION 'lite_account: key type % declares no editor_roles', __role;
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(__editors) AS er WHERE er !~ '^[a-z][a-z0-9_]{0,31}$') THEN
      RAISE EXCEPTION 'lite_account: key type % has an invalid editor role', __role;
    END IF;
    -- first-come: a PK conflict on an already-declared key type => rejected
    INSERT INTO lite_key_types(role_name, editor_roles, created_block)
      VALUES (__role, __editors, _block_num);

  ELSIF _op->>'method' = 'update_authority' THEN
    __name := _op->'args'->>'name';
    __role := _op->'args'->>'role';
    -- the account must exist (register_account first)
    IF NOT EXISTS (SELECT 1 FROM lite_accounts WHERE name = __name) THEN
      RAISE EXCEPTION 'lite_account: update_authority for unknown account %', __name;
    END IF;
    -- the role must be a built-in or a declared key type (so its default editor keys are
    -- known; the authorization in l2_op_authority already required this)
    IF editor_roles_for(__role) IS NULL THEN
      RAISE EXCEPTION 'lite_account: update_authority for unknown key type %', __role;
    END IF;
    -- re-version (name, role) at this block from the supplied authority (this also
    -- creates the per-account authority the first time the role is set on the account)
    PERFORM store_authority(__name, __role, _op->'args'->'authority', _block_num);
  END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- The lite resolver (registered with the framework for DID method `lite`).
--
-- Decides whether `_signer_keys` satisfy the (lite-account `_name`, `_role`)
-- authority AS OF `_as_of_block`, recursively. Same weighted-threshold algorithm as
-- l2.check_authority, over the lite temporal tables; for account members it recurses
-- through l2.resolve_authority (the dispatcher) so delegation crosses account types.
-- _max_depth bounds the recursion (decremented before each delegated call) and is
-- the cycle guard.
--
-- Signature MUST match the framework's registered-resolver contract:
--   fn(_id TEXT, _role TEXT, _signer_keys BYTEA[], _as_of_block INT, _max_depth INT)
-- _role is free-form (an app-defined role like 'battle' resolves the same way as the
-- standard 'owner'/'posting').
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION lite_resolve(
    _name        TEXT,
    _role        TEXT,
    _signer_keys BYTEA[],
    _as_of_block INT,
    _max_depth   INT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
DECLARE
  __threshold INT;
  __sum       INT := 0;
  __member    RECORD;
BEGIN
  -- the (name, role) authority effective at _as_of_block
  SELECT weight_threshold INTO __threshold
  FROM lite_authority_threshold
  WHERE name = _name AND role = _role
    AND valid_from <= _as_of_block AND (valid_to IS NULL OR _as_of_block < valid_to);
  IF __threshold IS NULL THEN
    RETURN FALSE;   -- no such lite account / role at that block
  END IF;

  -- keys first (cheap, no recursion)
  SELECT COALESCE(SUM(weight), 0) INTO __sum
  FROM lite_authority_key
  WHERE name = _name AND role = _role
    AND valid_from <= _as_of_block AND (valid_to IS NULL OR _as_of_block < valid_to)
    AND public_key = ANY(_signer_keys);
  IF __sum >= __threshold THEN
    RETURN TRUE;
  END IF;

  IF _max_depth <= 0 THEN
    RETURN FALSE;   -- can't satisfy with keys, recursion budget exhausted
  END IF;

  -- account members: recurse via the dispatcher (cross-type delegation), same role
  FOR __member IN
    SELECT ref_did, weight FROM lite_authority_account
    WHERE name = _name AND role = _role
      AND valid_from <= _as_of_block AND (valid_to IS NULL OR _as_of_block < valid_to)
  LOOP
    IF l2.resolve_authority(__member.ref_did, _role, _signer_keys, _as_of_block, _max_depth - 1) THEN
      __sum := __sum + __member.weight;
      IF __sum >= __threshold THEN
        RETURN TRUE;
      END IF;
    END IF;
  END LOOP;

  RETURN FALSE;
END
$$;

-- Register the resolver so l2.resolve_authority('did:lite:<name>', ...) dispatches here.
SELECT l2.register_resolver('lite', 'lite_account.lite_resolve');

-- ---------------------------------------------------------------------------
-- Main loop — the generic framework driver (classic eternal CALL / bounded test form).
-- Depends on the framework app `l2`: a lite account may delegate to an L1 account
-- (account_auths with a did:hive member), and resolving that reads the framework's
-- temporal L1 authority store as of the op's block -- so this app must never run
-- ahead of `l2`; the HAF application registry (registration below) enforces that.
-- No SET search_path (must stay non-atomic for app_next_iteration's commits; it
-- inherits the caller's path, which puts this app's schema first).
-- ---------------------------------------------------------------------------
-- Per-range work (recorded in the HAF application registry; CALLed by a generic driver
-- and dispatched to by l2.app_main): every L2 custom_json carrying this installation's
-- custom_json id. search_path pinned so the context views / l2_* tables resolve
-- unqualified from a driver session as well.
CREATE OR REPLACE PROCEDURE process_blocks(_block_range hive.blocks_range)
LANGUAGE plpgsql
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
BEGIN
  PERFORM l2.process_block_range(custom_json_id(), _block_range.first_block, _block_range.last_block, current_schema());
END
$$;

CREATE OR REPLACE PROCEDURE main(IN _context hive.context_name, IN _max_block INT = NULL)
LANGUAGE plpgsql
AS $$
BEGIN
  CALL l2.app_main(_context, _max_block);
END
$$;

-- Register with the HAF application registry (haf#341); per-range procedure = the
-- process_blocks above (l2.register_app finds it and does not generate one).
SELECT l2.register_app('lite_account'::hive.context_name, ARRAY['l2']::hive.context_name[]);
