-- 01_summary.sql: corruption_scope() reads counters, recorded damage and coverage without running a
-- check, and never calls anything healthy.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;
DELETE FROM corruption_scope_history;

SELECT plan(14);

SELECT is((SELECT count(*)::int FROM corruption_scope() WHERE item LIKE 'checksum failures: %'),
          (SELECT count(*)::int FROM pg_stat_database), 'one checksum row per database, plus shared objects');
SELECT is((SELECT DISTINCT state FROM corruption_scope() WHERE item LIKE 'checksum failures: %'),
          CASE WHEN current_setting('data_checksums') = 'on' THEN 'nothing found' ELSE 'not established' END,
          'checksum rows: nothing found when on, not established when off');
SELECT ok(current_setting('data_checksums') <> 'on'
          OR (SELECT bool_and(evidence LIKE '%pages never read are not covered%') FROM corruption_scope() WHERE item LIKE 'checksum failures: %'),
          'a zero counter says what it does not cover');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'verification coverage'), 'not established',
          'no history: coverage is not established');
SELECT ok(NOT EXISTS (SELECT 1 FROM corruption_scope() WHERE state IN ('ok', 'healthy') OR evidence ILIKE '%healthy%'),
          'no row says ok or healthy');

-- The decision itself, for every setting: PostgreSQL 18 and later test clusters have checksums on.
SELECT is((SELECT state FROM corruption_scope_checksum_state('off', NULL, NULL, NULL)), 'not established',
          'checksums off: a NULL counter is not established, never nothing found');
SELECT is((SELECT state FROM corruption_scope_checksum_state('on', 0, NULL, now())), 'nothing found',
          'checksums on and a zero counter: nothing found');
SELECT is((SELECT state FROM corruption_scope_checksum_state('on', 3, now(), now())), 'damaged',
          'checksums on and failed reads: damaged');

INSERT INTO corruption_scope_history (run_id, started_at, finished_at, relid, relname, relkind, check_used,
                                      relation_bytes, state, blocks, sqlstate, detail, server_version)
VALUES (1, now(), now(), 'pg_class'::regclass, 'pg_catalog.pg_class', 'r', 'verify_heapam', 8192,
        'damaged', ARRAY[5], 'XX001', 'the page failed verification when read', 180000);
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'damaged: pg_catalog.pg_class'), 'damaged',
          'a recorded damaged result is listed');
SELECT matches((SELECT evidence FROM corruption_scope() WHERE item = 'damaged: pg_catalog.pg_class'), 'blocks \{5\}',
          'with its block');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'verification coverage'), 'info',
          'with history, coverage is evidence, not a verdict');

INSERT INTO corruption_scope_history (run_id, started_at, finished_at, relid, relname, relkind, check_used,
                                      relation_bytes, state, server_version)
VALUES (2, now(), now() + interval '1 second', 'pg_class'::regclass, 'pg_catalog.pg_class', 'r', 'verify_heapam', 8192,
        'nothing found', 180000);
SELECT is((SELECT count(*)::int FROM corruption_scope() WHERE item = 'damaged: pg_catalog.pg_class'), 0,
          'a later clean re-check clears the damaged line');

-- A role that may call the summary but not read the history still gets the counters (CS-2).
CREATE ROLE cs_nohist NOLOGIN;
GRANT USAGE ON SCHEMA public TO cs_nohist;
GRANT EXECUTE ON FUNCTION corruption_scope(integer),
                          corruption_scope_checksum_state(text, bigint, timestamptz, timestamptz),
                          corruption_scope_amcheck() TO cs_nohist;
SET LOCAL ROLE cs_nohist;
CREATE TEMP TABLE cs_nohist_sum AS SELECT * FROM corruption_scope();
RESET ROLE;
SELECT is((SELECT state FROM cs_nohist_sum WHERE item = 'history'), 'not permitted',
          'without SELECT on the history: one not permitted row, not an error');
SELECT ok((SELECT count(*) FROM cs_nohist_sum WHERE item LIKE 'checksum failures: %') > 0,
          'and the checksum counters are still reported');

SELECT * FROM finish();
ROLLBACK;
