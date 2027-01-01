-- pg_corruption_scope 0.1.0 to 0.2.0: telling index mismatch from page read failure, indexes at
-- risk after a collation version change, and family alerts.
\echo Use "ALTER EXTENSION pg_corruption_scope UPDATE TO '0.2.0'" to load this file. \quit

-- Fix: every XX001 error was reported as "the page failed verification when read", including
-- amcheck's heapallindexed finding that a table row has no matching index entry, where every page read
-- without error. The classifier now takes the check's name. Its signature changes, so it is dropped
-- and created again; it is internal and called only by corruption_scope_check_one().
DROP FUNCTION @extschema@.corruption_scope_classify(text, text);

-- Classify an error raised by a check. Pure: reads no catalog and writes nothing, so the tests can
-- feed it the message forms of every major (the relation path is quoted from PG 18, bare before).
--
-- XX001 (data_corrupted) has two sources. The buffer manager raises it when a page fails
-- verification as it is read ("invalid page in block N of relation ..."). amcheck's B-tree check
-- with heapallindexed raises it too, for a table row that has no matching index entry ("heap tuple
-- (B,O) from table ... lacks matching index tuple within index ..."): the files read without error,
-- but the index does not match its table, as after a collation change or a falsely IMMUTABLE
-- function. The two are told apart without reading the message text, which a server may translate:
-- only the second comes from a B-tree check and carries a tuple address "(block,offset)"; a page
-- read failure names a block and a file path, never a tuple address. Both are damage.
CREATE FUNCTION @extschema@.corruption_scope_classify(p_sqlstate text, p_message text, p_check text DEFAULT NULL)
RETURNS TABLE (state text, blocks bigint[], reason text)
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  WITH k AS (
    SELECT p_sqlstate = 'XX001' AND coalesce(p_check, '') LIKE 'bt\_index%'
           AND coalesce(p_message, '') ~ '\([0-9]+,[0-9]+\)' AS mismatch
  )
  SELECT
    CASE
      WHEN p_sqlstate IN ('XX001', 'XX002') THEN 'damaged'
      WHEN p_sqlstate = '42501' THEN 'not permitted'
      ELSE 'not established'
    END,
    CASE
      WHEN k.mismatch THEN NULL
      WHEN p_sqlstate IN ('XX001', 'XX002') AND p_message ~ 'block [0-9]+'
        THEN ARRAY[substring(p_message FROM 'block ([0-9]+)')::bigint]
    END,
    CASE
      WHEN k.mismatch THEN 'the index does not match its table: a table row has no matching index entry, and the pages read without error: ' || p_message
      WHEN p_sqlstate = 'XX001' THEN 'the page failed verification when read: ' || p_message
      WHEN p_sqlstate = 'XX002' THEN 'amcheck found the index corrupt: ' || p_message
      WHEN p_sqlstate = '42501' THEN 'the caller may not run this check: ' || p_message
      WHEN p_sqlstate = '55P03' THEN 'gave up waiting for a lock (lock_timeout): ' || p_message
      WHEN p_sqlstate = '57014' THEN 'the check was cancelled or timed out: ' || p_message
      WHEN p_sqlstate IN ('42P01', '3F000') THEN 'the relation went away during the check: ' || p_message
      WHEN p_sqlstate = '25006' THEN 'this check cannot run on a standby: ' || p_message
      ELSE 'the check raised SQLSTATE ' || coalesce(p_sqlstate, '?') || ': ' || coalesce(p_message, '')
    END
  FROM k;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_classify(text, text, text) IS
  'Internal: map a check''s SQLSTATE, message and check name to a state, the block if named, and a reason.';

REVOKE ALL ON FUNCTION @extschema@.corruption_scope_classify(text, text, text) FROM PUBLIC;

-- Check one relation with the right amcheck function, record the result (on a primary), return it.
CREATE OR REPLACE FUNCTION @extschema@.corruption_scope_check_one(
  p_relid          oid,
  p_run_id         bigint  DEFAULT NULL,
  p_heapallindexed boolean DEFAULT false,
  p_checkunique    boolean DEFAULT false,
  p_check_toast    boolean DEFAULT false,
  p_parent_check   boolean DEFAULT false,
  p_lock_timeout   text    DEFAULT '1s'
)
RETURNS TABLE (relname text, check_used text, state text, blocks bigint[], detail text, finished_at timestamptz)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  c record;
  v_started timestamptz := clock_timestamp();
  v_sig text;
  v_nsp text;   -- amcheck's schema, quoted; kept apart from the signature, as a schema name may hold a dot
  v_check text;
  v_options text := '';
  v_state text;
  v_blocks bigint[];
  v_detail text;
  v_sqlstate text;
  v_n bigint;
  v_msg text;
  v_old_lock_timeout text := current_setting('lock_timeout');
  v_indisvalid boolean;
  v_indisready boolean;
  v_recovery boolean := pg_is_in_recovery();
  v_err_state text;
  v_err_msg text;
  v_installed boolean := false;
  v_permitted boolean := false;
  v_note text := '';
BEGIN
  SELECT t.* INTO c
    FROM @extschema@.corruption_scope_targets(p_relid::regclass) t
   WHERE t.relid = p_relid;
  IF NOT FOUND THEN
    relname := p_relid::regclass::text;
    check_used := 'none';
    state := 'not established';
    detail := 'the relation has no storage of its own here, or belongs to another session';
    finished_at := clock_timestamp();
    RETURN NEXT;
    RETURN;
  END IF;

  IF c.relkind IN ('r', 'm', 't', 'S') THEN
    v_check := 'verify_heapam';
    v_options := format('check_toast=%s', p_check_toast AND c.relkind <> 't');
  ELSIF c.relkind = 'i' AND c.amname = 'btree' THEN
    IF p_parent_check THEN
      v_check := CASE WHEN p_checkunique THEN 'bt_index_parent_check_unique' ELSE 'bt_index_parent_check' END;
    ELSE
      v_check := CASE WHEN p_checkunique THEN 'bt_index_check_unique' ELSE 'bt_index_check' END;
    END IF;
    v_options := format('heapallindexed=%s', p_heapallindexed);
  ELSIF c.relkind = 'i' AND c.amname = 'gin' THEN
    v_check := 'gin_index_check';
  ELSE
    v_check := NULL;
  END IF;

  IF v_check LIKE '%_unique' AND EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'amcheck') AND NOT EXISTS (
       SELECT 1 FROM @extschema@.corruption_scope_amcheck() a WHERE a.check_name = v_check AND a.installed) THEN
    v_check := replace(v_check, '_unique', '');
    v_note := '; checkunique was not run: it needs PostgreSQL 17 or later';
  END IF;

  IF v_check IS NOT NULL THEN
    SELECT a.signature, a.installed, a.permitted INTO v_sig, v_installed, v_permitted
      FROM @extschema@.corruption_scope_amcheck() a(check_name, signature, installed, permitted, v)
     WHERE a.check_name = v_check;
    SELECT quote_ident(n.nspname) INTO v_nsp
      FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = 'amcheck';
  END IF;

  IF c.relkind = 'i' THEN
    SELECT i.indisvalid, i.indisready INTO v_indisvalid, v_indisready
      FROM pg_index i WHERE i.indexrelid = p_relid;
  END IF;

  IF v_check IS NULL THEN
    v_state := 'not established';
    v_detail := format('amcheck has no check for %s indexes', coalesce(c.amname, c.relkind::text));
    v_check := 'none';
  ELSIF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'amcheck') THEN
    v_state := 'not installed';
    v_detail := 'amcheck is not installed in this database';
  ELSIF v_check = 'gin_index_check' AND NOT v_installed THEN
    v_state := 'not established';
    v_detail := 'amcheck has no GIN check before PostgreSQL 18';
  ELSIF c.relkind = 'S' AND current_setting('server_version_num')::integer < 150000 THEN
    v_state := 'not established';
    v_detail := 'verify_heapam checks sequences only from PostgreSQL 15';
  ELSIF NOT v_permitted THEN
    v_state := 'not permitted';
    v_detail := format('the caller lacks EXECUTE on %s', v_sig);
  ELSIF c.relkind = 'i' AND NOT (v_indisvalid AND v_indisready) THEN
    v_state := 'not established';
    v_detail := 'the index is not valid or not ready (for example a failed CREATE INDEX CONCURRENTLY); amcheck refuses it';
  ELSIF v_recovery AND p_parent_check THEN
    v_state := 'not established';
    v_detail := 'bt_index_parent_check cannot run on a standby';
  ELSIF v_recovery AND (SELECT relpersistence FROM pg_class WHERE oid = p_relid) = 'u' THEN
    v_state := 'not established';
    v_detail := 'an unlogged relation has no data on a standby';
  ELSE
    PERFORM set_config('lock_timeout', p_lock_timeout, true);
    BEGIN
      c.relation_bytes := pg_relation_size(p_relid);
      IF v_check = 'verify_heapam' THEN
        EXECUTE format(
          'SELECT array_agg(DISTINCT blkno ORDER BY blkno), count(*), min(msg) '
          'FROM %s.verify_heapam(relation => $1, on_error_stop => false, check_toast => $2, skip => ''none'')',
          v_nsp)
          INTO v_blocks, v_n, v_msg
          USING p_relid::regclass, (p_check_toast AND c.relkind <> 't');
        IF v_n > 0 THEN
          v_state := 'damaged';
          v_detail := format('verify_heapam reported %s problem(s); first: %s', v_n, v_msg);
        ELSE
          v_state := 'nothing found';
          v_blocks := NULL;
          v_detail := 'verify_heapam read every block and reported nothing';
        END IF;
      ELSIF v_check = 'gin_index_check' THEN
        EXECUTE format('SELECT %s.gin_index_check($1)', v_nsp) USING p_relid::regclass;
        v_state := 'nothing found';
        v_detail := 'gin_index_check raised nothing';
      ELSIF v_check LIKE 'bt_index_parent_check%' THEN
        IF v_check LIKE '%_unique' THEN
          EXECUTE format('SELECT %s.bt_index_parent_check($1, $2, false, true)', v_nsp)
            USING p_relid::regclass, p_heapallindexed;
          v_options := v_options || ',checkunique=true';
        ELSE
          EXECUTE format('SELECT %s.bt_index_parent_check($1, $2, false)', v_nsp)
            USING p_relid::regclass, p_heapallindexed;
        END IF;
        v_state := 'nothing found';
        v_detail := 'bt_index_parent_check raised nothing';
      ELSE
        IF v_check LIKE '%_unique' THEN
          EXECUTE format('SELECT %s.bt_index_check($1, $2, true)', v_nsp)
            USING p_relid::regclass, p_heapallindexed;
          v_options := v_options || ',checkunique=true';
        ELSE
          EXECUTE format('SELECT %s.bt_index_check($1, $2)', v_nsp)
            USING p_relid::regclass, p_heapallindexed;
        END IF;
        v_state := 'nothing found';
        v_detail := 'bt_index_check raised nothing';
      END IF;
    EXCEPTION
      WHEN query_canceled THEN
        GET STACKED DIAGNOSTICS v_err_state = RETURNED_SQLSTATE, v_err_msg = MESSAGE_TEXT;
        SELECT k.state, k.blocks, k.reason INTO v_state, v_blocks, v_detail
          FROM @extschema@.corruption_scope_classify(v_err_state, v_err_msg, v_check) k;
        v_sqlstate := v_err_state;
      WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_err_state = RETURNED_SQLSTATE, v_err_msg = MESSAGE_TEXT;
        SELECT k.state, k.blocks, k.reason INTO v_state, v_blocks, v_detail
          FROM @extschema@.corruption_scope_classify(v_err_state, v_err_msg, v_check) k;
        v_sqlstate := v_err_state;
    END;
    PERFORM set_config('lock_timeout', v_old_lock_timeout, true);
  END IF;

  v_check := replace(v_check, '_unique', '');
  relname := c.relname;
  check_used := v_check;
  state := v_state;
  blocks := v_blocks;
  detail := left(v_detail || v_note, 2000);
  finished_at := clock_timestamp();

  IF NOT v_recovery THEN
    INSERT INTO @extschema@.corruption_scope_history
      (run_id, started_at, finished_at, relid, relname, relkind, amname, table_relid, check_used,
       options, relation_bytes, state, blocks, sqlstate, detail, server_version)
    VALUES
      (p_run_id, v_started, finished_at, p_relid, c.relname, c.relkind, c.amname, c.table_relid, v_check,
       v_options, c.relation_bytes, v_state, v_blocks, v_sqlstate, detail,
       current_setting('server_version_num')::integer);
  ELSE
    detail := detail || ' (standby: not recorded)';
  END IF;
  RETURN NEXT;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_check_one(oid, bigint, boolean, boolean, boolean, boolean, text) IS
  'Internal: check one relation, record the result on a primary, and return it.';

-- The printed next step for one result. Text only: nothing is run.
CREATE OR REPLACE FUNCTION @extschema@.corruption_scope_next_step(
  p_relname text, p_relkind "char", p_table_relid oid, p_state text, p_detail text)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT CASE
    WHEN p_state = 'damaged' AND p_relkind = 'i' AND p_detail LIKE 'the index does not match its table%' THEN
      format('Nothing was changed. The index files read without error, but the index is missing rows of its table. '
             'REINDEX INDEX CONCURRENTLY %s rebuilds it. If the index uses a collation whose version changed '
             '(SELECT * FROM corruption_scope_collation_risk();) or a function marked IMMUTABLE that is not, '
             'a rebuild alone does not cure it: fix the function, or rebuild every index on that collation and '
             'then refresh its version, or the new index drifts again.', p_relname)
    WHEN p_state = 'damaged' AND p_relkind = 'i' THEN
      format('Nothing was changed. Check the table too: SELECT * FROM corruption_scope_check(%L); '
             'REINDEX INDEX CONCURRENTLY %s rebuilds the index file but does not fix a damaged table.',
             p_table_relid::regclass::text, p_relname)
    WHEN p_state = 'damaged' THEN
      'Nothing was changed. Keep the damaged files for diagnosis, compare with a standby or a backup, '
      'and decide between restoring and salvaging rows before any VACUUM FULL, REINDEX or repair tool.'
    WHEN p_state = 'not permitted' THEN
      'A superuser grants the check: GRANT EXECUTE ON FUNCTION <amcheck function> TO <role>; see INSTALL.md.'
    WHEN p_state = 'not installed' THEN
      'CREATE EXTENSION amcheck;'
    WHEN p_state = 'not established' AND p_detail LIKE 'gave up waiting for a lock%' THEN
      'Run the check again when the lock holder has finished, or raise lock_timeout for this call.'
    WHEN p_state = 'not established' THEN
      'No check could establish this; see the detail.'
    ELSE NULL
  END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_next_step(text, "char", oid, text, text) IS
  'Internal: the printed next step for one result. Nothing is run.';

-- Indexes at risk after a collation version change (0.2.0). An operating system or ICU upgrade can
-- change how a collation sorts text. Every index built under the old order then no longer matches its
-- table, silently: lookups miss rows and a unique index can admit duplicates. PostgreSQL records the
-- version a collation had when it was created or last refreshed (pg_collation.collversion, and from
-- PostgreSQL 15 pg_database.datcollversion for the database default) and reports the version the
-- library gives now. Where the two differ, every index whose keys use that collation is at risk.
--
-- The list covers key columns and key expressions (pg_index.indcollation) and collations named in an
-- index expression or predicate (pg_depend). A predicate that compares text under the default
-- collation without naming it is not recorded by the server and is not listed. Nothing is run: the
-- function prints the check, the rebuild and the refresh, in that order.
CREATE FUNCTION @extschema@.corruption_scope_collation_risk()
RETURNS TABLE (
  index_relid      oid,
  index_name       text,
  table_name       text,
  collation_name   text,
  provider         text,
  recorded_version text,
  actual_version   text,
  state            text,
  last_check       text,
  check_command    text,
  rebuild_command  text,
  refresh_command  text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  c record;
  r record;
  v_recorded text;
  v_actual text;
  v_db_recorded text;
  v_db_actual text;
  v_db_provider text := 'libc';
  v_db_known boolean := false;
  v_hist boolean := has_table_privilege('@extschema@.corruption_scope_history', 'SELECT');
BEGIN
  -- The database default collation records a version from PostgreSQL 15 only.
  IF current_setting('server_version_num')::integer >= 150000 THEN
    BEGIN
      EXECUTE 'SELECT d.datcollversion, pg_catalog.pg_database_collation_actual_version(d.oid)
                 FROM pg_catalog.pg_database d WHERE d.datname = pg_catalog.current_database()'
        INTO v_db_recorded, v_db_actual;
      EXECUTE 'SELECT CASE d.datlocprovider WHEN ''i'' THEN ''icu'' WHEN ''b'' THEN ''builtin'' ELSE ''libc'' END
                 FROM pg_catalog.pg_database d WHERE d.datname = pg_catalog.current_database()'
        INTO v_db_provider;
      v_db_known := true;
    EXCEPTION WHEN others THEN
      v_db_known := false;
    END;
  END IF;

  FOR c IN
    WITH used AS (
      SELECT i.indexrelid, i.indrelid, k.coll
        FROM pg_index i
        CROSS JOIN LATERAL unnest(i.indcollation::oid[]) AS k(coll)
       WHERE k.coll <> 0
      UNION
      SELECT i.indexrelid, i.indrelid, d.refobjid
        FROM pg_depend d
        JOIN pg_index i ON i.indexrelid = d.objid
       WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_collation'::regclass
    )
    SELECT DISTINCT u.coll FROM used u
     ORDER BY u.coll
  LOOP
    IF c.coll = 100 THEN
      -- the database default collation
      IF NOT v_db_known THEN
        index_relid := NULL; index_name := NULL; table_name := NULL;
        collation_name := 'default'; provider := v_db_provider;
        recorded_version := NULL; actual_version := NULL;
        state := 'not established';
        last_check := NULL; check_command := NULL; rebuild_command := NULL; refresh_command := NULL;
        RETURN NEXT;
        CONTINUE;
      END IF;
      v_recorded := v_db_recorded;
      v_actual := v_db_actual;
      provider := v_db_provider;
      collation_name := 'default';
      refresh_command := format('ALTER DATABASE %I REFRESH COLLATION VERSION;', current_database());
    ELSE
      SELECT coll.collversion,
             CASE coll.collprovider WHEN 'i' THEN 'icu' WHEN 'b' THEN 'builtin' WHEN 'd' THEN 'default' ELSE 'libc' END,
             coll.oid::regcollation::text
        INTO v_recorded, provider, collation_name
        FROM pg_collation coll WHERE coll.oid = c.coll;
      BEGIN
        v_actual := pg_collation_actual_version(c.coll);
      EXCEPTION WHEN others THEN
        v_actual := NULL;
      END;
      refresh_command := format('ALTER COLLATION %s REFRESH VERSION;', collation_name);
    END IF;

    -- An unversioned collation (C, POSIX) sorts by bytes and cannot drift.
    CONTINUE WHEN v_recorded IS NULL AND v_actual IS NULL;
    -- Versions agree: not at risk, not listed.
    CONTINUE WHEN v_recorded IS NOT DISTINCT FROM v_actual;

    recorded_version := v_recorded;
    actual_version := v_actual;
    IF v_recorded IS NULL OR v_actual IS NULL THEN
      -- One side is unknown: the collation records no version, or the library reports none.
      index_relid := NULL; index_name := NULL; table_name := NULL;
      state := 'not established';
      last_check := NULL; check_command := NULL; rebuild_command := NULL;
      refresh_command := CASE WHEN v_recorded IS NULL THEN refresh_command END;
      RETURN NEXT;
      CONTINUE;
    END IF;

    FOR r IN
      WITH used AS (
        SELECT i.indexrelid, i.indrelid
          FROM pg_index i
         WHERE c.coll = ANY (i.indcollation::oid[])
        UNION
        SELECT i.indexrelid, i.indrelid
          FROM pg_depend d
          JOIN pg_index i ON i.indexrelid = d.objid
         WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_collation'::regclass
           AND d.refobjid = c.coll
      )
      SELECT u.indexrelid,
             format('%I.%I', ni.nspname, ci.relname) AS index_name,
             format('%I.%I', nt.nspname, ct.relname) AS table_name
        FROM used u
        JOIN pg_class ci ON ci.oid = u.indexrelid
        JOIN pg_namespace ni ON ni.oid = ci.relnamespace
        JOIN pg_class ct ON ct.oid = u.indrelid
        JOIN pg_namespace nt ON nt.oid = ct.relnamespace
       WHERE NOT (ci.relpersistence = 't' AND ni.oid <> pg_my_temp_schema())
         AND ci.relkind = 'i'
       ORDER BY 2
    LOOP
      index_relid := r.indexrelid;
      index_name := r.index_name;
      table_name := r.table_name;
      state := 'at risk';
      last_check := NULL;
      IF v_hist THEN
        SELECT format('%s at %s', h.state, h.finished_at) INTO last_check
          FROM @extschema@.corruption_scope_history h
         WHERE h.relid = r.indexrelid
         ORDER BY h.finished_at DESC
         LIMIT 1;
      END IF;
      check_command := format('SELECT * FROM corruption_scope_check(%L, heapallindexed => true);', r.index_name);
      rebuild_command := format('REINDEX INDEX CONCURRENTLY %s;', r.index_name);
      RETURN NEXT;
    END LOOP;
  END LOOP;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_collation_risk() IS
  'Indexes whose collation version has changed since it was recorded, with the check, the rebuild and '
  'the refresh to run after every index on that collation is rebuilt. Nothing is run. Read-only.';

-- The rotation order: damaged relations are re-checked first, then indexes at risk from a collation
-- version change that have not been checked clean in the last 7 days (0.2.0), then never checked,
-- then the oldest check.
CREATE OR REPLACE FUNCTION @extschema@.corruption_scope_queue()
RETURNS TABLE (relid oid, relname text, relkind "char", relation_bytes bigint, last_checked timestamptz, last_state text)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_risk oid[] := '{}';
BEGIN
  -- A role granted the 0.1.0 functions may lack EXECUTE on the 0.2.0 collation reader; the order then
  -- simply leaves the collation step out rather than failing the nightly run.
  IF has_function_privilege('@extschema@.corruption_scope_collation_risk()', 'EXECUTE') THEN
    SELECT coalesce(array_agg(DISTINCT k.index_relid), '{}') INTO v_risk
      FROM @extschema@.corruption_scope_collation_risk() k
     WHERE k.state = 'at risk';
  END IF;
  RETURN QUERY
  WITH rels AS (
    SELECT c.oid, format('%I.%I', n.nspname, c.relname) AS relname, c.relkind,
           greatest(c.relpages, 0)::bigint * current_setting('block_size')::bigint AS bytes
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'm', 't', 'S', 'i')
       AND c.relpersistence <> 't'
  ),
  last AS (
    SELECT DISTINCT ON (h.relid) h.relid, h.finished_at, h.state
      FROM @extschema@.corruption_scope_history h
     ORDER BY h.relid, h.finished_at DESC
  )
  SELECT r.oid, r.relname, r.relkind, r.bytes, l.finished_at, l.state
    FROM rels r
    LEFT JOIN last l ON l.relid = r.oid
   ORDER BY (l.state = 'damaged') DESC NULLS LAST,
            (r.oid = ANY (v_risk)
             AND NOT (l.state IS NOT DISTINCT FROM 'nothing found'
                      AND l.finished_at >= now() - interval '7 days')) DESC,
            l.finished_at NULLS FIRST,
            r.oid;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_queue() IS
  'The order the nightly run checks relations in: damaged first, then indexes at risk from a collation version change, then never checked, then oldest. Read-only.';

-- The cheap summary the daily check reads. Runs no amcheck.
CREATE OR REPLACE FUNCTION @extschema@.corruption_scope(window_days integer DEFAULT 7)
RETURNS TABLE (item text, state text, evidence text, next_step text)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  r record;
  v_checksums text := current_setting('data_checksums');
  v_ignore text := current_setting('ignore_checksum_failure');
  v_zero text := current_setting('zero_damaged_pages');
  v_amcheck boolean := EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'amcheck');
  v_hist boolean := has_table_privilege('@extschema@.corruption_scope_history', 'SELECT');
  v_recent boolean := false;
  v_denied text;
  v_total bigint;
  v_covered bigint;
  v_nocheck integer;
  v_last timestamptz;
  v_schema text;
  v_proc regprocedure;
  v_risk bigint;
  v_risk_colls bigint;
  v_risk_unknown bigint;
BEGIN
  -- 1. Checksum counters, every database plus shared objects.
  FOR r IN
    SELECT coalesce(d.datname, '(shared objects)') AS datname, d.checksum_failures AS n,
           d.checksum_last_failure AS last, d.stats_reset
      FROM pg_stat_database d
     ORDER BY d.datname NULLS FIRST
  LOOP
    item := format('checksum failures: %s', r.datname);
    SELECT k.state, k.evidence, k.next_step INTO state, evidence, next_step
      FROM @extschema@.corruption_scope_checksum_state(v_checksums, r.n, r.last, r.stats_reset) k;
    RETURN NEXT;
  END LOOP;

  -- 2. Settings that hide failures: read directly, so this does not depend on a sibling.
  IF v_ignore = 'on' OR v_zero = 'on' THEN
    item := 'settings that hide damage';
    state := 'not established';
    evidence := format('ignore_checksum_failure = %s, zero_damaged_pages = %s: damaged pages can be read past or zeroed',
                       v_ignore, v_zero);
    next_step := 'Turn both off unless you are recovering data on purpose; pg_config_risk prints the commands.';
    RETURN NEXT;
  END IF;

  -- 3. amcheck: installed and callable by this role?
  item := 'amcheck';
  IF NOT v_amcheck THEN
    state := 'not installed';
    evidence := 'amcheck is not installed in this database; no relation can be checked';
    next_step := 'CREATE EXTENSION amcheck;';
    RETURN NEXT;
  ELSE
    SELECT string_agg(a.check_name, ', ' ORDER BY a.check_name) INTO v_denied
      FROM @extschema@.corruption_scope_amcheck() a
     WHERE a.installed AND NOT a.permitted
       AND a.check_name IN ('verify_heapam', 'bt_index_check');
    -- A read-only role that never checks is normal when another role runs the checks, so this row
    -- appears only when nothing has been recorded in the window either.
    IF v_hist THEN
      v_recent := EXISTS (
        SELECT 1 FROM @extschema@.corruption_scope_history h
         WHERE h.state IN ('nothing found', 'damaged')
           AND h.finished_at >= now() - make_interval(days => window_days));
    END IF;
    IF v_denied IS NOT NULL AND NOT v_recent THEN
      state := 'not permitted';
      evidence := format('this role lacks EXECUTE on: %s, and no completed check was recorded in the last %s days',
                         v_denied, window_days);
      next_step := 'See INSTALL.md for the grants the checking role needs.';
      RETURN NEXT;
    END IF;
  END IF;

  -- 4 and 5 read the history. Without SELECT on it, say so and keep the rest of the summary.
  IF NOT v_hist THEN
    item := 'history';
    state := 'not permitted';
    evidence := 'this role cannot read corruption_scope_history, so recorded damage and verification coverage are not shown';
    next_step := 'GRANT SELECT ON corruption_scope_history to this role (INSTALL.md, the reading role).';
    RETURN NEXT;
  ELSE
  -- 4. Relations whose latest check found damage.
  FOR r IN
    SELECT DISTINCT ON (h.relid) h.relid, h.relname, h.relkind, h.table_relid, h.check_used,
           h.finished_at, h.blocks, h.detail, h.state
      FROM @extschema@.corruption_scope_history h
     ORDER BY h.relid, h.finished_at DESC
  LOOP
    CONTINUE WHEN r.state <> 'damaged';
    item := format('damaged: %s', r.relname);
    state := 'damaged';
    evidence := format('%s at %s%s: %s', r.check_used, r.finished_at,
                       CASE WHEN r.blocks IS NOT NULL THEN ', blocks ' || r.blocks::text ELSE '' END,
                       r.detail);
    next_step := @extschema@.corruption_scope_next_step(r.relname, r.relkind, r.table_relid, 'damaged', r.detail);
    RETURN NEXT;
  END LOOP;

  -- 5. Coverage: evidence, never a verdict.
  SELECT sum(q.relation_bytes),
         sum(q.relation_bytes) FILTER (WHERE q.last_state = 'nothing found'
                                         AND q.last_checked >= now() - make_interval(days => window_days)),
         max(q.last_checked)
    INTO v_total, v_covered, v_last
    FROM @extschema@.corruption_scope_queue() q;
  SELECT count(*) INTO v_nocheck
    FROM pg_class c JOIN pg_am am ON am.oid = c.relam
   WHERE c.relkind = 'i' AND c.relpersistence <> 't'
     AND (am.amname NOT IN ('btree', 'gin')
          OR (am.amname = 'gin' AND current_setting('server_version_num')::integer < 180000));
  item := 'verification coverage';
  IF v_last IS NULL THEN
    state := 'not established';
    evidence := 'no relation in this database has been checked yet';
    next_step := 'CALL corruption_scope_run(); from cron at a quiet hour, as a role with the amcheck grants.';
  ELSE
    state := 'info';
    evidence := format('%s of %s checked with nothing found in the last %s days; last check %s; %s index(es) have no amcheck check on this major',
                       pg_size_pretty(coalesce(v_covered, 0)), pg_size_pretty(coalesce(v_total, 0)),
                       window_days, v_last, v_nocheck);
    next_step := NULL;
  END IF;
  RETURN NEXT;

  END IF;

  -- 5b. Collation versions (0.2.0): indexes built under a collation order that has since changed.
  item := 'collation versions';
  IF NOT has_function_privilege('@extschema@.corruption_scope_collation_risk()', 'EXECUTE') THEN
    v_risk := NULL;
  ELSE
    SELECT count(*) FILTER (WHERE k.state = 'at risk'),
           count(DISTINCT k.collation_name) FILTER (WHERE k.state = 'at risk'),
           count(*) FILTER (WHERE k.state = 'not established')
      INTO v_risk, v_risk_colls, v_risk_unknown
      FROM @extschema@.corruption_scope_collation_risk() k;
  END IF;
  IF v_risk IS NULL THEN
    state := 'not permitted';
    evidence := 'this role may not call corruption_scope_collation_risk(), so indexes at risk from a collation version change are not shown';
    next_step := 'GRANT EXECUTE ON FUNCTION corruption_scope_collation_risk() to this role (INSTALL.md).';
  ELSIF v_risk > 0 THEN
    state := 'at risk';
    evidence := format('%s index(es) use %s collation(s) whose version changed since it was recorded; they may no longer match their tables',
                       v_risk, v_risk_colls);
    next_step := 'SELECT * FROM corruption_scope_collation_risk(); prints the check, the rebuild and the refresh for each.';
  ELSIF v_risk_unknown > 0 THEN
    state := 'not established';
    evidence := format('%s collation(s) in use record no version or report none, so a change cannot be detected by version', v_risk_unknown);
    next_step := 'SELECT * FROM corruption_scope_collation_risk();';
  ELSE
    state := 'nothing found';
    evidence := 'every versioned collation used by an index reports the version it recorded';
    next_step := NULL;
  END IF;
  RETURN NEXT;

  -- 6. pg_config_risk, when installed: its corruption-level rows, through its documented read function.
  SELECT n.nspname INTO v_schema
    FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pg_config_risk';
  IF v_schema IS NULL THEN
    item := 'pg_config_risk';
    state := 'not installed';
    evidence := 'settings that cause damage (fsync, full_page_writes) are not reviewed here';
    next_step := NULL;
    RETURN NEXT;
  ELSE
    v_proc := to_regprocedure(quote_ident(v_schema) || '.config_risk()');
    IF v_proc IS NULL THEN
      item := 'pg_config_risk';
      state := 'not established';
      evidence := 'this pg_config_risk version has no config_risk() function';
      next_step := NULL;
      RETURN NEXT;
    ELSE
      BEGIN
        FOR r IN EXECUTE format(
          'SELECT setting, value, risk, fix FROM %I.config_risk() WHERE level = %L ORDER BY setting',
          v_schema, 'corruption')
        LOOP
          item := format('pg_config_risk: %s = %s', r.setting, r.value);
          state := 'info';
          evidence := r.risk;
          next_step := r.fix;
          RETURN NEXT;
        END LOOP;
      EXCEPTION WHEN insufficient_privilege THEN
        item := 'pg_config_risk';
        state := 'not permitted';
        evidence := 'this role may not call config_risk()';
        next_step := NULL;
        RETURN NEXT;
      END;
    END IF;
  END IF;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope(integer) IS
  'What is damaged, and how far does it go? Checksum counters, recorded damage and verification coverage, without running a check. Read-only.';

-- Detect (0.2.0): family alerts on the corruption_scope channel.
--
-- Two alerts, one standing alert per (alert, object):
--   checksum failures  a database (or the shared objects) has a failed page read within the window
--                      (7 days by default). It escalates each time the database's failure counter is
--                      at least double the count at the last notification: 1, 2, 4, 8 ... It clears
--                      when no failed read has happened for the window, or the counter is reset.
--   relation damaged   the latest recorded check of a relation found damage. Binary. It clears when
--                      a later recorded check finds nothing, or the relation is gone.
-- Both read pg_stat_database and the recorded history; they run no check. A failed page read names no
-- relation, so the checksum alert is per database; the next step is corruption_scope_locate() with the
-- numbers from the server log, then corruption_scope_check(). As the design note decided, a payload
-- names a damaged relation by its OID only, never by name, because any role that can connect can
-- listen; a reader resolves it with relid::regclass and its own privileges. No row data, query text,
-- file path or amcheck message is sent.
CREATE TABLE @extschema@.corruption_scope_alert (
  alert          text NOT NULL CHECK (alert IN ('checksum failures', 'relation damaged')),
  object         text NOT NULL,
  subject        text NOT NULL,
  relid          oid,
  level          integer NOT NULL,
  notified_value bigint,
  peak_value     bigint,
  first_seen     timestamptz NOT NULL,
  last_notified  timestamptz NOT NULL,
  PRIMARY KEY (alert, object)
);

COMMENT ON TABLE @extschema@.corruption_scope_alert IS
  'Corruption alerts currently standing: the incident state, not a history. notified_value is the '
  'failure counter at the last notification for a checksum alert, against which the next rung is '
  'doubled; it is NULL for a damaged relation.';

REVOKE ALL ON TABLE @extschema@.corruption_scope_alert FROM PUBLIC;

-- What kind of finding a recorded damaged row is, from this extension's own reason prefixes.
CREATE FUNCTION @extschema@.corruption_scope_finding(p_check text, p_detail text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT CASE
           WHEN p_detail LIKE 'the index does not match its table%' THEN 'index does not match its table'
           WHEN p_detail LIKE 'the page failed verification when read%' THEN 'page failed verification when read'
           WHEN p_detail LIKE 'amcheck found the index corrupt%' THEN 'index corrupt'
           WHEN p_check = 'verify_heapam' THEN 'table check reported problems'
           ELSE 'damage recorded'
         END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_finding(text, text) IS
  'Internal: the kind of a recorded damage finding, for the alert payload. Pure.';

CREATE FUNCTION @extschema@.corruption_scope_notify(p_window interval DEFAULT '7 days')
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  c         record;
  a         record;
  v_level   integer;
  v_prev    integer;
  v_subject text;
  v_count   bigint := 0;
BEGIN
  IF pg_is_in_recovery() THEN
    RAISE EXCEPTION 'corruption_scope_notify: this server is a standby'
      USING ERRCODE = 'read_only_sql_transaction', HINT = 'Run the alerts on the primary.';
  END IF;
  IF p_window IS NULL OR p_window <= interval '0' THEN
    RAISE EXCEPTION 'corruption_scope_notify: the window must be positive'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- Checksum failures, per database and for the shared objects. With checksums off the counter is
  -- NULL or zero and nothing is sent: corruption_scope() says checksums are off.
  FOR c IN
    SELECT coalesce(d.datname, '(shared objects)')::text AS object, d.checksum_failures AS n,
           d.checksum_last_failure AS last
      FROM pg_stat_database d
     WHERE coalesce(d.checksum_failures, 0) > 0
       AND d.checksum_last_failure >= now() - p_window
     ORDER BY 1
  LOOP
    v_subject := format('checksum failures in %s', CASE WHEN c.object = '(shared objects)'
                                                       THEN 'the shared objects'
                                                       ELSE 'database ' || c.object END);
    SELECT * INTO a FROM @extschema@.corruption_scope_alert x
     WHERE x.alert = 'checksum failures' AND x.object = c.object;
    IF NOT FOUND THEN
      v_level := 1;
      v_prev := NULL;
      INSERT INTO @extschema@.corruption_scope_alert
        (alert, object, subject, level, notified_value, peak_value, first_seen, last_notified)
      VALUES ('checksum failures', c.object, v_subject, 1, c.n, c.n, now(), now());
    ELSIF c.n >= 2 * a.notified_value THEN
      v_level := a.level + 1;
      v_prev := a.level;
      v_subject := a.subject;
      UPDATE @extschema@.corruption_scope_alert x
         SET level = v_level, notified_value = c.n, peak_value = greatest(x.peak_value, c.n),
             last_notified = now()
       WHERE x.alert = a.alert AND x.object = a.object;
    ELSE
      UPDATE @extschema@.corruption_scope_alert x
         SET peak_value = greatest(x.peak_value, c.n)
       WHERE x.alert = a.alert AND x.object = a.object;
      CONTINUE;
    END IF;

    PERFORM pg_notify('corruption_scope', json_build_object(
      'tool',              'pg_corruption_scope',
      'channel',           'corruption_scope',
      'event',             'alerting',
      'subject',           v_subject,
      'sampled_at',        now(),
      'level',             v_level,
      'previous_level',    v_prev,
      'alert',             'checksum failures',
      'object',            c.object,
      'checksum_failures', c.n,
      'last_failure',      c.last,
      'relid',             NULL,
      'relkind',           NULL,
      'finding',           NULL,
      'check_used',        NULL,
      'blocks_count',      NULL,
      'first_block',       NULL,
      'checked_at',        NULL
    )::text);
    v_count := v_count + 1;
  END LOOP;

  -- Relations whose latest recorded check found damage.
  FOR c IN
    WITH latest AS (
      SELECT DISTINCT ON (h.relid) h.relid, h.relname, h.relkind, h.check_used, h.state, h.blocks,
             h.detail, h.finished_at
        FROM @extschema@.corruption_scope_history h
       ORDER BY h.relid, h.finished_at DESC, h.id DESC
    )
    SELECT l.* FROM latest l
     WHERE l.state = 'damaged'
       AND EXISTS (SELECT 1 FROM pg_class k WHERE k.oid = l.relid)
     ORDER BY l.relname
  LOOP
    CONTINUE WHEN EXISTS (SELECT 1 FROM @extschema@.corruption_scope_alert x
                           WHERE x.alert = 'relation damaged' AND x.object = c.relid::text);
    v_subject := format('damage in relation %s', c.relid);
    INSERT INTO @extschema@.corruption_scope_alert
      (alert, object, subject, relid, level, first_seen, last_notified)
    VALUES ('relation damaged', c.relid::text, v_subject, c.relid, 1, now(), now());

    PERFORM pg_notify('corruption_scope', json_build_object(
      'tool',              'pg_corruption_scope',
      'channel',           'corruption_scope',
      'event',             'alerting',
      'subject',           v_subject,
      'sampled_at',        now(),
      'level',             1,
      'previous_level',    NULL,
      'alert',             'relation damaged',
      'object',            c.relid::text,
      'checksum_failures', NULL,
      'last_failure',      NULL,
      'relid',             c.relid,
      'relkind',           c.relkind,
      'finding',           @extschema@.corruption_scope_finding(c.check_used, c.detail),
      'check_used',        c.check_used,
      'blocks_count',      coalesce(cardinality(c.blocks), 0),
      'first_block',       c.blocks[1],
      'checked_at',        c.finished_at
    )::text);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_notify(interval) IS
  'Send alerting on the corruption_scope channel for a database with a failed page read within the '
  'window (again each time its counter doubles), and once for each relation whose latest recorded '
  'check found damage. Runs no check; sends no row data, path or amcheck message.';

CREATE FUNCTION @extschema@.corruption_scope_notify_resolved(p_window interval DEFAULT '7 days')
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  a        record;
  v_n      bigint;
  v_last   timestamptz;
  v_found  boolean;
  v_state  text;
  v_reason text;
  v_count  bigint := 0;
BEGIN
  IF pg_is_in_recovery() THEN
    RAISE EXCEPTION 'corruption_scope_notify_resolved: this server is a standby'
      USING ERRCODE = 'read_only_sql_transaction', HINT = 'Run the alerts on the primary.';
  END IF;
  IF p_window IS NULL OR p_window <= interval '0' THEN
    RAISE EXCEPTION 'corruption_scope_notify_resolved: the window must be positive'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  FOR a IN SELECT * FROM @extschema@.corruption_scope_alert ORDER BY alert, object LOOP
    v_reason := NULL;
    IF a.alert = 'checksum failures' THEN
      SELECT true, d.checksum_failures, d.checksum_last_failure INTO v_found, v_n, v_last
        FROM pg_stat_database d
       WHERE coalesce(d.datname, '(shared objects)') = a.object;
      IF NOT coalesce(v_found, false) THEN
        v_reason := 'the database is gone';
      ELSIF coalesce(v_n, 0) < coalesce(a.notified_value, 0) THEN
        v_reason := 'the failure counter went back: the statistics were reset';
      ELSIF v_last IS NULL OR v_last < now() - p_window THEN
        v_reason := format('no failed page read for %s', p_window);
      END IF;
      v_found := NULL;
    ELSE
      IF NOT EXISTS (SELECT 1 FROM pg_class k WHERE k.oid = a.relid) THEN
        v_reason := 'the relation is gone';
      ELSE
        SELECT h.state INTO v_state
          FROM @extschema@.corruption_scope_history h
         WHERE h.relid = a.relid
         ORDER BY h.finished_at DESC, h.id DESC
         LIMIT 1;
        IF v_state = 'nothing found' THEN
          v_reason := 'a later check found nothing';
        END IF;
      END IF;
    END IF;

    CONTINUE WHEN v_reason IS NULL;

    DELETE FROM @extschema@.corruption_scope_alert x WHERE x.alert = a.alert AND x.object = a.object;
    PERFORM pg_notify('corruption_scope', json_build_object(
      'tool',       'pg_corruption_scope',
      'channel',    'corruption_scope',
      'event',      'cleared',
      'subject',    a.subject,
      'sampled_at', now(),
      'level',      a.level,
      'alert',      a.alert,
      'object',     a.object,
      'peak_value', a.peak_value,
      'first_seen', a.first_seen,
      'reason',     v_reason
    )::text);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_notify_resolved(interval) IS
  'Send cleared once for each standing alert that is over: no failed page read for the window or the '
  'counter was reset; a later recorded check found nothing, or the relation is gone. A check that '
  'could not run does not clear.';

REVOKE ALL ON FUNCTION @extschema@.corruption_scope_collation_risk() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_finding(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_notify(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_notify_resolved(interval) FROM PUBLIC;
