-- 02_run.sql: the nightly procedure checks in queue order within its budgets and commits as it goes.
-- CALL with COMMIT cannot run inside BEGIN, so no outer transaction; the file cleans up after itself.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS amcheck;
DROP TABLE IF EXISTS cs_run_big, cs_run_small;
CREATE TABLE cs_run_small (id int PRIMARY KEY);
INSERT INTO cs_run_small SELECT generate_series(1, 100);
CREATE TABLE cs_run_big (id int, v text);
INSERT INTO cs_run_big SELECT g, repeat('y', 500) FROM generate_series(1, 20000) g;
-- the run plans with the size from the last VACUUM or ANALYZE, as pg_relation_size() would lock
VACUUM ANALYZE cs_run_big, cs_run_small;
DELETE FROM corruption_scope_history;
SELECT pg_size_bytes('2 MB') AS budget \gset

CALL corruption_scope_run(budget_bytes => :budget, budget_seconds => 120);

SELECT plan(5);

SELECT ok((SELECT count(*) FROM corruption_scope_history) > 0, 'the run recorded results');
SELECT is((SELECT count(DISTINCT run_id)::int FROM corruption_scope_history), 1, 'one run id');
SELECT is((SELECT count(*)::int FROM corruption_scope_history WHERE relname = 'public.cs_run_big'), 0,
          'a relation larger than the budget is skipped, not half-checked');
SELECT ok((SELECT last_checked IS NULL FROM corruption_scope_queue() WHERE relname = 'public.cs_run_big'),
          'the skipped relation stays at the front of the queue as never checked');

UPDATE corruption_scope_history SET finished_at = now() - interval '100 days';
CALL corruption_scope_run(budget_bytes => 0, budget_seconds => 120);
SELECT is((SELECT count(*)::int FROM corruption_scope_history WHERE finished_at < now() - interval '90 days'), 0,
          'rows past the 90-day retention are pruned');

SELECT * FROM finish();
DELETE FROM corruption_scope_history;
DROP TABLE cs_run_big, cs_run_small;
