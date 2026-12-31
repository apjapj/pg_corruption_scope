-- 02_grants.sql: the two roles in INSTALL.md, with exactly the grants it lists and nothing more
-- (no pg_monitor, no SELECT on checked tables, nothing granted schema-wide). Keep this file and
-- INSTALL.md in step. The runner's CALL commits, so there is no outer transaction; roles are
-- dropped at the end.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS amcheck;
DROP TABLE IF EXISTS cs_grant_t;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cs_test_runner') THEN
    EXECUTE 'DROP OWNED BY cs_test_runner'; EXECUTE 'DROP ROLE cs_test_runner'; END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cs_test_reader') THEN
    EXECUTE 'DROP OWNED BY cs_test_reader'; EXECUTE 'DROP ROLE cs_test_reader'; END IF;
END $$;
CREATE TABLE cs_grant_t (id int PRIMARY KEY, v text);
INSERT INTO cs_grant_t SELECT g, 'x' FROM generate_series(1, 500) g;
CREATE INDEX cs_grant_gin ON cs_grant_t USING gin (to_tsvector('simple', v));
VACUUM ANALYZE cs_grant_t;
DELETE FROM corruption_scope_history;

-- INSTALL.md: the checking role
CREATE ROLE cs_test_runner NOLOGIN;
GRANT USAGE ON SCHEMA public TO cs_test_runner;
GRANT EXECUTE ON FUNCTION verify_heapam(regclass, boolean, boolean, text, bigint, bigint),
                          bt_index_check(regclass, boolean) TO cs_test_runner;
DO $$ BEGIN
  IF to_regprocedure('bt_index_check(regclass, boolean, boolean)') IS NOT NULL THEN
    GRANT EXECUTE ON FUNCTION bt_index_check(regclass, boolean, boolean) TO cs_test_runner; END IF;
  IF to_regprocedure('gin_index_check(regclass)') IS NOT NULL THEN
    EXECUTE 'GRANT EXECUTE ON FUNCTION gin_index_check(regclass) TO cs_test_runner'; END IF;
END $$;
GRANT EXECUTE ON PROCEDURE corruption_scope_run(bigint, integer, boolean, text, interval) TO cs_test_runner;
GRANT EXECUTE ON FUNCTION corruption_scope_check(regclass, boolean, boolean, boolean, boolean, text),
                          corruption_scope_check_one(oid, bigint, boolean, boolean, boolean, boolean, text),
                          corruption_scope_targets(regclass), corruption_scope_amcheck(),
                          corruption_scope_classify(text, text, text),
                          corruption_scope_next_step(text, "char", oid, text, text),
                          corruption_scope_queue(), corruption_scope_prune(interval),
                          corruption_scope_collation_risk()
      TO cs_test_runner;
GRANT SELECT, INSERT, DELETE ON corruption_scope_history TO cs_test_runner;
GRANT USAGE ON SEQUENCE corruption_scope_run_seq TO cs_test_runner;

-- INSTALL.md: the read-only role for the daily summary
CREATE ROLE cs_test_reader NOLOGIN;
GRANT USAGE ON SCHEMA public TO cs_test_reader;
GRANT EXECUTE ON FUNCTION corruption_scope(integer),
                          corruption_scope_checksum_state(text, bigint, timestamptz, timestamptz),
                          corruption_scope_amcheck(), corruption_scope_queue(),
                          corruption_scope_next_step(text, "char", oid, text, text),
                          corruption_scope_collation_risk()
      TO cs_test_reader;
GRANT SELECT ON corruption_scope_history TO cs_test_reader;

SET ROLE cs_test_runner;
CALL corruption_scope_run(budget_bytes => pg_size_bytes('50 MB'), budget_seconds => 120);
CREATE TEMP TABLE cs_g_check AS SELECT * FROM corruption_scope_check('cs_grant_t');
RESET ROLE;

SELECT plan(11);

SELECT ok((SELECT count(*) FROM corruption_scope_history WHERE relname = 'public.cs_grant_t' AND state = 'nothing found') > 0,
          'runner: the nightly run checks a table it has no SELECT on');
SELECT is((SELECT count(*)::int FROM corruption_scope_history WHERE state = 'not permitted'
             AND relname LIKE 'public.cs_grant%'), 0,
          'runner: nothing it was meant to check came back not permitted');
SELECT is((SELECT string_agg(DISTINCT state, ',') FROM cs_g_check
            WHERE object <> 'public.cs_grant_gin' OR to_regprocedure('gin_index_check(regclass)') IS NOT NULL),
          'nothing found',
          'runner: corruption_scope_check() covers the table, TOAST and indexes (GIN from PostgreSQL 18)');

SET ROLE cs_test_reader;
CREATE TEMP TABLE cs_g_sum AS SELECT * FROM corruption_scope();
RESET ROLE;
SELECT ok((SELECT count(*) FROM cs_g_sum WHERE item LIKE 'checksum failures: %') > 0,
          'reader: the summary reads checksum counters without pg_monitor');
SELECT is((SELECT state FROM cs_g_sum WHERE item = 'verification coverage'), 'info',
          'reader: the summary sees the runner''s history');
SELECT is((SELECT count(*)::int FROM cs_g_sum WHERE item = 'amcheck'), 0,
          'reader: no amcheck complaint while checks are being recorded by the runner');
SELECT ok((SELECT state FROM cs_g_sum WHERE item = 'collation versions') <> 'not permitted',
          'reader: the INSTALL.md grants include the collation reader');

SET ROLE cs_test_reader;
SELECT throws_ok($$SELECT * FROM corruption_scope_check('cs_grant_t')$$, '42501', NULL,
          'reader: may not run checks');
SELECT throws_ok($$DELETE FROM corruption_scope_history$$, '42501', NULL, 'reader: may not delete history');
SELECT throws_ok($$INSERT INTO corruption_scope_history (run_id, started_at, finished_at, relid, relname, relkind,
                     check_used, relation_bytes, state, server_version)
                   VALUES (0, now(), now(), 'pg_class'::regclass, 'x', 'r', 'x', 0, 'damaged', 0)$$,
          '42501', NULL, 'reader: may not write history');
SELECT throws_ok($$SELECT * FROM cs_grant_t$$, '42501', NULL, 'reader: no access to table data');
RESET ROLE;

SELECT * FROM finish();

DROP TABLE cs_grant_t;
DELETE FROM corruption_scope_history;
DROP OWNED BY cs_test_runner;
DROP ROLE cs_test_runner;
DROP OWNED BY cs_test_reader;
DROP ROLE cs_test_reader;
