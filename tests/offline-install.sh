#!/usr/bin/env bash
set -euo pipefail
archive=${1:?Pass a verified release archive}
cfg=${2:?Pass the isolated PostgreSQL pg_config}
owner=${3:?Pass the non-root PostgreSQL OS user}
baseline_archive=${4:-}
unset PGHOST PGHOSTADDR PGPORT PGUSER PGDATABASE PGSERVICE PGSERVICEFILE PGOPTIONS PGPASSFILE
bin=$("$cfg" --bindir)
tmp=$(mktemp -d /tmp/pgis-offline.XXXXXX)
as_pg=(runuser -u "$owner" --)
cleanup() {
    "${as_pg[@]}" "$bin/pg_ctl" -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
chown "$owner" "$tmp"
"${as_pg[@]}" "$bin/initdb" -A trust --no-locale -D "$tmp/data" >/dev/null
"${as_pg[@]}" mkdir "$tmp/socket"
printf "listen_addresses=''\nunix_socket_directories='%s/socket'\n" "$tmp" >>"$tmp/data/postgresql.conf"
mkdir "$tmp/bundle"
tar -xzf "$archive" --strip-components=1 -C "$tmp/bundle"
expected=$(sed -nE "s/^default_version = '([^']+)'$/\1/p" "$tmp/bundle/pg_index_steward.control")
start() { "${as_pg[@]}" "$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -w start >/dev/null; }
dbsql() {
    local db=$1
    shift
    "${as_pg[@]}" "$bin/psql" -X -Atq -v ON_ERROR_STOP=1 -h "$tmp/socket" -d "$db" "$@"
}
sql() { dbsql postgres "$@"; }
if [[ -n $baseline_archive ]]; then
    mkdir "$tmp/baseline"
    tar -xzf "$baseline_archive" --strip-components=1 -C "$tmp/baseline"
    baseline=$(sed -nE "s/^default_version = '([^']+)'$/\1/p" "$tmp/baseline/pg_index_steward.control")
    [[ $baseline == 3.40.0 || $baseline == 4.0.0 ]]
    bash "$tmp/baseline/install.sh" --pg-config "$cfg" --data-dir "$tmp/data" --pg-user "$owner" --no-service
    start
    sql -c 'CREATE DATABASE upgrade_fixture'
    dbsql upgrade_fixture <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward;
UPDATE index_steward.policy SET timescale_discovery='execute', rollout_percent=65;
CREATE TABLE public.events(ts timestamptz, device int);
CREATE INDEX events_ts ON public.events(ts);
INSERT INTO index_steward.jobs(action,target,signature,detail,state,reason,next_attempt_at)
VALUES ('create','public.events'::regclass,'offline-fixture','{"timescale":true}',
        'queued','replication_lag','2030-01-01 00:00+00');
SQL
    if [[ $baseline == 4.0.0 ]]; then
        dbsql upgrade_fixture <<'SQL'
CREATE TABLE public.pending_index(device int, payload text);
INSERT INTO public.pending_index SELECT i,repeat('p',200) FROM generate_series(1,20000) i;
ANALYZE public.pending_index;
INSERT INTO index_steward.jobs(action,target,signature,detail)
VALUES ('create','public.pending_index'::regclass,'offline-runner',
    '{"schema":"public","table":"pending_index","keys":["device"],"index":"pgis_offline_pending","samples":[]}');
SQL
    fi
    test "$(dbsql upgrade_fixture -c "SELECT extversion FROM pg_extension WHERE extname='pg_index_steward'")" = "$baseline"
    "${as_pg[@]}" "$bin/pg_ctl" -D "$tmp/data" -m fast -w stop >/dev/null
fi
for _ in 1 2; do
    bash "$tmp/bundle/install.sh" --pg-config "$cfg" --data-dir "$tmp/data" --pg-user "$owner" --no-service
done
test "$(grep -c '^# BEGIN PG INDEX STEWARD$' "$tmp/data/postgresql.conf")" -eq 1
start
sql -c 'CREATE EXTENSION pg_stat_statements; CREATE EXTENSION pg_index_steward;'
test "$(sql -c "SELECT extversion FROM pg_extension WHERE extname='pg_index_steward'")" = "$expected"
test "$(sql -c "SELECT auto_create||','||maintenance_window||','||auto_drop_existing||','||auto_drop_managed
    FROM index_steward.settings()")" = 'true,23:00-06:00,false,true'
if [[ -n $baseline_archive ]]; then
    dbsql upgrade_fixture -c 'ALTER EXTENSION pg_index_steward UPDATE'
    test "$(dbsql upgrade_fixture -c "SELECT extversion FROM pg_extension WHERE extname='pg_index_steward'")" = "$expected"
    test "$(dbsql upgrade_fixture -c "SELECT state||':'||reason FROM index_steward.jobs WHERE signature='offline-fixture'
        AND id=1 AND next_attempt_at='2030-01-01 00:00+00'::timestamptz")" = 'queued:replication_lag'
    test "$(dbsql upgrade_fixture -c "SELECT rollout_percent FROM index_steward.policy WHERE timescale_discovery='execute'")" = 65
    test "$(dbsql upgrade_fixture -c "SELECT indisvalid FROM pg_index WHERE indexrelid='public.events_ts'::regclass")" = t
    test "$(dbsql upgrade_fixture -c 'SELECT count(*) FROM index_steward.hypercore_compatibility')" = 3
    "$bin/pg-index-steward" --version | grep -Fx "PG Index Steward $expected"
    if [[ $baseline == 4.0.0 ]]; then
        test "$(dbsql upgrade_fixture -c "SELECT state FROM index_steward.jobs WHERE signature='offline-runner'")" = queued
        dbsql upgrade_fixture -c 'UPDATE index_steward.policy SET rollout_percent=100,min_free_bytes=0'
        dbsql upgrade_fixture -c "ALTER DATABASE upgrade_fixture SET timezone TO 'UTC'"
        window="$(date -u -d '1 hour ago' +%H:%M)-$(date -u -d '1 hour' +%H:%M)"
        # The window is a PGC_SIGHUP setting and must be loaded by the server.
        sql -c "ALTER SYSTEM SET pg_index_steward.maintenance_window TO '$window'"
        sql -c 'SELECT pg_reload_conf()' >/dev/null
        for _ in {1..20}; do
            [[ $(sql -c 'SHOW pg_index_steward.maintenance_window') == "$window" ]] && break
            sleep 0.25
        done
        test "$(sql -c 'SHOW pg_index_steward.maintenance_window')" = "$window"
        "${as_pg[@]}" "$bin/pg-index-steward" --once --libpq "$("$cfg" --libdir)/libpq.so.5" \
            --conninfo "host=$tmp/socket dbname=upgrade_fixture"
        test "$(dbsql upgrade_fixture -c "SELECT state FROM index_steward.jobs WHERE signature='offline-runner'")" = done
        test "$(dbsql upgrade_fixture -c "SELECT indisvalid FROM pg_index WHERE indexrelid='public.pgis_offline_pending'::regclass")" = t
    fi
    printf 'Upgraded the installed offline bundle from %s to %s\n' "$baseline" "$expected"
elif [[ $expected == 3.40.0 ]]; then
    sql -c 'CREATE DATABASE upgrade_fixture'
    dbsql upgrade_fixture <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward VERSION '3.30.0';
UPDATE index_steward.policy SET timescale_discovery='execute';
CREATE TABLE public.events(ts timestamptz);
INSERT INTO index_steward.jobs(action,target,signature,detail,reason)
VALUES ('create','public.events'::regclass,'offline-fixture','{"timescale":true}','replication_lag');
ALTER EXTENSION pg_index_steward UPDATE TO '3.40.0';
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM index_steward.jobs WHERE signature='offline-fixture'
                    AND state='queued' AND reason='replication_lag') OR
       NOT EXISTS (SELECT FROM index_steward.policy WHERE timescale_discovery='execute' AND NOT auto_covering_indexes)
    THEN RAISE EXCEPTION 'Offline upgrade did not preserve the queue and policy'; END IF;
END $$;
SQL
fi
printf 'Offline bundle %s installed and started on %s\n' "$expected" "$(uname -m)"
