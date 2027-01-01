#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_corruption_scope's repository-owned CI steps.
#
# setup: in container mode, make the scratch cluster's databases UTF8 (below); in host mode, copy the 0.1.0 script (previous/) and the update script next to the default
# version script that ci/job.sh copied; the runner and container jobs run make install, which places
# them (DATA in the Makefile).
# checks: the upgrade check (scripts/check-upgrade.sh, scratch databases on the job's server) and the
# damaged-page fixture (test/cluster/run.sh) on every supported major. The fixture makes its own
# scratch cluster with initdb and data checksums, damages one heap page and one index page while that
# cluster is stopped, and never touches the job's server.
set -uo pipefail
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-runner}
cc=${PGREG_CONTAINER:-}
case "$phase" in
setup)
    # The container jobs start a private cluster with `initdb --no-locale`, whose databases are
    # SQL_ASCII, where ICU collations cannot be created; the collation-risk tests and their recorded
    # defect need one. In that throwaway cluster only, recreate the empty template1 and postgres
    # databases as UTF8 with the C locale before the extension is installed (the defect runner creates
    # its scratch databases from template1). Host-mode and runner servers are already UTF8 and are
    # never touched.
    if [ "$mode" = container ]; then
        enc=$(psql -X -tA -d postgres -c "SHOW server_encoding") || exit 1
        if [ "$enc" != UTF8 ]; then
            psql -X -q -v ON_ERROR_STOP=1 -d postgres \
                -c "UPDATE pg_catalog.pg_database SET datistemplate = false WHERE datname = 'template1'" \
                -c "DROP DATABASE template1" \
                -c "CREATE DATABASE template1 TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C' IS_TEMPLATE true" || exit 1
            psql -X -q -v ON_ERROR_STOP=1 -d template1 \
                -c "DROP DATABASE postgres" \
                -c "CREATE DATABASE postgres TEMPLATE template1" || exit 1
            psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" >/dev/null 2>&1 || true
            echo "repo-hooks: recreated the container's template1 and postgres databases as UTF8 (was $enc)"
        fi
    fi
    if [ "$mode" = host ]; then
        extdir="$(docker exec "$cc" pg_config --sharedir)/extension"
        for f in pg_corruption_scope--*.sql previous/pg_corruption_scope--*.sql; do
            [ -f "$f" ] || continue
            docker cp "$f" "$cc:$extdir/${f##*/}" >/dev/null || exit 1
        done
    fi
    ;;
checks)
    fail=0
    if [ "$mode" = host ]; then
        docker exec "$cc" mkdir -p /tmp/pg_corruption_scope-upgrade/scripts >/dev/null
        docker cp scripts/check-upgrade.sh "$cc:/tmp/pg_corruption_scope-upgrade/scripts/" >/dev/null
        docker exec -u postgres -e PGDATABASE=postgres "$cc" \
            sh -c 'cd /tmp/pg_corruption_scope-upgrade && bash scripts/check-upgrade.sh' || fail=1
        docker exec "$cc" rm -rf /tmp/pg_corruption_scope-upgrade >/dev/null 2>&1 || true
    elif [ "$(id -u)" -eq 0 ]; then
        runuser -u postgres -- env PGDATABASE=postgres ./scripts/check-upgrade.sh || fail=1
    else
        ./scripts/check-upgrade.sh || fail=1
    fi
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
