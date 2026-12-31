-- 01_permissions.sql: the caller's rights decide what runs. A role without the amcheck grants gets
-- "not permitted"; a database without amcheck gets "not installed". Neither is an error.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;
CREATE EXTENSION IF NOT EXISTS amcheck;
CREATE TABLE cs_perm (id int PRIMARY KEY);
INSERT INTO cs_perm SELECT generate_series(1, 100);
DELETE FROM corruption_scope_history;
CREATE ROLE cs_checker NOLOGIN;
GRANT USAGE ON SCHEMA public TO cs_checker;
GRANT SELECT ON cs_perm TO cs_checker;
GRANT EXECUTE ON FUNCTION corruption_scope_check(regclass, boolean, boolean, boolean, boolean, text),
                         corruption_scope_check_one(oid, bigint, boolean, boolean, boolean, boolean, text),
                         corruption_scope_targets(regclass), corruption_scope_amcheck(),
                         corruption_scope_classify(text, text, text),
                         corruption_scope_next_step(text, "char", oid, text, text),
                         corruption_scope(integer), corruption_scope_queue(),
                         corruption_scope_checksum_state(text, bigint, timestamptz, timestamptz)
      TO cs_checker;
GRANT SELECT, INSERT ON corruption_scope_history TO cs_checker;
GRANT USAGE ON SEQUENCE corruption_scope_run_seq TO cs_checker;

SELECT plan(10);

SET LOCAL ROLE cs_checker;
SELECT is((SELECT state FROM corruption_scope_check('cs_perm') WHERE object = 'public.cs_perm'), 'not permitted',
          'no EXECUTE on verify_heapam: not permitted');
SELECT matches((SELECT detail FROM corruption_scope_check('cs_perm') WHERE object = 'public.cs_perm'),
          'lacks EXECUTE on .*verify_heapam', 'the reason names the function');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'amcheck'), 'not permitted',
          'the summary says the role may not run checks');
RESET ROLE;

GRANT EXECUTE ON FUNCTION verify_heapam(regclass, boolean, boolean, text, bigint, bigint),
                         bt_index_check(regclass, boolean) TO cs_checker;
SET LOCAL ROLE cs_checker;
SELECT is((SELECT state FROM corruption_scope_check('cs_perm') WHERE object = 'public.cs_perm'), 'nothing found',
          'with the grant, the same role checks the table');
SELECT is((SELECT count(*)::int FROM corruption_scope() WHERE item = 'amcheck'), 0,
          'with the grants, the summary has no amcheck complaint');
-- A role granted only the 0.1.0 functions: the 0.2.0 collation row says so, the order still works.
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'collation versions'), 'not permitted',
          'without EXECUTE on the collation reader the summary row is not permitted, not an error');
SELECT ok((SELECT count(*) FROM corruption_scope_queue()) > 0,
          'and the nightly order still comes out without it');
RESET ROLE;

-- amcheck in a schema whose name holds a dot (CS-3)
CREATE SCHEMA "cs.dot";
ALTER EXTENSION amcheck SET SCHEMA "cs.dot";
SELECT is((SELECT state FROM corruption_scope_check('cs_perm') WHERE object = 'public.cs_perm'), 'nothing found',
          'amcheck in a schema named "cs.dot" still runs');

DROP EXTENSION amcheck;
SELECT is((SELECT state FROM corruption_scope_check('cs_perm') WHERE object = 'public.cs_perm'), 'not installed',
          'without amcheck: not installed');
SELECT is((SELECT state FROM corruption_scope() WHERE item = 'amcheck'), 'not installed',
          'the summary says amcheck is not installed');

SELECT * FROM finish();
ROLLBACK;
