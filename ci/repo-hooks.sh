#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_corruption_scope's repository-owned CI steps.
#
# checks: the damaged-page fixture (test/cluster/run.sh) on every supported major. It makes its own
# scratch cluster with initdb and data checksums, damages one heap page and one index page while that
# cluster is stopped, and never touches the job's server.
set -uo pipefail
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-runner}
cc=${PGREG_CONTAINER:-}
case "$phase" in
setup) : ;;
checks)
    fail=0
    if [ "$mode" = host ]; then
        major=$(docker exec "$cc" pg_config --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
    else
        major=$(pg_config --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
    fi
    case "$major" in
        14|15|16|17|18|19)
            if [ "$mode" = host ]; then
                docker cp test/cluster "$cc:/tmp/pg_corruption_scope-cluster" >/dev/null
                docker exec "$cc" chown -R postgres /tmp/pg_corruption_scope-cluster
                docker exec -u postgres "$cc" /tmp/pg_corruption_scope-cluster/run.sh "$major" || fail=1
                docker exec "$cc" rm -rf /tmp/pg_corruption_scope-cluster >/dev/null 2>&1 || true
            elif [ "$(id -u)" -eq 0 ]; then
                runuser -u postgres -- ./test/cluster/run.sh "$major" || fail=1
            else
                ./test/cluster/run.sh "$major" || fail=1
            fi
            ;;
        *)
            echo "repo-hooks: the damaged-page fixture has no branch for PG ${major:-unknown}"
            ;;
    esac
    exit "$fail"
    ;;
*) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac
