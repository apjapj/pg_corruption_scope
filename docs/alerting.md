# pg_corruption_scope alerts

pg_corruption_scope 0.2.0 sends family alerts on the `corruption_scope` channel, in the shared format
every tool of the family uses (five required keys, `level` and `previous_level`, one `alerting` and
one `cleared` per incident).

```sql
CALL corruption_scope_run();                  -- the nightly check, as before
SELECT corruption_scope_notify();             -- then the alerts, on the primary
SELECT corruption_scope_notify_resolved();
```

Run the alert pair after the nightly run, and more often if you want failed page reads reported
sooner: the checksum alert reads `pg_stat_database` directly and costs nothing. Neither function runs
a check. On a standby both refuse with an error.

## What alerts

| `alert` | Starts when | Escalates | Subject | Clears when |
|---|---|---|---|---|
| `checksum failures` | a database (or the shared objects) has a failed page read within the window, 7 days by default | each time its failure counter is at least double the count at the last notification: 1, 2, 4, 8 ... | `checksum failures in database <name>` or `checksum failures in the shared objects` | no failed read for the window, or the counter was reset |
| `relation damaged` | the latest recorded check of a relation found damage | binary | `damage in relation <oid>` | a later recorded check finds nothing, or the relation is gone |

A failed page read names no relation, so the checksum alert is per database. The server log line
("invalid page in block N of relation base/D/F") gives the numbers for `corruption_scope_locate()`,
and `corruption_scope_check()` on that relation records the damage, which then raises the relation
alert. The counter counts reads, not pages: one damaged page read ten times counts ten, which is why
the rungs double.

## What does not alert, and why

- **A check that could not run.** A lock timeout or a missing grant neither raises nor clears.
- **An index at risk from a collation change.** It is not damage until a check shows it;
  `corruption_scope()` reports it as `at risk` and the nightly order checks it first.
- **Checksums off.** Nothing is counted; `corruption_scope()` says so.

## Payloads

Key set and order as shipped; values illustrative. No row data, file path, query text or amcheck
message is sent, and a relation is named by its OID only: any role that can connect to the database
can `LISTEN`, so the payload carries the kind, a count and the OID, as the design note decided.
`SELECT <relid>::regclass` names it for a role allowed to see it, and the history holds the details.

```json
{"tool":"pg_corruption_scope","channel":"corruption_scope","event":"alerting","subject":"damage in relation 16502",
 "sampled_at":"2027-01-04T02:31:10.004+00:00","level":1,"previous_level":null,"alert":"relation damaged",
 "object":"16502","checksum_failures":null,"last_failure":null,"relid":16502,
 "relkind":"i","finding":"index does not match its table","check_used":"bt_index_check","blocks_count":0,
 "first_block":null,"checked_at":"2027-01-04T02:14:51.778+00:00"}
```

```json
{"tool":"pg_corruption_scope","channel":"corruption_scope","event":"cleared","subject":"checksum failures in database shop",
 "sampled_at":"2027-01-11T02:31:09.581+00:00","level":2,"alert":"checksum failures","object":"shop",
 "peak_value":3,"first_seen":"2027-01-04T02:31:10.004+00:00","reason":"no failed page read for 7 days"}
```

`finding` is one of `page failed verification when read`, `index does not match its table`,
`index corrupt`, `table check reported problems` or `damage recorded`. `checksum_failures` and
`last_failure` are set on checksum alerts; `relid` to `checked_at` on relation alerts; the others
are null. `peak_value` on `cleared` is the highest failure count seen, null for a relation.
