#!/usr/bin/env bash
# test/cluster/run.sh <major>: the damaged-page fixture.
#
# Creates one short-lived cluster with data checksums in a private directory with its own unix
# socket, overwrites part of one heap page and one index page while the server is stopped, starts it
# again, and runs damage.sql against it. Removes exactly what it created: no containers, no shared
# cluster, no prune. Run as postgres, after the release files are installed in the server's
# extension directory (the job copies them before calling ci/repo-hooks.sh).
set -euo pipefail

major=${1:?usage: run.sh <postgres major>}
case "$major" in
    ''|*[!0-9]*) echo "run.sh: the major must be numeric: $major" >&2; exit 2 ;;
esac
[ "$(id -u)" -ne 0 ] || { echo "run.sh: run as postgres, not root" >&2; exit 2; }

bindir=$(pg_config --bindir)
for tool in initdb pg_ctl psql; do
    [ -x "$bindir/$tool" ] || { echo "run.sh: $bindir/$tool is missing" >&2; exit 2; }
done
dir=$(cd "$(dirname "$0")" && pwd)

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pg_corruption_scope-fixture-${major}.XXXXXX")
cleanup() {
    if [ -f "$WORK/data/postmaster.pid" ]; then
        "$bindir/pg_ctl" -D "$WORK/data" -m immediate -w -t 30 stop >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$WORK/socket"
"$bindir/initdb" -D "$WORK/data" -A trust --no-locale -U postgres -k >/dev/null
cat >> "$WORK/data/postgresql.conf" <<CONF
listen_addresses = ''
unix_socket_directories = '$WORK/socket'
shared_buffers = 16MB
CONF

start() {
    "$bindir/pg_ctl" -D "$WORK/data" -l "$WORK/server.log" -w -t 60 start >/dev/null || {
        echo "run.sh: the scratch server did not start; log follows" >&2
        cat "$WORK/server.log" >&2 2>/dev/null || true
        return 1
    }
}
q() { PGHOST="$WORK/socket" PGUSER=postgres PGDATABASE=postgres "$bindir/psql" -X -v ON_ERROR_STOP=1 "$@"; }

start
q -q <<'SQL'
CREATE EXTENSION pgtap;
CREATE EXTENSION amcheck;
CREATE EXTENSION pg_corruption_scope;
CREATE TABLE cs_small (id int PRIMARY KEY, v text);
INSERT INTO cs_small SELECT g, md5(g::text) FROM generate_series(1, 20000) g;
CREATE INDEX cs_small_v ON cs_small (v);
VACUUM ANALYZE cs_small;
CHECKPOINT;
SQL
db=$(q -tAc "SELECT oid FROM pg_database WHERE datname = current_database()")
heap_fn=$(q -tAc "SELECT pg_relation_filenode('cs_small')")
heap=$(q -tAc "SELECT pg_relation_filepath('cs_small')")
idx=$(q -tAc "SELECT pg_relation_filepath('cs_small_v')")
"$bindir/pg_ctl" -D "$WORK/data" -m fast -w -t 60 stop >/dev/null

# 64 bytes in the middle of heap block 5 and index block 3: the checksum no longer matches.
garbage='CORRUPTCORRUPTCORRUPTCORRUPTCORRUPTCORRUPTCORRUPTCORRUPTCORRUPT!!'
printf '%s' "$garbage" | dd of="$WORK/data/$heap" bs=1 seek=$((5 * 8192 + 4000)) conv=notrunc status=none
printf '%s' "$garbage" | dd of="$WORK/data/$idx" bs=1 seek=$((3 * 8192 + 4000)) conv=notrunc status=none

start
set +e
out=$(q -v db="$db" -v heap_fn="$heap_fn" -f "$dir/damage.sql" 2>&1)
rc=$?
set -e
printf '%s\n' "$out"
fail=0
[ "$rc" -eq 0 ] || { echo "FAIL  damage.sql exited non-zero" >&2; fail=1; }
case "$out" in
    *"not ok"*|*"Looks like you planned"*|*"Bad plan"*) echo "FAIL  damage.sql failed an assertion" >&2; fail=1 ;;
esac
exit "$fail"
