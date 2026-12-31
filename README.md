# pg_corruption_scope

**What is damaged, and how far does it go?**

![Terminal output of pg_corruption_scope on PostgreSQL 18: after a checksum failure in the log, amcheck finds block 5 of public.orders damaged and nothing in its indexes or TOAST table, and the next step says nothing was changed.](https://github.com/apjapj/pg_incident_watch/raw/main/images/pg_corruption_scope.png)

A checksum failure or an `invalid page` error tells you that something is broken. PostgreSQL counts
the failed reads per database, and the server log names one file and one block, but nothing says
which tables and indexes are affected, which of them were ever verified, or when.
`pg_corruption_scope` answers that from inside the database, with the caller's rights:

- each object in scope is marked **damaged**, **nothing found** (a named check ran to the end and
  raised nothing) or **not established** (not checked, no check exists, or the check could not run),
  always with the reason;
- it keeps a history of what was checked, when and how, so "when was this index last verified?" has
  an answer;
- a nightly procedure checks a slice of the database within a byte and time budget, oldest first.

It reports only. It never repairs, reindexes, zeroes pages or calls a repair tool, and no result
ever says a relation is healthy: amcheck can show damage, never prove its absence.

## What it does

| Function | What it answers | Runs amcheck? |
| --- | --- | --- |
| `corruption_scope(window_days)` | checksum failures per database, settings that hide damage, recorded damage, verification coverage, indexes at risk from a collation version change | no |
| `corruption_scope_check(target, ...)` | checks a table with its TOAST table and indexes, an index with its table, or a partitioned table through its leaves; records each result | yes |
| `corruption_scope_locate(database, tablespace, filenode, fork, block)` | which relation the numbers from a log line point at; stores nothing | no |
| `CALL corruption_scope_run(budget_bytes, budget_seconds, ...)` | the nightly rotation: damaged relations first, then indexes at risk from a collation change, then never checked, then oldest | yes |
| `corruption_scope_collation_risk()` | (0.2.0) after an operating system or ICU upgrade: the indexes whose collation version changed, with the check, the rebuild and the refresh to run | no |
| `corruption_scope_notify()`, `corruption_scope_notify_resolved()` | (0.2.0) family alerts on the `corruption_scope` channel: new failed page reads per database, and newly recorded damage ([docs/alerting.md](docs/alerting.md)) | no |
| `corruption_scope_queue()` | the order the next run would use | no |
| `corruption_scope_prune(older_than)` | removes history older than 90 days by default | no |

The checks are amcheck's: `verify_heapam` for tables, TOAST tables, materialized views and sequences
(sequences from PostgreSQL 15), `bt_index_check` for B-tree indexes (`bt_index_parent_check` only when
asked for by name, because it blocks writes), and `gin_index_check` on PostgreSQL 18 and later. GiST,
SP-GiST, BRIN and hash indexes have no amcheck check and are reported as not established.

An index that no longer matches its table while every page reads cleanly (a collation change, a
function marked IMMUTABLE that is not) is reported as damaged with that reason, not as a page that
failed when read; `heapallindexed => true` is the check that finds it.

## Quick start

```sql
CREATE EXTENSION amcheck;
CREATE EXTENSION pg_corruption_scope;

-- The summary: no check is run.
SELECT * FROM corruption_scope();

-- A log line said: invalid page in block 5 of relation "base/16384/16413"
SELECT * FROM corruption_scope_locate(16384, 0, 16413, 'main', 5);

-- Check that table and everything in its scope.
SELECT object, check_used, state, blocks, detail FROM corruption_scope_check('public.orders');
```

From cron, at a quiet hour, as a role with the amcheck grants (see INSTALL.md):

```
30 2 * * *  psql service=corruption_check -c "CALL corruption_scope_run(budget_bytes => 50000000000, budget_seconds => 3600)"
```

## What it cannot know

- **Pages in shared buffers** are checked as they are in memory, not on disk.
- **Relations with no check**: GiST, SP-GiST, BRIN and hash indexes, and GIN before PostgreSQL 18.
- **Other databases**: it checks only the database it is installed in, though it reads every
  database's checksum counter.
- **Standbys and backups**: a check on a standby returns rows but records nothing.
- **Where a checksum failure was**: the counter has no relation or block. The server log has both;
  copy the numbers into `corruption_scope_locate()`.
- **Pages nobody has read**: a zero counter means no failed read since the last statistics reset.

## PostgreSQL versions

PostgreSQL 14 to 19. Each check that a major lacks is reported as not established with the version it
needs.

## Install

See [INSTALL.md](INSTALL.md).

<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->
## The family

pg_corruption_scope is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one question and installs on its own. Any combination can share a database. The family at the time of this release:

| Extension | Question it answers |
|---|---|
| [pg_lock_tree](https://github.com/apjapj/pg_lock_tree) | What is stuck right now? |
| [pg_bloat_cause](https://github.com/apjapj/pg_bloat_cause) | What is keeping dead rows from being cleaned up? |
| [pg_limit_runway](https://github.com/apjapj/pg_limit_runway) | Which hard limit will we hit next, and when? |
| [pg_migration_guard](https://github.com/apjapj/pg_migration_guard) | Will this change lock production? |
| [pg_config_risk](https://github.com/apjapj/pg_config_risk) | Which setting is putting my data at risk? |
| [pg_query_regress](https://github.com/apjapj/pg_query_regress) | What got slower since yesterday? |
| [pg_index_waste](https://github.com/apjapj/pg_index_waste) | Which indexes cost more than they give? |
| [pg_slow_cause](https://github.com/apjapj/pg_slow_cause) | What in this plan is making the query slow? |
| [pg_wal_pressure](https://github.com/apjapj/pg_wal_pressure) | Why is WAL piling up? |
| [pg_lag_cause](https://github.com/apjapj/pg_lag_cause) | Why is the standby behind? |
| [pg_upgrade_ready](https://github.com/apjapj/pg_upgrade_ready) | What will break when I upgrade? |
| [pg_privilege_drift](https://github.com/apjapj/pg_privilege_drift) | Who can do more than they should? |
| [pg_connection_cause](https://github.com/apjapj/pg_connection_cause) | Who is using all the connections? |
| **pg_corruption_scope** (this extension) | What is damaged, and how far does it go? |

The current list, the shared alert format and the reference listener are in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). That repository also has the script that installs the extensions together in one database and runs their tests.
<!-- END family section -->

## Development

`make lint` runs the database-free checks. `ci/job.sh <major>` runs the suite in a throwaway
container, including the damaged-page fixture in `test/cluster/`, which corrupts two pages of a
scratch cluster it creates for that purpose. `make defects PG=<major>` re-applies each recorded defect
and requires its test to fail.
