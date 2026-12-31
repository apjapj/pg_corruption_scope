-- 03_mismatch_collation.sql: 0.2.0. An index that no longer matches its table, with intact files, is
-- damaged but not a page read failure; indexes on a collation whose version changed are listed,
-- ordered first for the nightly run and reported by the summary. Everything is rolled back.
--
-- The mismatch is made the way it happens in the field without touching a file: a function the
-- index uses is marked IMMUTABLE and then changed. It is PL/pgSQL on purpose: a SQL function is
-- inlined into the index expression the session caches, so a change to its body stays unseen in the
-- session that built the index. The collation change is simulated by rewriting the
-- recorded version of a collation created here, inside the transaction; the library version cannot
-- be changed in a test.
CREATE EXTENSION IF NOT EXISTS pgtap;

-- ICU collations need a server encoding ICU supports; the CI containers run initdb --no-locale (SQL_ASCII).
SELECT count(*) > 0 AND pg_catalog.getdatabaseencoding() = 'UTF8' AS has_icu FROM pg_collation WHERE collprovider = 'i' \gset

BEGIN;
CREATE EXTENSION IF NOT EXISTS amcheck;
DELETE FROM corruption_scope_history;

SELECT plan(14);

-- 1. A falsely IMMUTABLE function: the index keeps the old values, the table computes new ones.
CREATE FUNCTION cs_mm_key(int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS 'BEGIN RETURN $1; END';
CREATE TABLE cs_mm (id int NOT NULL);
INSERT INTO cs_mm SELECT generate_series(1, 2000);
CREATE INDEX cs_mm_key_idx ON cs_mm (cs_mm_key(id));
CREATE OR REPLACE FUNCTION cs_mm_key(int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS 'BEGIN RETURN $1 + 100000; END';

CREATE TEMP TABLE mm AS
SELECT * FROM corruption_scope_check('cs_mm', heapallindexed => true) WHERE object = 'public.cs_mm_key_idx';

SELECT is((SELECT state FROM mm), 'damaged', 'an index that does not match its table is damaged');
SELECT matches((SELECT detail FROM mm), '^the index does not match its table',
               'the detail says the index does not match its table');
SELECT ok((SELECT detail NOT LIKE '%page failed verification%' FROM mm),
          'and does not say a page failed when read');
SELECT matches((SELECT next_step FROM mm), 'IMMUTABLE',
               'the next step warns that a falsely IMMUTABLE function makes a rebuild drift again');
SELECT is((SELECT state FROM corruption_scope_check('cs_mm', heapallindexed => true) WHERE object = 'public.cs_mm'),
          'nothing found', 'the table itself reads clean');
SELECT is((SELECT sqlstate FROM corruption_scope_history WHERE relname = 'public.cs_mm_key_idx' ORDER BY id LIMIT 1),
          'XX001', 'the recorded SQLSTATE is the server''s XX001, unchanged');

-- 2. A collation whose recorded version no longer matches the library. The damaged index above would
-- come first in the nightly order; clear its record so the order is about the collation alone.
DELETE FROM corruption_scope_history;
\if :has_icu
CREATE COLLATION cs_coll_t (provider = icu, locale = 'und');
CREATE TABLE cs_ct (id int PRIMARY KEY, name text COLLATE cs_coll_t, code text COLLATE "C");
INSERT INTO cs_ct SELECT g, md5(g::text), g::text FROM generate_series(1, 200) g;
CREATE INDEX cs_ct_name ON cs_ct (name);
CREATE INDEX cs_ct_code ON cs_ct (code);
CREATE INDEX cs_ct_expr ON cs_ct (lower(code) COLLATE cs_coll_t);
CREATE INDEX cs_ct_pred ON cs_ct (id) WHERE name COLLATE cs_coll_t > 'm';

SELECT is((SELECT count(*)::int FROM corruption_scope_collation_risk() WHERE collation_name LIKE '%cs_coll_t%'), 0,
          'a collation whose version matches lists nothing');

UPDATE pg_collation SET collversion = '0.0-before-upgrade' WHERE collname = 'cs_coll_t';

SELECT is((SELECT array_agg(index_name ORDER BY index_name) FROM corruption_scope_collation_risk()
            WHERE collation_name LIKE '%cs_coll_t%' AND state = 'at risk'),
          ARRAY['public.cs_ct_expr', 'public.cs_ct_name', 'public.cs_ct_pred'],
          'the key column, the key expression and the predicate on the changed collation are at risk; the "C" index is not');
SELECT is((SELECT rebuild_command FROM corruption_scope_collation_risk() WHERE index_name = 'public.cs_ct_name'),
          'REINDEX INDEX CONCURRENTLY public.cs_ct_name;', 'the rebuild command is printed');
SELECT matches((SELECT refresh_command FROM corruption_scope_collation_risk() WHERE index_name = 'public.cs_ct_name'),
          '^ALTER COLLATION .*cs_coll_t.* REFRESH VERSION;$', 'and the refresh to run after every rebuild');
SELECT matches((SELECT check_command FROM corruption_scope_collation_risk() WHERE index_name = 'public.cs_ct_name'),
          'heapallindexed => true', 'and a check that compares the index with its table');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'collation versions'), 'at risk',
          'the summary reports indexes at risk');
SELECT is((SELECT relname FROM corruption_scope_queue() LIMIT 1) IN ('public.cs_ct_expr', 'public.cs_ct_name', 'public.cs_ct_pred'), true,
          'the nightly order checks an at-risk index first');
SELECT * FROM corruption_scope_check('cs_ct_name');
SELECT ok((SELECT relname FROM corruption_scope_queue() LIMIT 1) <> 'public.cs_ct_name',
          'once checked clean it is no longer ahead of the rest');
\else
SELECT skip('no ICU collation on this server', 8);
\endif

SELECT * FROM finish();
ROLLBACK;
