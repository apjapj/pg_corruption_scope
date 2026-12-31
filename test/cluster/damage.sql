-- damage.sql: run by test/cluster/run.sh against a cluster with one damaged heap page (block 5 of
-- cs_small) and one damaged index page (block 3 of cs_small_v). psql variables: db, heap_fn.
\set ON_ERROR_STOP 1
SET client_min_messages = error;

SELECT plan(18);

CREATE TEMP TABLE r AS SELECT * FROM corruption_scope_check('cs_small');

SELECT is((SELECT state FROM r WHERE object = 'public.cs_small'), 'damaged', 'the damaged table: damaged');
SELECT is((SELECT blocks FROM r WHERE object = 'public.cs_small'), ARRAY[5]::bigint[], 'the damaged table: block 5');
SELECT is((SELECT state FROM r WHERE object = 'public.cs_small_v'), 'damaged', 'the damaged index: damaged');
SELECT is((SELECT blocks FROM r WHERE object = 'public.cs_small_v'), ARRAY[3]::bigint[], 'the damaged index: block 3');
SELECT is((SELECT state FROM r WHERE object = 'public.cs_small_pkey'), 'nothing found',
          'the undamaged index: nothing found, and the run went on past the damage');
SELECT matches((SELECT next_step FROM r WHERE object = 'public.cs_small_v'), 'Check the table too',
          'a damaged index points at its table');
SELECT matches((SELECT next_step FROM r WHERE object = 'public.cs_small'), 'Nothing was changed',
          'the next step says nothing was changed');

SELECT is((SELECT count(*)::int FROM corruption_scope_history WHERE state = 'damaged'), 2,
          'both damaged results are recorded');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'damaged: public.cs_small'), 'damaged',
          'the summary lists the damaged table');

-- The counter is updated asynchronously on PostgreSQL 14; wait up to five seconds for it.
DO $$
BEGIN
  FOR i IN 1..50 LOOP
    PERFORM pg_stat_clear_snapshot();
    EXIT WHEN (SELECT checksum_failures FROM pg_stat_database WHERE datname = current_database()) > 0;
    PERFORM pg_sleep(0.1);
  END LOOP;
END $$;
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'checksum failures: postgres'), 'damaged',
          'the checksum counter row for this database is damaged');

-- 0.2.0 alerts: one for the failed reads in this database, one for each damaged relation.
SELECT is(corruption_scope_notify(), 3::bigint, 'the alerts: checksum failures in this database and two damaged relations');
SELECT is((SELECT string_agg(alert || ':' || CASE WHEN relid IS NULL THEN object ELSE relid::regclass::text END, ','
                            ORDER BY alert, CASE WHEN relid IS NULL THEN object ELSE relid::regclass::text END)
             FROM corruption_scope_alert),
          'checksum failures:postgres,relation damaged:cs_small,relation damaged:cs_small_v',
          'one standing alert each');
SELECT is(corruption_scope_notify(), 0::bigint, 'nothing is sent twice while the counter has not doubled');
SELECT is(corruption_scope_finding('bt_index_check', (SELECT detail FROM r WHERE object = 'public.cs_small_v')),
          'page failed verification when read', 'a damaged index page is a page read failure, not an index mismatch');

SELECT is((SELECT relation FROM corruption_scope_locate(:db, 0, :heap_fn, 'main', 5)), 'public.cs_small',
          'the logged numbers locate the damaged table');
SELECT is((SELECT count(*)::int FROM corruption_scope_history WHERE state = 'damaged'), 2,
          'locating added nothing to the history');

-- ignore_checksum_failure reads past the damage; the summary must say damage can be hidden.
SET ignore_checksum_failure = on;
SELECT ok((SELECT count(*) FROM cs_small WHERE id > 0) >= 0, 'with ignore_checksum_failure the table reads');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'settings that hide damage'), 'not established',
          'the summary says a setting can hide damage');
RESET ignore_checksum_failure;

SELECT * FROM finish();
