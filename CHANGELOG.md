# pg_corruption_scope changes

## 0.2.0 - 2026-12-31

- Fix: an index that no longer matches its table, with every page intact, was described as "the
  page failed verification when read". amcheck's B-tree check with `heapallindexed` raises the same
  SQLSTATE (XX001) as a failed page read when a table row has no matching index entry. The two are
  now told apart by the check that raised the error and the tuple address it names, never by the
  message wording, which a server may translate. Both stay "damaged". The next step for a mismatch
  says that `REINDEX` alone does not cure an index built on a falsely `IMMUTABLE` function or on a
  collation whose version changed.
- `corruption_scope_collation_risk()` lists the indexes whose collation version changed since it
  was recorded (key columns, key expressions and collations named in an expression or predicate),
  with a check that compares each index with its table, the `REINDEX INDEX CONCURRENTLY` command and
  the `ALTER COLLATION ... REFRESH VERSION` (or `ALTER DATABASE ... REFRESH COLLATION VERSION`) to
  run after every index on that collation is rebuilt. The nightly order checks those indexes right
  after damaged relations until each has been checked clean in the last 7 days, and the summary has
  a "collation versions" row with the new state `at risk`. PostgreSQL 14 records no version for the
  database default collation; that is reported as not established.
- Family alerts on the `corruption_scope` channel: `corruption_scope_notify()` sends `alerting` for a
  database with a failed page read within the window (7 days by default), again each time its
  failure counter doubles, and once for each relation whose latest recorded check found damage.
  `corruption_scope_notify_resolved()` sends `cleared` when no failed read happened for the window
  or the counter was reset, and when a later check finds nothing or the relation is gone.

## 0.1.0 - 2026-12-29

The first public release.

- `corruption_scope()` reads checksum failures for every database and for shared objects, settings
  that hide damage, recorded damage and verification coverage, without running a check. With
  pg_config_risk installed it adds that tool's corruption-level rows through `config_risk()`.
- `corruption_scope_check()` checks a relation and its scope with amcheck, with the caller's rights,
  catches each error on its own and records each result. B-tree, GIN (PostgreSQL 18+), heap, TOAST,
  materialized view and sequence (PostgreSQL 15+) checks; others are reported as not established.
- `corruption_scope_locate()` names the relation behind a database, tablespace, file number, fork and
  block from a log line. Typed numbers only; it stores nothing and checks nothing.
- `corruption_scope_run()` is the nightly rotation within a byte and time budget, committing after
  each relation, and prunes history older than 90 days.
- No alerts yet, no background worker, no repair of any kind.

Security contact: security@slonik.vip.
