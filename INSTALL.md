# Installing pg_corruption_scope

pg_corruption_scope is plain SQL and PL/pgSQL: no C, no shared library, no restart.

## From source

```
make install            # uses the pg_config on PATH
psql -c "CREATE EXTENSION amcheck"
psql -c "CREATE EXTENSION pg_corruption_scope"
```

Install it in each database you want to check. It checks only the database it is installed in, and
reads every database's checksum counter.

amcheck is not a hard dependency. Without it, `corruption_scope()` still reports checksum counters
and says amcheck is "not installed", and every check returns "not installed".

## Roles: one that checks, one that reads

Every function runs with the caller's rights and nothing is `SECURITY DEFINER`. All of the
extension's functions and its history table are revoked from PUBLIC, and amcheck's functions are
executable only by their owner, so a superuser grants each role exactly what it needs. A role that
lacks an amcheck grant gets "not permitted", not an error; so does a role that may call the
summary but not read the history, for the history rows only.

Grant the functions by name. Don't use `GRANT ... ON ALL FUNCTIONS IN SCHEMA`: in a shared schema
such as `public` that also hands over other extensions' functions. Neither role needs `pg_monitor`,
and neither needs SELECT on the tables it checks: amcheck checks no table privilege, so a role with
the amcheck grants can check every relation in the database. Give those grants only to a role you
trust with every relation's structure, as amcheck's own documentation advises.
These grants are tested as written in `test/02_grants.sql`.

The checking role runs `corruption_scope_check()` and the nightly `corruption_scope_run`:

```sql
CREATE ROLE corruption_check LOGIN;
GRANT USAGE ON SCHEMA public TO corruption_check;   -- the extension's schema, and amcheck's if different

-- amcheck (adjust the schema if amcheck lives elsewhere)
GRANT EXECUTE ON FUNCTION verify_heapam(regclass, boolean, boolean, text, bigint, bigint),
                          bt_index_check(regclass, boolean) TO corruption_check;
GRANT EXECUTE ON FUNCTION bt_index_check(regclass, boolean, boolean) TO corruption_check;   -- PostgreSQL 17+
GRANT EXECUTE ON FUNCTION gin_index_check(regclass) TO corruption_check;                     -- PostgreSQL 18+

-- pg_corruption_scope
GRANT EXECUTE ON PROCEDURE corruption_scope_run(bigint, integer, boolean, text, interval) TO corruption_check;
GRANT EXECUTE ON FUNCTION corruption_scope_check(regclass, boolean, boolean, boolean, boolean, text),
                          corruption_scope_check_one(oid, bigint, boolean, boolean, boolean, boolean, text),
                          corruption_scope_targets(regclass), corruption_scope_amcheck(),
                          corruption_scope_classify(text, text, text),
                          corruption_scope_next_step(text, "char", oid, text, text),
                          corruption_scope_queue(), corruption_scope_prune(interval),
                          corruption_scope_collation_risk()
      TO corruption_check;
GRANT SELECT, INSERT, DELETE ON corruption_scope_history TO corruption_check;   -- DELETE is the 90-day prune
GRANT USAGE ON SEQUENCE corruption_scope_run_seq TO corruption_check;
```

The reading role is the one the daily check connects as. It reads the summary and the history,
and can't run a check or change the history:

```sql
CREATE ROLE corruption_read LOGIN;
GRANT USAGE ON SCHEMA public TO corruption_read;
GRANT EXECUTE ON FUNCTION corruption_scope(integer),
                          corruption_scope_checksum_state(text, bigint, timestamptz, timestamptz),
                          corruption_scope_amcheck(), corruption_scope_queue(),
                          corruption_scope_next_step(text, "char", oid, text, text),
                          corruption_scope_collation_risk()
      TO corruption_read;
GRANT SELECT ON corruption_scope_history TO corruption_read;
```

`corruption_scope_collation_risk()` is new in 0.2.0. A role granted the 0.1.0 list keeps working
after `ALTER EXTENSION pg_corruption_scope UPDATE`: the summary's "collation versions" row says
"not permitted" and the nightly order leaves the collation step out until the grant is added.

The alerts (0.2.0) run on the primary, from cron after the nightly run, as a role with:

```sql
CREATE ROLE corruption_alert LOGIN;
GRANT USAGE ON SCHEMA public TO corruption_alert;
GRANT EXECUTE ON FUNCTION corruption_scope_notify(interval), corruption_scope_notify_resolved(interval),
                          corruption_scope_finding(text, text)
      TO corruption_alert;
GRANT SELECT ON corruption_scope_history TO corruption_alert;
GRANT SELECT, INSERT, UPDATE, DELETE ON corruption_scope_alert TO corruption_alert;
```

`pg_stat_database`'s checksum counters are readable by every role. See `docs/alerting.md` for what
alerts and the payloads.

The summary includes pg_config_risk's corruption rows only if the reading role may call
`config_risk()`. Without that grant the row says "not permitted"; nothing else changes.

`corruption_scope_locate()` is for the DBA who is reading a log line. Grant
`EXECUTE ON FUNCTION corruption_scope_locate(oid, oid, oid, text, bigint)` only to the roles that do that.

amcheck's own documentation asks for care before granting its functions: its messages describe
structure, not data, but a role that can also cause damage might learn something from them. The
history table holds relation names and amcheck's messages, never row data, so grant SELECT on it
only to roles that should see them.

## Running the nightly check

`CALL corruption_scope_run(...)` must be called at top level, not inside `BEGIN`, because it commits
after each relation. Give it a byte budget and a time budget that fit your quiet hour:

```
CALL corruption_scope_run(budget_bytes => 50000000000, budget_seconds => 3600);
```

The time budget is checked between relations: a relation that has started always finishes. To cap
the whole call, set `statement_timeout` for the cron connection. A relation larger than the byte
budget is skipped and stays at the front of the queue; `corruption_scope()` shows how much of the
database is not covered.

## Removing it

```
DROP EXTENSION pg_corruption_scope;
```

This drops the history table with it.
