# pg_corruption_scope: design note

**Status: design approved 2026-12-28 (extension, part of the family; history from 0.1.0, kept 90 days;
log input by typed numbers only). 0.1.0 is under review; not released.**

## The question

**What is damaged, and how far does it go?**

After a corruption signal (a rise in `pg_stat_database.checksum_failures`, an `invalid page in block
N of relation ...` error, an amcheck error, or a storage incident) the DBA needs the size of the
problem before choosing between a rebuild, a restore and a failover. PostgreSQL has the checks
(amcheck, pg_amcheck, pg_checksums) but no record of what was checked, no way from a counter or a log
line to the objects behind it, and no budget that fits a nightly window. pg_amcheck skips GIN, GiST and
BRIN indexes without a word.

## States

Every result is one of: **damaged** (a check or a recorded checksum failure points at the object),
**nothing found** (a named check ran to the end with named options and raised nothing; never
shortened to ok), **not established** (not checked, no check exists, or the check could not run;
always with the reason), **not permitted** (the caller lacks `EXECUTE` on the amcheck function) and
**not installed**. Summary rows that are evidence rather than a result use **info**. No row, summary
or exit code says healthy: amcheck can only prove the presence of corruption.

## What 0.1.0 contains

- `corruption_scope(window_days)`: checksum counters for every database and shared objects, the
  settings that hide damage (`ignore_checksum_failure`, `zero_damaged_pages`, read from
  `pg_settings`), whether amcheck is installed and callable, relations whose latest result is
  damaged, verification coverage as evidence, and pg_config_risk's corruption rows when installed.
  Runs no check.
- `corruption_scope_check(target, heapallindexed, checkunique, check_toast, parent_check,
  lock_timeout)`: the target's scope (table, TOAST table, every index; an index brings its table; a
  partitioned table or index stands for its leaf partitions). One amcheck call per relation, each in
  its own exception block, each result recorded on a primary.
- `corruption_scope_locate(database, tablespace, filenode, fork, block)`: typed numbers from a log
  line. Refuses another database, notices a rewritten or truncated relation and a block past the end,
  names the fork, writes nothing and never records damage.
- `CALL corruption_scope_run(budget_bytes, budget_seconds, heapallindexed, lock_timeout, retention)`:
  the rotation in `corruption_scope_queue()` order (damaged first, then never checked, then oldest),
  committing after each relation, then pruning history past the retention.
- `corruption_scope_history`: one row per relation check: relation name at check time, function,
  options, times, size, state, blocks, SQLSTATE and amcheck's message. No row data, no caller text.

Defaults: `verify_heapam` without `check_toast`, `bt_index_check` without heapallindexed,
`lock_timeout` 1 s per check. `bt_index_parent_check` only with `parent_check => true`, because it
takes ShareLock and blocks writes.

## Measured facts the design rests on (lab, PostgreSQL 14 to 19, 2026-12-28)

- `verify_heapam` and `bt_index_check` raise SQLSTATE XX001 on a checksum failure rather than returning
  a row; a PL/pgSQL exception block catches it and the next relation is checked.
- A plain `count(*)` on a table with a damaged heap page succeeded through an index-only scan: damage
  can sit unread with the counter at zero. Rotation is what finds it.
- `checksum_failures` counts failed reads, not pages (two pages, four reads, four counted, on 15 to 19).
- The log path is quoted from PostgreSQL 18 and bare before; the classifier accepts both.
- `bt_index_check` and `verify_heapam` take AccessShareLock; `bt_index_parent_check` takes ShareLock
  and an INSERT waited behind it on every major.
- `pg_filenode_relation()` needs the tablespace OID for a non-default tablespace, finds nothing after
  `VACUUM FULL` or `TRUNCATE`, and is executable by PUBLIC (it shows no more than `pg_class`).
- The time budget is checked between relations: `statement_timeout` set inside a running statement does
  not re-arm, so a per-relation time cap is not enforceable in PL/pgSQL. `lock_timeout` is read when a
  lock wait begins, so it is set per check.

## Family

Reads pg_config_risk's `config_risk()` (corruption-level rows) through `pg_extension` lookup,
`to_regprocedure` and the caller's rights; "not installed" when absent. pg_incident_watch's daily check
and first-five-minutes script call `corruption_scope()`. pg_lock_tree's `lock_tree_backend()` (who held
the lock when a check timed out) and a pg_upgrade_ready coverage row are later. Nothing reads
`corruption_scope_history` but this extension.

## Out of 0.1.0

Alerts (0.2.0), reading log files, recording standby results, block-range splitting of very large
tables in the rotation, pg_visibility checks, collation-drift priority, a background worker.

Planned for 0.2.0:

- **Alerts on new damage** on the family alert contract. The payload carries the kind, a count and an
  alert id, never a relation name, because any role that can connect can listen.
- **Who blocked a check**: when a check gives up on its lock timeout, name the session that held the
  lock through pg_lock_tree's `lock_tree_backend()`, where it is installed.
- **Damage the upgrade would copy**: pg_upgrade copies data files as they are, so pg_upgrade_ready can
  read `corruption_scope()` and list damaged or never-verified relations before an upgrade.

## Not established yet

The cost of `verify_heapam` and heapallindexed on a large, disk-bound table (the lab table was in the OS
cache), whether a long heapallindexed check holds back the xmin horizon enough to matter, logical damage
that keeps a valid checksum, and behaviour on managed services.
