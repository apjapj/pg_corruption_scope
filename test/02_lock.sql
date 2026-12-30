-- 02_lock.sql: a check gives up on lock_timeout instead of queueing behind an ACCESS EXCLUSIVE lock,
-- and records not established with the reason. Needs committed objects, so no outer transaction.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS amcheck;
CREATE EXTENSION IF NOT EXISTS dblink;
SET statement_timeout = '60s';
DROP TABLE IF EXISTS cs_lockme;
CREATE TABLE cs_lockme (id int PRIMARY KEY);
INSERT INTO cs_lockme SELECT generate_series(1, 100);

SELECT dblink_connect('cs_holder', format('dbname=%s port=%s host=%s', current_database(), current_setting('port'),
                                          trim(split_part(current_setting('unix_socket_directories'), ',', 1))));
SELECT dblink_exec('cs_holder', 'BEGIN');
SELECT dblink_exec('cs_holder', 'LOCK TABLE cs_lockme IN ACCESS EXCLUSIVE MODE');

SELECT plan(4);

BEGIN;
SET LOCAL lock_timeout = '5s';
SELECT is((SELECT state FROM corruption_scope_check('cs_lockme', lock_timeout => '200ms') WHERE object = 'public.cs_lockme'),
          'not established', 'a held ACCESS EXCLUSIVE lock: not established after 200 ms');
SELECT is(current_setting('lock_timeout'), '5s', 'the caller''s own lock_timeout is restored in its transaction');
COMMIT;
SELECT matches((SELECT detail FROM corruption_scope_history WHERE relname = 'public.cs_lockme' ORDER BY id DESC LIMIT 1),
          '^gave up waiting for a lock', 'the recorded reason is the lock timeout');

SELECT dblink_exec('cs_holder', 'ROLLBACK');
SELECT dblink_disconnect('cs_holder');

SELECT is((SELECT state FROM corruption_scope_check('cs_lockme') WHERE object = 'public.cs_lockme'),
          'nothing found', 'once the lock is gone, the same check runs');

SELECT * FROM finish();
DELETE FROM corruption_scope_history WHERE relname LIKE 'public.cs_lockme%';
DROP TABLE cs_lockme;
