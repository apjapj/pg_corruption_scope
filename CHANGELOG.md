# pg_corruption_scope changes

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
