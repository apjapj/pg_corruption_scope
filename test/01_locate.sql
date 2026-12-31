-- 01_locate.sql: corruption_scope_locate() names a relation from typed log numbers, refuses numbers
-- from another database, notices a rewritten table, and stores nothing.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;
CREATE TABLE cs_loc (id int, v text);
INSERT INTO cs_loc SELECT g, repeat('x', 200) FROM generate_series(1, 500) g;
CREATE TEMP TABLE cs_ids AS
  SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS db,
         pg_relation_filenode('cs_loc') AS fn,
         pg_relation_size('cs_loc') / current_setting('block_size')::bigint AS nblocks,
         (SELECT count(*) FROM corruption_scope_history) AS hist_before;

SELECT plan(13);

SELECT is((SELECT relation FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids), 'main', 1)),
          'public.cs_loc', 'database, default tablespace and file number name the table');
SELECT is((SELECT state FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids), 'main', 1)),
          'not established', 'locating is not checking: not established');
SELECT matches((SELECT next_step FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids), 'main', 1)),
          'corruption_scope_check\(''public.cs_loc''\)', 'the next step is a real check of that table');
SELECT is((SELECT relation FROM corruption_scope_locate((SELECT db FROM cs_ids),
             (SELECT dattablespace FROM pg_database WHERE datname = current_database()), (SELECT fn FROM cs_ids))),
          'public.cs_loc', 'the database''s default tablespace given by OID works like 0');

SELECT is((SELECT relation FROM corruption_scope_locate(((SELECT db FROM cs_ids)::bigint + 1)::oid, 0, (SELECT fn FROM cs_ids))),
          NULL, 'a file number from another database names nothing');
SELECT matches((SELECT evidence FROM corruption_scope_locate(((SELECT db FROM cs_ids)::bigint + 1)::oid, 0, (SELECT fn FROM cs_ids))),
          'not to this one', 'and says it belongs to another database');

SELECT matches((SELECT evidence FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids), 'main',
                  (SELECT nblocks FROM cs_ids) + 10)),
          'past the end', 'a block past the end of the fork is called out');

SELECT is((SELECT relation FROM corruption_scope_locate(0, 1664, pg_relation_filenode('pg_database'))),
          'pg_database', 'a global/ file maps to a shared catalog with database 0 and tablespace 1664');

SELECT matches((SELECT evidence FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids), 'heap')),
          'fork must be', 'an unknown fork is refused');
SELECT matches((SELECT evidence FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids), 'vm')),
          'visibility map', 'the vm fork is named as a visibility map page');

ALTER TABLE cs_loc ALTER COLUMN id TYPE bigint;  -- a rewrite; TRUNCATE keeps the file of a table made in this transaction
SELECT is((SELECT relation FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids))),
          NULL, 'after a rewrite the old file number names nothing');
SELECT matches((SELECT evidence FROM corruption_scope_locate((SELECT db FROM cs_ids), 0, (SELECT fn FROM cs_ids))),
          'rewritten', 'and the reason mentions a rewrite');

SELECT is((SELECT count(*) FROM corruption_scope_history), (SELECT hist_before FROM cs_ids),
          'locate writes nothing to the history');

SELECT * FROM finish();
ROLLBACK;
