# defects: re-injecting the bugs the tests already catch

Each pair here is one defect: `<id>.patch` puts a bug back into `pg_corruption_scope--0.1.0.sql`,
and `<id>.meta` names the test that must fail while the patch is applied. `scripts/check-defects.sh`
runs the named test on the pristine tree (the control, which must pass) and on the patched tree
(which must fail), then reports how many recorded defects are still caught.

```
make defects PG=14
make defects PG=19
```

| id | test | what it puts back |
|---|---|---|
| `classify-quoted-path` | `test/01_classify.sql` | the block number is lost when PostgreSQL 18 quotes the relation path |
| `locate-any-database` | `test/01_locate.sql` | a file number from another database is mapped in this one |
| `checksums-off-counted-clean` | `test/01_summary.sql` | with checksums off, a NULL counter reads as nothing found |
| `invalid-index-checked` | `test/01_check.sql` | an invalid index goes to amcheck instead of being refused with a reason |
| `lock-timeout-not-restored` | `test/02_lock.sql` | the lock_timeout a check sets leaks into the caller's transaction |
| `run-unqualified-clock` | `test/02_lookalike.sql` | the nightly procedure calls `clock_timestamp()` without a schema, so a planted look-alike runs (CS-5) |
| `run-bare-record` | `test/02_lookalike.sql` | the nightly procedure declares a bare `record`, so a temporary type of that name takes its place |

The damaged-page fixture (`test/cluster/`) needs a stopped scratch cluster, so it runs from
`ci/repo-hooks.sh`, not from this runner.
