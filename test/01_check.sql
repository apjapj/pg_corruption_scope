-- 01_check.sql: corruption_scope_check() covers a relation's scope, picks the right check per
-- relation type and major, records each result, and never says more than the check established.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;
CREATE EXTENSION IF NOT EXISTS amcheck;

CREATE TABLE cs_t (id int PRIMARY KEY, v text, j jsonb);
INSERT INTO cs_t SELECT g, md5(g::text), jsonb_build_object('a', g) FROM generate_series(1, 2000) g;
CREATE INDEX cs_t_gin ON cs_t USING gin (j);
CREATE INDEX cs_t_brin ON cs_t USING brin (id);
CREATE INDEX cs_t_v ON cs_t (v);
CREATE TABLE cs_p (id int, v text) PARTITION BY RANGE (id);
CREATE TABLE cs_p1 PARTITION OF cs_p FOR VALUES FROM (0) TO (100);
CREATE TABLE cs_p2 PARTITION OF cs_p FOR VALUES FROM (100) TO (200);
CREATE INDEX cs_p_id ON cs_p (id);

CREATE TEMP TABLE cs_r AS SELECT * FROM corruption_scope_check('cs_t');

SELECT plan(19);

SELECT is((SELECT state FROM cs_r WHERE object = 'public.cs_t'), 'nothing found', 'the table: nothing found');
SELECT is((SELECT check_used FROM cs_r WHERE object = 'public.cs_t'), 'verify_heapam', 'the table: verify_heapam');
SELECT is((SELECT state FROM cs_r WHERE object = 'public.cs_t_pkey'), 'nothing found', 'the primary key: nothing found');
SELECT is((SELECT check_used FROM cs_r WHERE object = 'public.cs_t_v'), 'bt_index_check', 'a B-tree index: bt_index_check');
SELECT ok(EXISTS (SELECT 1 FROM cs_r WHERE object LIKE 'pg_toast.pg_toast_%' AND object NOT LIKE '%_index'),
          'the TOAST table is in scope');
SELECT ok(EXISTS (SELECT 1 FROM cs_r WHERE object LIKE 'pg_toast.pg_toast_%_index'),
          'the TOAST index is in scope');
SELECT is((SELECT state FROM cs_r WHERE object = 'public.cs_t_brin'), 'not established', 'BRIN: not established');
SELECT matches((SELECT detail FROM cs_r WHERE object = 'public.cs_t_brin'), 'no check for brin', 'BRIN: the reason says there is no check');
SELECT is((SELECT state FROM cs_r WHERE object = 'public.cs_t_gin'),
          CASE WHEN current_setting('server_version_num')::int >= 180000 THEN 'nothing found' ELSE 'not established' END,
          'GIN: checked from PG 18, not established before');
SELECT ok(NOT EXISTS (SELECT 1 FROM cs_r WHERE state NOT IN ('damaged', 'nothing found', 'not established', 'not permitted', 'not installed')),
          'every row uses one of the five states');

SELECT is((SELECT count(*)::int FROM corruption_scope_history h JOIN cs_r r ON r.object = h.relname),
          (SELECT count(*)::int FROM cs_r), 'every result is recorded once');
SELECT ok((SELECT count(DISTINCT run_id) FROM corruption_scope_history h JOIN cs_r r ON r.object = h.relname) = 1,
          'one call is one run');

-- an index checked by name brings its table
SELECT set_eq($$SELECT object FROM corruption_scope_check('cs_t_v')$$,
              $$SELECT object FROM cs_r$$, 'an index brings its table and the table''s scope');

-- a partitioned table stands for its leaf partitions
SELECT set_eq($$SELECT object FROM corruption_scope_check('cs_p') WHERE object NOT LIKE 'pg_toast.%'$$,
              $$VALUES ('public.cs_p1'), ('public.cs_p2'), ('public.cs_p1_id_idx'), ('public.cs_p2_id_idx')$$,
              'a partitioned table is checked through its leaf partitions and their indexes');

-- checkunique: run where it exists, and said plainly where it does not
SELECT ok(CASE WHEN current_setting('server_version_num')::int >= 170000
               THEN (SELECT state FROM corruption_scope_check('cs_t', checkunique => true) WHERE object = 'public.cs_t_pkey') = 'nothing found'
               ELSE (SELECT detail FROM corruption_scope_check('cs_t', checkunique => true) WHERE object = 'public.cs_t_pkey')
                    LIKE '%checkunique was not run%' END,
          'checkunique runs from PG 17 and says it was not run before');

-- an invalid index is refused with a reason, not passed off as checked
UPDATE pg_index SET indisvalid = false WHERE indexrelid = 'cs_t_v'::regclass;
SELECT is((SELECT state FROM corruption_scope_check('cs_t') WHERE object = 'public.cs_t_v'), 'not established',
          'an invalid index: not established');
SELECT matches((SELECT detail FROM corruption_scope_check('cs_t') WHERE object = 'public.cs_t_v'),
          '^the index is not valid', 'an invalid index: the reason says so');
UPDATE pg_index SET indisvalid = true WHERE indexrelid = 'cs_t_v'::regclass;

-- parent_check is used only when asked for by name
SELECT is((SELECT check_used FROM corruption_scope_check('cs_t', parent_check => true) WHERE object = 'public.cs_t_v'),
          'bt_index_parent_check', 'parent_check => true uses bt_index_parent_check');

-- the next step for nothing found is empty: no advice where nothing was found
SELECT is((SELECT next_step FROM cs_r WHERE object = 'public.cs_t'), NULL, 'no next step after nothing found');

SELECT * FROM finish();
ROLLBACK;
