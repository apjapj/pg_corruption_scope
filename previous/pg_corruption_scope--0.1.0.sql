-- pg_corruption_scope 0.1.0: what is damaged, and how far does it go?
--
-- Reads checksum counters, runs amcheck with the caller's rights on the relations it is asked to
-- check (or on a nightly budget), and records what each check found. It never repairs anything, and
-- no result ever says a relation is healthy: amcheck can show damage but cannot prove its absence.
--
-- States, used in every result:
--   damaged          a check or a checksum failure points at this object
--   nothing found    a named check ran to the end and raised nothing
--   not established  not checked, no check exists, or the check could not run; always with a reason
--   not permitted    the caller lacks EXECUTE on the amcheck function the check needs
--   not installed    amcheck (or a sibling) is not installed in this database

\echo Use "CREATE EXTENSION pg_corruption_scope" to load this file. \quit

-- One row per relation check. Relation names and amcheck's own messages only: no row data.
CREATE TABLE @extschema@.corruption_scope_history (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id          bigint,
  started_at      timestamptz NOT NULL,
  finished_at     timestamptz NOT NULL,
  relid           oid NOT NULL,
  relname         text NOT NULL,
  relkind         "char" NOT NULL,
  amname          text,
  table_relid     oid,
  check_used      text NOT NULL,
  options         text NOT NULL DEFAULT '',
  relation_bytes  bigint,
  state           text NOT NULL
                  CHECK (state IN ('damaged', 'nothing found', 'not established', 'not permitted', 'not installed')),
  blocks          bigint[],
  sqlstate        text,
  detail          text,
  server_version  integer NOT NULL
);

CREATE INDEX corruption_scope_history_relid ON @extschema@.corruption_scope_history (relid, finished_at DESC);
CREATE INDEX corruption_scope_history_finished ON @extschema@.corruption_scope_history (finished_at);

COMMENT ON TABLE @extschema@.corruption_scope_history IS
  'One row per relation checked by corruption_scope_check() or corruption_scope_run(). Read it through corruption_scope().';

CREATE SEQUENCE @extschema@.corruption_scope_run_seq;

REVOKE ALL ON TABLE @extschema@.corruption_scope_history FROM PUBLIC;
REVOKE ALL ON SEQUENCE @extschema@.corruption_scope_run_seq FROM PUBLIC;

SELECT pg_catalog.pg_extension_config_dump('@extschema@.corruption_scope_history', '');

-- Classify an error raised by a check. Pure: reads no catalog and writes nothing, so the tests can
-- feed it the message forms of every major (the relation path is quoted from PG 18, bare before).
CREATE FUNCTION @extschema@.corruption_scope_classify(p_sqlstate text, p_message text)
RETURNS TABLE (state text, blocks bigint[], reason text)
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT
    CASE
      WHEN p_sqlstate IN ('XX001', 'XX002') THEN 'damaged'
      WHEN p_sqlstate = '42501' THEN 'not permitted'
      ELSE 'not established'
    END,
    CASE
      WHEN p_sqlstate IN ('XX001', 'XX002') AND p_message ~ 'block [0-9]+'
        THEN ARRAY[substring(p_message FROM 'block ([0-9]+)')::bigint]
    END,
    CASE
      WHEN p_sqlstate = 'XX001' THEN 'the page failed verification when read: ' || p_message
      WHEN p_sqlstate = 'XX002' THEN 'amcheck found the index corrupt: ' || p_message
      WHEN p_sqlstate = '42501' THEN 'the caller may not run this check: ' || p_message
      WHEN p_sqlstate = '55P03' THEN 'gave up waiting for a lock (lock_timeout): ' || p_message
      WHEN p_sqlstate = '57014' THEN 'the check was cancelled or timed out: ' || p_message
      WHEN p_sqlstate IN ('42P01', '3F000') THEN 'the relation went away during the check: ' || p_message
      WHEN p_sqlstate = '25006' THEN 'this check cannot run on a standby: ' || p_message
      ELSE 'the check raised SQLSTATE ' || coalesce(p_sqlstate, '?') || ': ' || coalesce(p_message, '')
    END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_classify(text, text) IS
  'Internal: map a check''s SQLSTATE and message to a state, the block if named, and a reason.';

-- Where amcheck is, which of its functions exist on this major, and whether the caller may run them.
CREATE FUNCTION @extschema@.corruption_scope_amcheck()
RETURNS TABLE (check_name text, signature text, installed boolean, permitted boolean, amcheck_version text)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_schema text;
  v_version text;
  r record;
  v_proc regprocedure;
BEGIN
  SELECT n.nspname, e.extversion INTO v_schema, v_version
    FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'amcheck';
  FOR r IN
    SELECT * FROM (VALUES
      ('verify_heapam',          'verify_heapam(regclass,boolean,boolean,text,bigint,bigint)'),
      ('bt_index_check',         'bt_index_check(regclass,boolean)'),
      ('bt_index_check_unique',  'bt_index_check(regclass,boolean,boolean)'),
      ('bt_index_parent_check',  'bt_index_parent_check(regclass,boolean,boolean)'),
      ('bt_index_parent_check_unique', 'bt_index_parent_check(regclass,boolean,boolean,boolean)'),
      ('gin_index_check',        'gin_index_check(regclass)')
    ) AS t(name, sig)
  LOOP
    check_name := r.name;
    signature := r.sig;
    amcheck_version := v_version;
    IF v_schema IS NULL THEN
      installed := false; permitted := false;
    ELSE
      v_proc := to_regprocedure(quote_ident(v_schema) || '.' || r.sig);
      installed := v_proc IS NOT NULL;
      permitted := installed AND has_function_privilege(v_proc, 'EXECUTE');
      IF installed THEN
        signature := quote_ident(v_schema) || '.' || r.sig;
      END IF;
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_amcheck() IS
  'Which amcheck checks exist on this major and whether the caller may run them. Read-only.';

-- The relations a check of p_target covers: a table with its TOAST table and every index of both,
-- an index with its table, a partitioned table or index through its leaf partitions.
CREATE FUNCTION @extschema@.corruption_scope_targets(p_target regclass)
RETURNS TABLE (relid oid, relname text, relkind "char", amname text, table_relid oid, relation_bytes bigint)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  WITH RECURSIVE tree AS (
    -- a partitioned table or index stands for its leaf partitions; pg_inherits is read directly
    -- because pg_partition_tree() locks every partition, and a check must not queue before its
    -- lock_timeout is set
    SELECT p_target::oid AS oid
    UNION
    SELECT i.inhrelid FROM tree t JOIN pg_inherits i ON i.inhparent = t.oid
  ),
  base AS (
    SELECT c.oid FROM tree t JOIN pg_class c ON c.oid = t.oid WHERE c.relkind NOT IN ('p', 'I')
  ),
  tables AS (
    -- an index brings its table; a table brings itself and its TOAST table
    SELECT CASE WHEN c.relkind = 'i' THEN i.indrelid ELSE c.oid END AS oid
      FROM base b JOIN pg_class c ON c.oid = b.oid
      LEFT JOIN pg_index i ON i.indexrelid = c.oid
  ),
  heaps AS (
    SELECT c.oid FROM tables t JOIN pg_class c ON c.oid = t.oid WHERE c.relkind IN ('r', 'm', 't', 'S')
    UNION
    SELECT c.reltoastrelid FROM tables t JOIN pg_class c ON c.oid = t.oid WHERE c.reltoastrelid <> 0
  ),
  members AS (
    SELECT h.oid, NULL::oid AS table_relid FROM heaps h
    UNION
    SELECT i.indexrelid, i.indrelid FROM heaps h JOIN pg_index i ON i.indrelid = h.oid
  )
  SELECT c.oid,
         format('%I.%I', n.nspname, c.relname),
         c.relkind,
         am.amname::text,
         m.table_relid,
         -- the size from the last VACUUM or ANALYZE: pg_relation_size() would take a lock
         greatest(c.relpages, 0)::bigint * current_setting('block_size')::bigint
    FROM members m
    JOIN pg_class c ON c.oid = m.oid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_am am ON am.oid = c.relam AND c.relkind = 'i'
   -- other sessions' temporary relations cannot be read from here
   WHERE NOT (c.relpersistence = 't' AND n.oid <> pg_my_temp_schema())
   ORDER BY m.table_relid NULLS FIRST, c.oid;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_targets(regclass) IS
  'The relations a check of the target covers: table, TOAST, indexes, or the leaf partitions. Read-only.';

-- Check one relation with the right amcheck function, record the result (on a primary), return it.
CREATE FUNCTION @extschema@.corruption_scope_check_one(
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
          FROM @extschema@.corruption_scope_classify(v_err_state, v_err_msg) k;
        v_sqlstate := v_err_state;
      WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_err_state = RETURNED_SQLSTATE, v_err_msg = MESSAGE_TEXT;
        SELECT k.state, k.blocks, k.reason INTO v_state, v_blocks, v_detail
          FROM @extschema@.corruption_scope_classify(v_err_state, v_err_msg) k;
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

-- What a person calls: check a relation and everything in its scope.
CREATE FUNCTION @extschema@.corruption_scope_check(
  target         regclass,
  heapallindexed boolean DEFAULT false,
  checkunique    boolean DEFAULT false,
  check_toast    boolean DEFAULT false,
  parent_check   boolean DEFAULT false,
  lock_timeout   text    DEFAULT '1s'
)
RETURNS TABLE (object text, check_used text, state text, blocks bigint[], detail text, next_step text)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  t record;
  r record;
  v_run bigint;
BEGIN
  IF NOT pg_is_in_recovery() THEN
    v_run := nextval('@extschema@.corruption_scope_run_seq');
  END IF;
  FOR t IN SELECT * FROM @extschema@.corruption_scope_targets(target) LOOP
    SELECT * INTO r FROM @extschema@.corruption_scope_check_one(
      t.relid, v_run, heapallindexed, checkunique, check_toast, parent_check, lock_timeout);
    object := r.relname;
    check_used := r.check_used;
    state := r.state;
    blocks := r.blocks;
    detail := r.detail;
    next_step := @extschema@.corruption_scope_next_step(r.relname, t.relkind, t.table_relid, r.state, r.detail);
    RETURN NEXT;
  END LOOP;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_check(regclass, boolean, boolean, boolean, boolean, text) IS
  'Check a relation and its scope (table, TOAST, indexes, leaf partitions) with amcheck, with the caller''s rights. Records each result; repairs nothing.';

-- The printed next step for one result. Text only: nothing is run.
CREATE FUNCTION @extschema@.corruption_scope_next_step(
  p_relname text, p_relkind "char", p_table_relid oid, p_state text, p_detail text)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT CASE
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

-- Remove history older than the retention.
CREATE FUNCTION @extschema@.corruption_scope_prune(older_than interval DEFAULT interval '90 days')
RETURNS bigint
LANGUAGE sql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
  WITH d AS (
    DELETE FROM @extschema@.corruption_scope_history
     WHERE finished_at < now() - older_than
    RETURNING 1
  )
  SELECT count(*) FROM d;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_prune(interval) IS
  'Delete history rows older than the given age (90 days by default). Returns the number removed.';

-- The rotation order: never checked first, then the oldest check; damaged relations are re-checked first.
CREATE FUNCTION @extschema@.corruption_scope_queue()
RETURNS TABLE (relid oid, relname text, relkind "char", relation_bytes bigint, last_checked timestamptz, last_state text)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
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
            l.finished_at NULLS FIRST,
            r.oid;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_queue() IS
  'The order the nightly run checks relations in: damaged first, then never checked, then oldest. Read-only.';

-- The nightly rotation. A procedure so it can commit after each relation: no lock or snapshot is held
-- across the run. Call it at top level (CALL ..., not inside BEGIN).
CREATE PROCEDURE @extschema@.corruption_scope_run(
  budget_bytes   bigint   DEFAULT 1073741824,
  budget_seconds integer  DEFAULT 600,
  heapallindexed boolean  DEFAULT false,
  lock_timeout   text     DEFAULT '1s',
  retention      interval DEFAULT interval '90 days'
)
LANGUAGE plpgsql
AS $fn$
-- search_path: pinned in the body below, because a procedure that ends transactions cannot have SET
-- A procedure that commits cannot carry a SET clause. It pins search_path itself instead: first
-- thing, and again each time a transaction ends inside it (a local setting ends with it), then puts the
-- caller's path back. Every name is schema-qualified as well, so nothing in DECLARE, the defaults
-- or the gap before the pin is looked up in the caller's path; the operators all run after the pin (test/02_lookalike.sql).
DECLARE
  v_caller_path pg_catalog.text := pg_catalog.current_setting('search_path');
  q pg_catalog.record;
  v_run pg_catalog.int8;
  v_start pg_catalog.timestamptz := pg_catalog.clock_timestamp();
  v_bytes pg_catalog.int8 := 0;
  v_done pg_catalog.int4 := 0;
BEGIN
  PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
  IF pg_catalog.pg_is_in_recovery() THEN
    RAISE EXCEPTION 'corruption_scope_run records results and cannot run on a standby'
      USING HINT = 'Run corruption_scope_check() on a standby; it returns rows without recording them.';
  END IF;
  v_run := pg_catalog.nextval('@extschema@.corruption_scope_run_seq'::pg_catalog.regclass);
  FOR q IN SELECT * FROM @extschema@.corruption_scope_queue() LOOP
    EXIT WHEN pg_catalog.clock_timestamp() - v_start >= pg_catalog.make_interval(secs => budget_seconds);
    CONTINUE WHEN v_bytes + q.relation_bytes > budget_bytes;
    PERFORM @extschema@.corruption_scope_check_one(q.relid, v_run, heapallindexed, false, false, false, lock_timeout);
    v_bytes := v_bytes + q.relation_bytes;
    v_done := v_done + 1;
    COMMIT;
    PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
  END LOOP;
  PERFORM @extschema@.corruption_scope_prune(retention);
  RAISE NOTICE 'corruption_scope_run %: % relation(s), % checked in %', v_run, v_done,
    pg_catalog.pg_size_pretty(v_bytes),
    pg_catalog.date_trunc('second', pg_catalog.clock_timestamp() - v_start);
  PERFORM pg_catalog.set_config('search_path', v_caller_path, true);
END;
$fn$;

COMMENT ON PROCEDURE @extschema@.corruption_scope_run(bigint, integer, boolean, text, interval) IS
  'The nightly rotation: checks relations in corruption_scope_queue() order until either budget is spent, committing after each one.';

-- Name the relation behind a file and block from a server log line, by typed numbers only. Takes no
-- free text, stores nothing and never records damage: only a real check does that. A log line such as
--   invalid page in block 5 of relation base/16384/16413
-- gives database 16384, tablespace 0 (the database default), file number 16413, fork main, block 5.
-- pg_tblspc/<tablespace>/<version dir>/<database>/<file> gives the tablespace; global/<file> means
-- database 0 and tablespace 1664. A suffix _fsm, _vm or _init names the fork.
CREATE FUNCTION @extschema@.corruption_scope_locate(
  database   oid,
  tablespace oid,
  filenode   oid,
  fork       text   DEFAULT 'main',
  block      bigint DEFAULT NULL
)
RETURNS TABLE (relation text, relkind "char", state text, evidence text, next_step text)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_db oid;
  v_spc oid := tablespace;
  v_rel oid;
  v_blocks bigint;
  v_old_lock_timeout text;
BEGIN
  SELECT d.oid INTO v_db FROM pg_database d WHERE d.datname = current_database();
  state := 'not established';

  IF fork IS NULL OR fork NOT IN ('main', 'fsm', 'vm', 'init') THEN
    evidence := format('fork must be main, fsm, vm or init, not %s', coalesce(quote_literal(fork), 'NULL'));
    RETURN NEXT; RETURN;
  END IF;
  IF block IS NOT NULL AND block < 0 THEN
    evidence := 'block must not be negative';
    RETURN NEXT; RETURN;
  END IF;

  IF database = 0 THEN
    IF v_spc <> 1664 THEN
      evidence := 'database 0 means a shared catalog file (global/...), whose tablespace is 1664';
      RETURN NEXT; RETURN;
    END IF;
  ELSIF database <> v_db THEN
    evidence := format('the file belongs to database %s, not to this one (%s, %s); a file number means nothing outside its own database',
                       coalesce((SELECT quote_ident(d.datname) FROM pg_database d WHERE d.oid = database), 'OID ' || database),
                       current_database(), v_db);
    next_step := 'Connect to that database and run corruption_scope_locate() there.';
    RETURN NEXT; RETURN;
  ELSIF v_spc = 1664 THEN
    evidence := 'tablespace 1664 holds shared catalogs only; give database 0 for a global/... path';
    RETURN NEXT; RETURN;
  END IF;

  -- The database's own default tablespace is written as 0 in pg_class.
  IF v_spc = (SELECT d.dattablespace FROM pg_database d WHERE d.oid = v_db) THEN
    v_spc := 0;
  END IF;

  v_rel := pg_filenode_relation(v_spc, filenode);
  IF v_rel IS NULL THEN
    evidence := format('no relation here uses file number %s in tablespace %s now. It may have been rewritten '
                       '(VACUUM FULL, TRUNCATE, REINDEX, CLUSTER) or dropped since the error was logged, '
                       'or the line came from another server', filenode, tablespace);
    next_step := 'If the error is recent, look for the relation with SELECT * FROM corruption_scope();';
    RETURN NEXT; RETURN;
  END IF;

  relation := v_rel::regclass::text;
  SELECT c.relkind INTO relkind FROM pg_class c WHERE c.oid = v_rel;

  IF block IS NOT NULL THEN
    v_old_lock_timeout := current_setting('lock_timeout');
    PERFORM set_config('lock_timeout', '1s', true);
    BEGIN
      v_blocks := pg_relation_size(v_rel, fork) / current_setting('block_size')::bigint;
    EXCEPTION WHEN lock_not_available THEN
      v_blocks := NULL;
    END;
    PERFORM set_config('lock_timeout', v_old_lock_timeout, true);
    IF v_blocks IS NULL THEN
      evidence := format('file number %s is %s now; the relation is locked, so whether block %s is inside it is not established',
                         filenode, relation, block);
      next_step := format('SELECT * FROM corruption_scope_check(%L);', relation);
      RETURN NEXT; RETURN;
    ELSIF block >= v_blocks THEN
      evidence := format('file number %s is %s now, but its %s fork has %s block(s), so block %s is past the end; '
                         'the relation was probably truncated or rewritten since', filenode, relation, fork, v_blocks, block);
      next_step := format('SELECT * FROM corruption_scope_check(%L);', relation);
      RETURN NEXT; RETURN;
    END IF;
  END IF;

  evidence := format('file number %s is %s now%s%s. Matched by number only: this function cannot tell which server '
                     'or which moment the log line came from, and it checked nothing',
                     filenode, relation,
                     CASE WHEN block IS NOT NULL THEN format(', and block %s is inside its %s fork', block, fork) ELSE '' END,
                     CASE fork WHEN 'vm' THEN ' (a visibility map page)' WHEN 'fsm' THEN ' (a free space map page)'
                               WHEN 'init' THEN ' (the init fork of an unlogged relation)' ELSE '' END);
  next_step := format('SELECT * FROM corruption_scope_check(%L);', relation)
    || CASE fork WHEN 'vm' THEN ' pg_visibility''s pg_check_visible() and pg_check_frozen() test the visibility map.'
                 ELSE '' END;
  RETURN NEXT;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.corruption_scope_locate(oid, oid, oid, text, bigint) IS
  'Name the relation behind a database, tablespace, file number, fork and block from a log line. Typed numbers only; stores nothing and checks nothing.';

-- One checksum-counter row of the summary, decided from its inputs only, so every branch can be
-- tested on any cluster (PostgreSQL 18 initdb turns checksums on by default).
CREATE FUNCTION @extschema@.corruption_scope_checksum_state(
  p_checksums text, p_failures bigint, p_last timestamptz, p_stats_reset timestamptz,
  OUT state text, OUT evidence text, OUT next_step text)
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
BEGIN
    IF p_checksums <> 'on' THEN
      state := 'not established';
      evidence := 'data checksums are off, so damaged pages are not counted';
      next_step := 'pg_config_risk explains how to turn checksums on (an offline step).';
    ELSIF coalesce(p_failures, 0) > 0 THEN
      state := 'damaged';
      evidence := format('%s failed page read(s), the last at %s; the counter counts reads, not pages, and names no relation',
                         p_failures, p_last);
      next_step := 'Find the relation and block in the server log ("invalid page in block N of relation base/D/F"), then run corruption_scope_check() on that relation.';
    ELSE
      state := 'nothing found';
      evidence := format('no failed page read since %s; pages never read are not covered',
                         coalesce(p_stats_reset::text, 'the statistics were last reset'));
      next_step := NULL;
    END IF;
END;
$fn$;

-- The cheap summary the daily check reads. Runs no amcheck.
CREATE FUNCTION @extschema@.corruption_scope(window_days integer DEFAULT 7)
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

REVOKE ALL ON FUNCTION @extschema@.corruption_scope_classify(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_amcheck() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_targets(regclass) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_check_one(oid, bigint, boolean, boolean, boolean, boolean, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_check(regclass, boolean, boolean, boolean, boolean, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_next_step(text, "char", oid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_prune(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_queue() FROM PUBLIC;
REVOKE ALL ON PROCEDURE @extschema@.corruption_scope_run(bigint, integer, boolean, text, interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_locate(oid, oid, oid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope_checksum_state(text, bigint, timestamptz, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.corruption_scope(integer) FROM PUBLIC;
