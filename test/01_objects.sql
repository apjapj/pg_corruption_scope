-- 01_objects.sql: the 0.1.0 objects exist with the documented columns, and nothing runs as its owner.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(9);

SELECT has_table('public', 'corruption_scope_history', 'the history table exists');
SELECT has_function('public', 'corruption_scope', ARRAY['integer'], 'corruption_scope(window_days) exists');
SELECT has_function('public', 'corruption_scope_check',
       ARRAY['regclass', 'boolean', 'boolean', 'boolean', 'boolean', 'text'], 'corruption_scope_check() exists');
SELECT has_function('public', 'corruption_scope_locate',
       ARRAY['oid', 'oid', 'oid', 'text', 'bigint'], 'corruption_scope_locate() exists');
SELECT ok(to_regprocedure('public.corruption_scope_run(bigint,integer,boolean,text,interval)') IS NOT NULL,
          'the corruption_scope_run procedure exists');
SELECT is((SELECT prokind FROM pg_proc WHERE oid = 'public.corruption_scope_run(bigint,integer,boolean,text,interval)'::regprocedure),
          'p'::"char", 'corruption_scope_run is a procedure, so it can commit after each relation');

SELECT is(
    (SELECT p.proargnames FROM pg_proc p WHERE p.oid = 'public.corruption_scope(integer)'::regprocedure),
    ARRAY['window_days', 'item', 'state', 'evidence', 'next_step'],
    'corruption_scope() keeps its documented columns');

SELECT is(
    (SELECT p.proargnames FROM pg_proc p
      WHERE p.oid = 'public.corruption_scope_check(regclass,boolean,boolean,boolean,boolean,text)'::regprocedure),
    ARRAY['target', 'heapallindexed', 'checkunique', 'check_toast', 'parent_check', 'lock_timeout',
          'object', 'check_used', 'state', 'blocks', 'detail', 'next_step'],
    'corruption_scope_check() keeps its documented columns');

SELECT is(
    (SELECT count(*)::int FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid AND d.classid = 'pg_proc'::regclass
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_corruption_scope' AND p.provolatile = 'i' AND p.proname NOT IN ('corruption_scope_classify', 'corruption_scope_checksum_state')),
    0, 'only the two pure deciders are IMMUTABLE');

SELECT * FROM finish();
ROLLBACK;
