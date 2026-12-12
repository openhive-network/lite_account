-- lite_account — a lite-account app built on the l2_framework (issue hive/haf#214).
--
-- Lite accounts are L2-native accounts that are NOT L1 Hive accounts. They are
-- identified by a DID `did:lite:<name>` (method `lite`, name globally unique in the
-- lite namespace, instant-comment spec §A.1) and carry the SAME expressive authority
-- model as L1 accounts: per-role weight_threshold + weighted key members + weighted
-- account members that may delegate to any account type (recursive, cross-type).
--
-- Scope (authority layer): the `register_account`, `update_authority` and `link` ops +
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
--
-- scripts/install_app.sh runs this file in ONE transaction (psql -1), so an interrupted
-- install leaves no context behind and the next run starts over: nothing here may be a
-- statement that refuses a transaction block (CREATE INDEX CONCURRENTLY, VACUUM, a CALL
-- of a procedure that COMMITs, ...).

-- ---------------------------------------------------------------------------
-- Context + tables
-- ---------------------------------------------------------------------------
-- The context's synchronization stages, as l2's: ranges of up to 10k blocks while it is
-- more than 101 blocks behind head, one block at a time near it. A context without
-- stages is handed one block per iteration and attached/detached around each.
CREATE OR REPLACE FUNCTION synchronization_stages()
RETURNS hive.application_stages
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT ARRAY[
    hive.stage('MASSIVE_PROCESSING', 101, 10000, '10 seconds'),
    hive.live_stage()
  ]::hive.application_stages
$$;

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
    RAISE NOTICE 'Context % already exists; skipping its creation.', __schema;
    RETURN;
  END IF;

  -- Optional start block (custom.start_block = block number, or 'head' for HAF's current
  -- irreversible block): blocks before it are never scanned. Only sound when no op of this
  -- app can precede it (a fresh deployment, or a new custom_json namespace); L1 history the
  -- app relies on (authorities, accounts) comes from the framework, which always syncs from
  -- genesis. HAF lets the block be set only while the context is detached, as a context
  -- created with stages starts; app_next_iteration attaches it when it reaches live.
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
    _stages => synchronization_stages()
  );
  IF __first_block IS NOT NULL AND __first_block > 1 THEN
    PERFORM hive.app_set_current_block_num(__schema, __first_block - 1);
    RAISE NOTICE 'Context % starts at block % (earlier blocks are not scanned).', __schema, __first_block;
  END IF;

  -- the lite-account registry: one row per created lite account (name uniqueness).
  -- linked_account / linked_block: the L1 account it graduated to, set once by `link`.
  CREATE TABLE IF NOT EXISTS lite_accounts (
    name           TEXT NOT NULL,
    created_block  INT  NOT NULL,
    linked_account TEXT,
    linked_block   INT,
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
  -- expires / meta are part of the signed authority object (so of the version): expires
  -- is evaluated lazily against block time by lite_resolve (never on owner); meta is an
  -- uninterpreted client object (kind / signer origin / label) a UI reads back.
  CREATE TABLE IF NOT EXISTS lite_authority_key (
    name         TEXT      NOT NULL,
    role         TEXT      NOT NULL,
    member_type  TEXT      NOT NULL,   -- 'secp256k1' (others later)
    public_key   BYTEA     NOT NULL,   -- 33-byte compressed secp256k1 pubkey
    weight       INT       NOT NULL,
    valid_from   INT       NOT NULL,
    valid_to     INT,
    expires      TIMESTAMP,            -- UTC; the member counts only while block time < expires
    meta         JSONB,                -- optional client metadata object, stored verbatim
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

  -- Partial index on hafd.operations for our custom_jsons. Registered, not built: hived's
  -- index controller builds it CONCURRENTLY (once the id exists in hafd.custom_json_types),
  -- so the install never holds the lock hived's writer needs on hafd.operations.
  PERFORM hive.register_custom_json_type_index(__schema, ARRAY[(SELECT value FROM app_config WHERE key = 'custom_json_id')]);
END
$$;

-- ---------------------------------------------------------------------------
-- Schema upgrades. Re-running the installer is how an installed node is upgraded, and
-- the block above returns early once the context exists, so a changed CREATE TABLE never
-- reaches a deployed database. RULE: a column added to an existing table is ALSO listed
-- in the block below (a constraint gets an equivalent guarded statement there), never
-- only in its CREATE TABLE. Everything here must be a no-op on the current schema, and
-- it runs before any function that depends on it is (re)created.
--
-- The tables are registered with HAF, whose event trigger refuses ANY ALTER TABLE on
-- them (even an `ADD COLUMN IF NOT EXISTS` that changes nothing) while their shadow
-- tables hold reversible-block rows -- always the case on a live forking node. Hence
-- the ALTER runs only when a column is actually missing, after detaching the context:
-- that rewinds it to the last irreversible block (emptying the shadow tables), and the
-- app loop re-attaches it and reprocesses those few blocks once it runs again.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  __schema VARCHAR;
  __alter  RECORD;
BEGIN
  SHOW SEARCH_PATH INTO __schema;
  FOR __alter IN
    SELECT c.tbl, string_agg(format('ADD COLUMN %I %s', c.col, c.typ), ', ') AS adds
    FROM (VALUES
      -- key member expiry + client metadata; existing rows stay NULL (no expiry)
      ('lite_authority_key', 'expires', 'TIMESTAMP'),
      ('lite_authority_key', 'meta',    'JSONB'),
      -- the graduated L1 account (link); existing accounts stay NULL (unlinked)
      ('lite_accounts', 'linked_account', 'TEXT'),
      ('lite_accounts', 'linked_block',   'INT')
    ) AS c(tbl, col, typ)
    WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns ic
                      WHERE ic.table_schema = __schema AND ic.table_name = c.tbl
                        AND ic.column_name = c.col)
    GROUP BY c.tbl
  LOOP
    IF hive.app_context_is_attached(__schema) THEN
      PERFORM hive.app_context_detach(__schema);
      RAISE NOTICE 'Context % detached for the schema upgrade; the app re-attaches it.', __schema;
    END IF;
    EXECUTE format('ALTER TABLE %I.%I %s', __schema, __alter.tbl, __alter.adds);
    RAISE NOTICE 'Upgraded %.%: %', __schema, __alter.tbl, __alter.adds;
  END LOOP;

  -- A context created before it had stages (see synchronization_stages). HAF has no API
  -- to change a context's stages; its loop re-reads the column at every iteration, so a
  -- running app switches to them at its next one.
  UPDATE hafd.contexts SET stages = synchronization_stages()
  WHERE name = __schema AND stages IS NULL;
  IF FOUND THEN
    RAISE NOTICE 'Context % given synchronization stages %', __schema, synchronization_stages();
  END IF;
END
$$;

-- Block processing reads hafd.operations by block range, hafd.blocks by number and
-- hafd.accounts by name, besides the framework's and this app's own tables: all indexes
-- HAF keeps through a keep-monotonic massive sync, so the context may process blocks while
-- hived still replays (it still never runs ahead of `l2`). Outside the creation block so
-- a reinstall opts in as well; a HAF without the call processes blocks once it is ready.
DO $$
DECLARE
  __schema VARCHAR;
BEGIN
  SHOW SEARCH_PATH INTO __schema;
  IF to_regprocedure('hive.app_context_set_early_block_processing(hive.contexts_group, boolean)') IS NOT NULL THEN
    PERFORM hive.app_context_set_early_block_processing(ARRAY[__schema]::hive.contexts_group);
  ELSE
    RAISE NOTICE 'HAF has no hive.app_context_set_early_block_processing(); % processes blocks once HAF is ready', __schema;
  END IF;
END
$$;

-- the pre-signer-keys l2_apply: the framework calls the three-argument one when it
-- exists, so the old overload (no posting self-removal check) would only linger
DROP FUNCTION IF EXISTS l2_apply(JSONB, INT);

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
-- RFC 8785 (JCS) size of a JSON value, for the cap on a key member's `meta`. Only the
-- length is needed, so member order (JCS sorts object keys) is irrelevant; PostgreSQL's
-- JSON string escaping is JCS's (", \, \b \f \n \r \t, other controls as \u00xx, nothing
-- else); numbers are serialized as an ECMAScript Number (shortest round-trip digits, the
-- float8 output under extra_float_digits = 1, pinned so the answer is session-independent).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION jcs_number(_v DOUBLE PRECISION)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
SET extra_float_digits TO 1
AS $$
DECLARE
  __m      TEXT[] := regexp_match(_v::TEXT, '^(-?)(\d+)(?:\.(\d+))?(?:e([+-]\d+))?$');
  __digits TEXT   := __m[2] || COALESCE(__m[3], '');
  __n      INT    := length(__m[2]) + COALESCE(__m[4]::INT, 0);   -- value = 0.<digits> * 10^__n
  __k      INT;
BEGIN
  __n := __n - (length(__digits) - length(ltrim(__digits, '0')));
  __digits := rtrim(ltrim(__digits, '0'), '0');
  IF __digits = '' THEN
    RETURN '0';
  END IF;
  __k := length(__digits);
  RETURN __m[1] || CASE
    WHEN __k <= __n AND __n <= 21 THEN __digits || repeat('0', __n - __k)
    WHEN 0 < __n AND __n <= 21 THEN substr(__digits, 1, __n) || '.' || substr(__digits, __n + 1)
    WHEN -6 < __n AND __n <= 0 THEN '0.' || repeat('0', -__n) || __digits
    ELSE substr(__digits, 1, 1) || CASE WHEN __k > 1 THEN '.' || substr(__digits, 2) ELSE '' END
         || 'e' || CASE WHEN __n - 1 >= 0 THEN '+' ELSE '-' END || abs(__n - 1)::TEXT
  END;
END
$$;

CREATE OR REPLACE FUNCTION jcs_length(_v JSONB)
RETURNS INT
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO lite_account, public
AS $$
BEGIN
  RETURN CASE jsonb_typeof(_v)
    WHEN 'object' THEN 1 + COALESCE((
      SELECT sum(octet_length(to_json(e.key)::TEXT) + 1 + jcs_length(e.value) + 1)
      FROM jsonb_each(_v) AS e), 1)::INT
    WHEN 'array' THEN 1 + COALESCE((
      SELECT sum(jcs_length(e) + 1) FROM jsonb_array_elements(_v) AS e), 1)::INT
    WHEN 'string' THEN octet_length(to_json(_v #>> '{}')::TEXT)
    WHEN 'number' THEN octet_length(jcs_number((_v #>> '{}')::DOUBLE PRECISION))
    WHEN 'boolean' THEN octet_length(_v::TEXT)
    ELSE 4   -- null
  END;
END
$$;

-- ---------------------------------------------------------------------------
-- Authority parsing: the members of one §6.3 authority object, validated. Shared by
-- store_authority (which writes them) and the posting self-removal rule (which compares
-- them with the current version), so both read the object identically.
--
-- key_auths[]: { member: {type, value}, weight, expires?, meta? }
--   expires: 'YYYY-MM-DDTHH:MM:SS' (UTC, no zone -- the L2 `expiration` format)
--   meta:    an object of at most 2048 bytes in JCS form, stored verbatim
-- account_auths[]: { member: <DID or bare L1 name>, weight } (no expires / meta)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION authority_key_members(_role TEXT, _auth JSONB)
RETURNS TABLE(member_type TEXT, public_key BYTEA, weight INT, expires TIMESTAMP, meta JSONB)
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
DECLARE
  __ka JSONB;
BEGIN
  FOR __ka IN SELECT * FROM jsonb_array_elements(COALESCE(_auth->'key_auths', '[]'::jsonb)) LOOP
    member_type := __ka->'member'->>'type';
    IF member_type IS DISTINCT FROM 'secp256k1' THEN
      RAISE EXCEPTION 'lite_account: unsupported key member type % (M1 supports secp256k1)', member_type;
    END IF;
    public_key := hive.l2_pubkey_to_bytea(__ka->'member'->>'value');
    weight := (__ka->>'weight')::INT;

    expires := NULL;
    IF __ka ? 'expires' THEN
      IF _role = 'owner' THEN
        RAISE EXCEPTION 'lite_account: an owner key member may not carry expires';
      END IF;
      IF jsonb_typeof(__ka->'expires') IS DISTINCT FROM 'string'
         OR __ka->>'expires' !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$' THEN
        RAISE EXCEPTION 'lite_account: key member expires must be YYYY-MM-DDTHH:MM:SS (UTC)';
      END IF;
      expires := (__ka->>'expires')::TIMESTAMP;
    END IF;

    meta := __ka->'meta';
    IF meta IS NOT NULL THEN
      IF jsonb_typeof(meta) <> 'object' THEN
        RAISE EXCEPTION 'lite_account: key member meta must be an object';
      END IF;
      IF jcs_length(meta) > 2048 THEN
        RAISE EXCEPTION 'lite_account: key member meta exceeds 2048 bytes (JCS)';
      END IF;
    END IF;
    RETURN NEXT;
  END LOOP;
END
$$;

CREATE OR REPLACE FUNCTION authority_account_members(_auth JSONB)
RETURNS TABLE(ref_did TEXT, weight INT)
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  __aa JSONB;
BEGIN
  FOR __aa IN SELECT * FROM jsonb_array_elements(COALESCE(_auth->'account_auths', '[]'::jsonb)) LOOP
    IF __aa ? 'expires' OR __aa ? 'meta' THEN
      RAISE EXCEPTION 'lite_account: expires / meta apply to key members only';
    END IF;
    ref_did := __aa->>'member';
    weight := (__aa->>'weight')::INT;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ---------------------------------------------------------------------------
-- Write one §6.3 authority object as the (name, role) version effective from _block,
-- block-versioning the temporal tables. Every open row of (name, role) -- an expired
-- but never rotated member included -- is closed at _block (valid_to = _block); the new
-- members open at _block. Used for both register_account (fresh account: nothing to
-- close) and update_authority (rotate an existing role, or introduce a new app-defined
-- role). An as-of query for block < _block sees the old authority; for block >= _block,
-- new. A second write in the same block replaces that block's version outright.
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
  __n_members INT;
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

  -- drop a version an earlier op of this block wrote, so a member it had and this one
  -- omits does not stay open
  DELETE FROM lite_authority_threshold WHERE name = _name AND role = _role AND valid_from = _block;
  DELETE FROM lite_authority_key WHERE name = _name AND role = _role AND valid_from = _block;
  DELETE FROM lite_authority_account WHERE name = _name AND role = _role AND valid_from = _block;

  INSERT INTO lite_authority_threshold(name, role, weight_threshold, valid_from)
    VALUES (_name, _role, __threshold, _block);

  -- a member listed twice violates the primary key -> the op is rejected
  INSERT INTO lite_authority_key(name, role, member_type, public_key, weight, valid_from, expires, meta)
    SELECT _name, _role, k.member_type, k.public_key, k.weight, _block, k.expires, k.meta
    FROM authority_key_members(_role, _auth) AS k;
  GET DIAGNOSTICS __n_members = ROW_COUNT;

  INSERT INTO lite_authority_account(name, role, ref_did, weight, valid_from)
    SELECT _name, _role, a.ref_did, a.weight, _block
    FROM authority_account_members(_auth) AS a;

  IF __n_members = 0 AND NOT FOUND THEN
    RAISE EXCEPTION 'lite_account: % authority has no members', _role;
  END IF;
END
$$;

-- Is _auth, signed by _signer_keys, a posting self-removal (D4)? True iff it restates
-- the current (name, role) authority with the same weight_threshold and account members,
-- keeps every key member whose key did not sign identical (weight, expires, meta), and
-- drops exactly the key members whose keys signed -- at least one. Anything else (an
-- addition, a replacement, a changed expires or threshold, removing a key that did not
-- sign) is not a self-removal. Expired but unrotated members are part of the current
-- authority and must be restated like any other.
CREATE OR REPLACE FUNCTION is_self_removal(_name TEXT, _role TEXT, _auth JSONB, _signer_keys BYTEA[])
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  WITH cur_keys AS (
    SELECT member_type, public_key, weight, expires, meta FROM lite_authority_key
    WHERE name = _name AND role = _role AND valid_to IS NULL
  ), new_keys AS (
    SELECT * FROM authority_key_members(_role, _auth)
  ), cur_accounts AS (
    SELECT ref_did, weight FROM lite_authority_account
    WHERE name = _name AND role = _role AND valid_to IS NULL
  ), new_accounts AS (
    SELECT * FROM authority_account_members(_auth)
  )
  SELECT
    (_auth->>'weight_threshold')::INT IS NOT DISTINCT FROM (
      SELECT weight_threshold FROM lite_authority_threshold
      WHERE name = _name AND role = _role AND valid_to IS NULL)
    AND NOT EXISTS (SELECT * FROM new_keys EXCEPT ALL SELECT * FROM cur_keys)
    AND NOT EXISTS (
      SELECT 1 FROM cur_keys c
      WHERE (c.public_key = ANY(_signer_keys))
          = EXISTS (SELECT 1 FROM new_keys n WHERE n.member_type = c.member_type AND n.public_key = c.public_key))
    AND EXISTS (SELECT 1 FROM cur_keys WHERE public_key = ANY(_signer_keys))
    AND NOT EXISTS (SELECT * FROM new_accounts EXCEPT ALL SELECT * FROM cur_accounts)
    AND NOT EXISTS (SELECT * FROM cur_accounts EXCEPT ALL SELECT * FROM new_accounts)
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
--                          For role 'posting', posting itself is a further alternative:
--                          a posting key may remove itself (D4). That edit is narrowed in
--                          l2_apply, which knows the signer keys; this callback only says
--                          the transaction may proceed that far.
--   link                 : binds the lite account to the L1 account it graduated to ->
--                          the lite account's posting authority.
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
    IF _op->'args'->>'role' = 'posting' THEN
      __editors := __editors || 'posting'::TEXT;
    END IF;
    -- any one of the editor roles (on this account) suffices -> a single OR-group (0)
    RETURN QUERY
      SELECT 'did:lite:' || (_op->'args'->>'name'), er, 0
      FROM unnest(__editors) AS er;

  ELSIF _op->>'method' = 'link' THEN
    -- the binding is permanent, so it takes the precious credential, not a device key
    RETURN QUERY SELECT 'did:lite:' || (_op->'args'->>'name'), 'owner'::TEXT, 0;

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

-- Is role _role of L1 account _name, as of block _block_num, held by the key _key alone?
-- Read from the framework's block-stamped authority mirror (the same rows
-- l1_account_exists relies on). For owner/active/posting that is exactly the authority
-- the graduation gateway creates: weight_threshold 1, one key member _key of weight 1, no
-- account member. For memo (a single key, not a weighted authority) it is the one key
-- member being _key; its mirrored weight/threshold carry no meaning and are not compared.
CREATE OR REPLACE FUNCTION l1_role_held_by_key(_name TEXT, _role TEXT, _key BYTEA, _block_num INT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  WITH acct AS (
    SELECT id FROM accounts_view WHERE name = _name           -- context view (fork-aware)
  ), keys AS (
    SELECT k.public_key, k.weight
    FROM l2.authority_key k JOIN acct ON k.account_id = acct.id
    WHERE k.role::TEXT = _role
      AND k.valid_from <= _block_num AND (k.valid_to IS NULL OR k.valid_to > _block_num)
  )
  SELECT (SELECT count(*) FROM keys) = 1
     AND EXISTS (SELECT 1 FROM keys WHERE public_key = _key AND (_role = 'memo' OR weight = 1))
     AND (_role = 'memo' OR (
           EXISTS (SELECT 1
                   FROM l2.authority_threshold t JOIN acct ON t.account_id = acct.id
                   WHERE t.role::TEXT = _role AND t.weight_threshold = 1
                     AND t.valid_from <= _block_num AND (t.valid_to IS NULL OR t.valid_to > _block_num))
       AND NOT EXISTS (SELECT 1
                       FROM l2.authority_account a JOIN acct ON a.account_id = acct.id
                       WHERE a.role::TEXT = _role
                         AND a.valid_from <= _block_num AND (a.valid_to IS NULL OR a.valid_to > _block_num))))
$$;

-- An l2_apply refusal whose error starts with this is an authorization refusal: the
-- framework records every l2_apply raise as 'rejected', and process_blocks rewrites
-- these receipts to 'auth_failed'. Nothing else raises a message with this prefix (other
-- messages that quote op input start with their own fixed text).
CREATE OR REPLACE FUNCTION auth_failed_prefix()
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT 'lite_account: auth_failed: '
$$;

-- Apply one already-authorized operation. _signer_keys are the transaction's recovered
-- signer keys (l2_framework three-argument form); only update_authority(posting) uses
-- them, to tell an owner-signed edit from a posting self-removal.
DROP FUNCTION IF EXISTS l2_apply(JSONB, INT);
CREATE OR REPLACE FUNCTION l2_apply(_op JSONB, _block_num INT, _signer_keys BYTEA[])
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
DECLARE
  __name    TEXT;
  __role    TEXT;
  __editors TEXT[];
  __account TEXT;
  __linked  TEXT;
  __keys    JSONB;
  __held    BOOLEAN;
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
    IF EXISTS (SELECT 1 FROM lite_accounts WHERE name = __name) THEN
      RAISE EXCEPTION 'lite_account: name taken: % is already a lite account', __name;
    END IF;
    INSERT INTO lite_accounts(name, created_block) VALUES (__name, _block_num);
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
    -- l2_op_authority let posting through for role posting; unless the signers also
    -- satisfy an editor role, the edit must be the signers removing themselves
    IF __role = 'posting'
       AND NOT EXISTS (SELECT 1 FROM unnest(editor_roles_for(__role)) AS er
                       WHERE l2.resolve_authority('did:lite:' || __name, er, _signer_keys, _block_num))
       AND NOT is_self_removal(__name, __role, _op->'args'->'authority', _signer_keys) THEN
      RAISE EXCEPTION '%a posting-signed update_authority may only remove its own signing keys',
        auth_failed_prefix();
    END IF;
    -- re-version (name, role) at this block from the supplied authority (this also
    -- creates the per-account authority the first time the role is set on the account)
    PERFORM store_authority(__name, __role, _op->'args'->'authority', _block_num);

  ELSIF _op->>'method' = 'link' THEN
    __name := _op->'args'->>'name';
    __account := _op->'args'->>'account';
    IF NOT EXISTS (SELECT 1 FROM lite_accounts WHERE name = __name) THEN
      RAISE EXCEPTION 'lite_account: link for unknown account %', __name;
    END IF;
    -- the target's keys, inside the signed payload: only an account held by keys the
    -- owner signed for can be bound (a relay or gateway that created the account with
    -- other keys cannot reuse the signature)
    __keys := _op->'args'->'keys';
    IF jsonb_typeof(__keys) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'lite_account: link requires keys';
    END IF;
    __role := (SELECT r FROM unnest(ARRAY['owner', 'active', 'posting', 'memo']) AS r
               WHERE jsonb_typeof(__keys->r) IS DISTINCT FROM 'string' LIMIT 1);
    IF __role IS NOT NULL THEN
      RAISE EXCEPTION 'lite_account: link requires keys.%', __role;
    END IF;
    IF __account IS NULL OR NOT l1_account_exists(__account, _block_num) THEN
      RAISE EXCEPTION 'lite_account: link target % is not a Hive account', __account;
    END IF;
    -- one binding per lite account: the first link stands
    SELECT linked_account INTO __linked FROM lite_accounts WHERE name = __name;
    IF __linked IS NOT NULL THEN
      RAISE EXCEPTION 'lite_account: % is already linked to %', __name, __linked;
    END IF;
    -- hive.l2_pubkey_to_bytea raises on a malformed key (=> rejected)
    SELECT bool_and(l1_role_held_by_key(__account, r, hive.l2_pubkey_to_bytea(__keys->>r), _block_num))
      INTO __held
      FROM unnest(ARRAY['owner', 'active', 'posting', 'memo']) AS r;
    IF NOT __held THEN
      RAISE EXCEPTION 'lite_account: link target % is not held by the signed keys', __account;
    END IF;
    UPDATE lite_accounts SET linked_account = __account, linked_block = _block_num
      WHERE name = __name;
  END IF;
END
$$;

-- The time of block _block_num, from this app context's blocks_view (fork-aware; NULL
-- for a block the context has not reached).
CREATE OR REPLACE FUNCTION block_time(_block_num INT)
RETURNS TIMESTAMP
LANGUAGE sql
STABLE
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  SELECT created_at FROM blocks_view WHERE num = _block_num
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
  __threshold  INT;
  __sum        INT := 0;
  __member     RECORD;
  __block_time TIMESTAMP;
BEGIN
  -- the (name, role) authority effective at _as_of_block
  SELECT weight_threshold INTO __threshold
  FROM lite_authority_threshold
  WHERE name = _name AND role = _role
    AND valid_from <= _as_of_block AND (valid_to IS NULL OR _as_of_block < valid_to);
  IF __threshold IS NULL THEN
    RETURN FALSE;   -- no such lite account / role at that block
  END IF;

  -- keys first (cheap, no recursion). A member with expires counts only while the
  -- block's time is before it (lazy expiry: nothing closes the row when it lapses); with
  -- the block not visible in this context, such a member does not count.
  __block_time := block_time(_as_of_block);
  SELECT COALESCE(SUM(weight), 0) INTO __sum
  FROM lite_authority_key
  WHERE name = _name AND role = _role
    AND valid_from <= _as_of_block AND (valid_to IS NULL OR _as_of_block < valid_to)
    AND (expires IS NULL OR __block_time < expires)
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
-- Read: every current and historical member of a lite account's authorities, with what a
-- "Devices" UI shows. One row per member version: key members carry member_type +
-- public_key (STM text), account members member_type 'account' + ref_did. weight_threshold
-- is the threshold of the member's version. effective_until is when the member stopped
-- (or will stop) counting: the earlier of its rotation block's time and its expires
-- (NULL while neither applies). active: still in the current version and not expired as
-- of the time of the last block this app has processed.
-- ---------------------------------------------------------------------------
-- SECURITY DEFINER: a read API for other roles (the gateway's GET /names/{name}/authority,
-- a hivemind wrapper), which need only EXECUTE; the app's tables and context views are read
-- as the installing owner. search_path is pinned above, as the definer rule requires.
CREATE OR REPLACE FUNCTION authority_view(_name TEXT)
RETURNS TABLE(
  role             TEXT,
  member_type      TEXT,
  public_key       TEXT,
  ref_did          TEXT,
  weight           INT,
  weight_threshold INT,
  valid_from       INT,
  valid_to         INT,
  expires          TIMESTAMP,
  meta             JSONB,
  effective_until  TIMESTAMP,
  active           BOOLEAN
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  WITH head AS (
    SELECT block_time(hive.app_get_current_block_num('lite_account'::hive.context_name)) AS t
  ), members AS (
    SELECT k.role, k.member_type, hive.public_key_to_string(k.public_key) AS public_key,
           NULL::TEXT AS ref_did, k.weight, k.valid_from, k.valid_to, k.expires, k.meta
    FROM lite_authority_key k WHERE k.name = _name
    UNION ALL
    SELECT a.role, 'account', NULL, a.ref_did, a.weight, a.valid_from, a.valid_to, NULL, NULL
    FROM lite_authority_account a WHERE a.name = _name
  )
  SELECT m.role, m.member_type, m.public_key, m.ref_did, m.weight, t.weight_threshold,
         m.valid_from, m.valid_to, m.expires, m.meta,
         LEAST(block_time(m.valid_to), m.expires),
         COALESCE(m.valid_to IS NULL AND (m.expires IS NULL OR m.expires > head.t), FALSE)
  FROM members m
  JOIN lite_authority_threshold t
    ON t.name = _name AND t.role = m.role AND t.valid_from = m.valid_from
  CROSS JOIN head
  ORDER BY m.role, m.valid_from, m.member_type, m.public_key, m.ref_did
$$;

-- Read: the L1 account a lite account was linked to and the block of the link; no row
-- while it is unlinked (or unknown). SECURITY DEFINER for the same reason as
-- authority_view.
CREATE OR REPLACE FUNCTION linked_account(_name TEXT)
RETURNS TABLE(account TEXT, block_num INT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO lite_account, l2, hive, hafd, public
AS $$
  SELECT linked_account, linked_block FROM lite_accounts
  WHERE name = _name AND linked_account IS NOT NULL
$$;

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
DECLARE
  __last_op_id BIGINT := (SELECT max(l1_op_id) FROM l2_receipts);
  __app        TEXT   := custom_json_id();
  __first      INT    := _block_range.first_block;
  __op_block   INT;
BEGIN
  -- l2.process_block_range prunes the dedup set and the multi-part buffer as of its LAST
  -- block before it applies any op, so one call over a range that crosses an expiration
  -- would forget a digest a duplicate earlier in the range must still collide with. Each
  -- call therefore ends at a block carrying this app's ops: those ops see exactly the
  -- pruning a block-by-block sync gives them, and blocks without ops cost no extra call.
  FOR __op_block IN
    SELECT DISTINCT ov.block_num
    FROM operations_view ov
    WHERE ov.block_num BETWEEN _block_range.first_block AND _block_range.last_block
      AND ov.custom_json_type_id = (SELECT id FROM hafd.custom_json_types WHERE custom_json_id = __app)
    ORDER BY ov.block_num
  LOOP
    PERFORM l2.process_block_range(__app, __first, __op_block, current_schema());
    __first := __op_block + 1;
  END LOOP;
  IF __first <= _block_range.last_block THEN
    PERFORM l2.process_block_range(__app, __first, _block_range.last_block, current_schema());
  END IF;
  -- l2_apply's authorization refusals (see auth_failed_prefix); op ids grow with the
  -- block, so the receipts of this range are those past the previous maximum
  UPDATE l2_receipts SET status = 'auth_failed'
    WHERE l1_op_id > COALESCE(__last_op_id, -1) AND status = 'rejected'
      AND starts_with(error, auth_failed_prefix());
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
