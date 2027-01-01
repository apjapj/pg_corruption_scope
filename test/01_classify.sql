-- 01_classify.sql: errors from a check map to a state, a block and a reason, for the message forms of
-- every major (the relation path is quoted from PostgreSQL 18, bare before).
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(18);

SELECT is((SELECT state FROM corruption_scope_classify('XX001', 'invalid page in block 5 of relation base/16384/16409')),
          'damaged', 'XX001, PG 14 to 17 form: damaged');
SELECT is((SELECT blocks FROM corruption_scope_classify('XX001', 'invalid page in block 5 of relation base/16384/16409')),
          ARRAY[5]::bigint[], 'XX001, PG 14 to 17 form: block 5');
SELECT is((SELECT state FROM corruption_scope_classify('XX001', 'invalid page in block 12 of relation "base/16384/16413"')),
          'damaged', 'XX001, PG 18 and later form: damaged');
SELECT is((SELECT blocks FROM corruption_scope_classify('XX001', 'invalid page in block 12 of relation "base/16384/16413"')),
          ARRAY[12]::bigint[], 'XX001, PG 18 and later form: block 12');
SELECT is((SELECT state FROM corruption_scope_classify('XX002', 'item order invariant violated for index "t_pkey"')),
          'damaged', 'XX002 from amcheck: damaged');
SELECT is((SELECT blocks FROM corruption_scope_classify('XX002', 'item order invariant violated for index "t_pkey"')),
          NULL::bigint[], 'no block named, none invented');
SELECT is((SELECT state FROM corruption_scope_classify('42501', 'permission denied for function bt_index_check')),
          'not permitted', 'permission denied: not permitted');
SELECT is((SELECT state FROM corruption_scope_classify('55P03', 'canceling statement due to lock timeout')),
          'not established', 'lock timeout: not established');
SELECT matches((SELECT reason FROM corruption_scope_classify('55P03', 'canceling statement due to lock timeout')),
          '^gave up waiting for a lock', 'lock timeout: the reason says so');
SELECT is((SELECT state FROM corruption_scope_classify('57014', 'canceling statement due to statement timeout')),
          'not established', 'statement timeout: not established');
SELECT is((SELECT state FROM corruption_scope_classify('0A000', 'cannot check index "x"')),
          'not established', 'any other error: not established, never nothing found');
SELECT ok((SELECT count(*) FROM corruption_scope_classify(NULL, NULL)) = 1
          AND (SELECT state FROM corruption_scope_classify(NULL, NULL)) = 'not established',
          'a missing SQLSTATE is not established');

-- XX001 has two sources (0.2.0). A B-tree check with heapallindexed raises it for a table row with no
-- matching index entry; the pages read without error. It is told from a page read failure by the
-- check that raised it and the tuple address, never by the wording, which a server may translate.
SELECT is((SELECT state FROM corruption_scope_classify('XX001',
             'heap tuple (12,3) from table "t" lacks matching index tuple within index "t_f"', 'bt_index_check')),
          'damaged', 'an index that does not match its table: still damaged');
SELECT matches((SELECT reason FROM corruption_scope_classify('XX001',
             'heap tuple (12,3) from table "t" lacks matching index tuple within index "t_f"', 'bt_index_check')),
          '^the index does not match its table', 'and the reason says so, not that a page failed when read');
SELECT is((SELECT blocks FROM corruption_scope_classify('XX001',
             'heap tuple (12,3) from table "t" lacks matching index tuple within index "t_f"', 'bt_index_check')),
          NULL::bigint[], 'the heap block of the row is not reported as a damaged index block');
SELECT matches((SELECT reason FROM corruption_scope_classify('XX001',
             'Heap-Tupel (12,3) aus Tabelle »t« hat kein passendes Indextupel in Index »t_f«', 'bt_index_parent_check')),
          '^the index does not match its table', 'a translated message is told apart the same way');
SELECT matches((SELECT reason FROM corruption_scope_classify('XX001',
             'invalid page in block 3 of relation "base/5/16413"', 'bt_index_check')),
          '^the page failed verification when read', 'a page read failure during a B-tree check keeps its wording');
SELECT matches((SELECT reason FROM corruption_scope_classify('XX001',
             'invalid page in block 3 of relation base/5/16413', 'verify_heapam')),
          '^the page failed verification when read', 'and so does one during a table check');

SELECT * FROM finish();
ROLLBACK;
