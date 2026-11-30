#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Pass an isolated PostgreSQL pg_config}
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pgis-cluster.XXXXXX")
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR PGPASSWORD PGDATABASE
export PGHOST="$tmp/socket" PGDATABASE=postgres PGSERVICEFILE="$tmp/services.conf"
cleanup() {
    rc=$?
    if ((rc)); then tail -60 "$tmp/server.log" >&2 || true; fi
    "$bin/pg_ctl" -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
mkdir "$PGHOST"
"$bin/initdb" -A trust --no-locale -D "$tmp/data" >/dev/null
cat >>"$tmp/data/postgresql.conf" <<EOF
listen_addresses=''
unix_socket_directories='$PGHOST'
timezone='UTC'
shared_preload_libraries='pg_stat_statements,pg_index_steward'
pg_index_steward.maintenance_window='$(date -u -d '1 hour ago' +%H:%M)-$(date -u -d '1 hour' +%H:%M)'
EOF
if [[ ${PGIS_TEST_CLUSTER_TIMESCALE:-0} == 1 ]]; then
    printf "shared_preload_libraries='timescaledb,pg_stat_statements,pg_index_steward'\ntimescaledb.telemetry_level='off'\n" >>"$tmp/data/postgresql.conf"
fi
"$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -w start >/dev/null
sql() { "$bin/psql" -X -v ON_ERROR_STOP=1 -Atq "$@"; }
same() { [[ $1 == "$2" ]] || { printf 'expected %s, got %s\n' "$2" "$1" >&2; exit 1; }; }
worker() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once "$@"; }
for db in first second third; do
    sql -c "CREATE DATABASE $db"
    printf '[%s]\nhost=%s\ndbname=%s\n' "$db" "$PGHOST" "$db" >>"$PGSERVICEFILE"
    PGDATABASE=$db sql <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward;
CREATE TABLE public.measurement(device int, seq int, payload text);
INSERT INTO public.measurement SELECT i%1500,i,repeat('x',140) FROM generate_series(1,30000) i;
VACUUM ANALYZE public.measurement;
UPDATE index_steward.policy SET min_free_bytes=0;
INSERT INTO index_steward.jobs(action,target,signature,detail) VALUES
('create','public.measurement'::regclass,'round-one',
 '{"schema":"public","table":"measurement","keys":["device"],"samples":[],"index":"pgis_cluster_device"}'),
('create','public.measurement'::regclass,'round-two',
 '{"schema":"public","table":"measurement","keys":["seq"],"samples":[],"index":"pgis_cluster_seq"}');
SQL
done
printf '[alias]\nhost=%s\ndbname=first\n' "$PGHOST" >>"$PGSERVICEFILE"
if worker --cluster --service first --service alias; then exit 1; fi
test ! -e "$tmp/data/.pg-index-steward-cluster.json"
services=(--cluster --service first --service second --service third)
limits=(--cluster-data-reserve-mib 0 --cluster-wal-reserve-mib 0)
pending() { PGDATABASE=$1 sql -c "SELECT count(*) FROM index_steward.jobs WHERE state='queued'"; }
worker "${services[@]}" --observe-only
test ! -e "$tmp/data/.pg-index-steward-cluster.json"
worker "${services[@]}" "${limits[@]}" --cluster-data-reserve-mib 9000000000
grep -q '"reason":"cluster_data_headroom"' "$tmp/server.log"
worker "${services[@]}" "${limits[@]}" --cluster-wal-reserve-mib 9000000000
grep -q '"reason":"cluster_wal_headroom"' "$tmp/server.log"
slot_lsn=$(sql -c "SELECT lsn FROM pg_create_physical_replication_slot('cluster_fixture',true)")
[[ -n $slot_lsn ]]
sql -c "SELECT count(pg_logical_emit_message(false,'cluster-fixture',repeat('q',1048576))) FROM generate_series(1,3)" >/dev/null
worker "${services[@]}" "${limits[@]}" --cluster-retained-wal-mib 1
grep -q '"reason":"cluster_retained_wal"' "$tmp/server.log"
sql -c "SELECT pg_drop_replication_slot('cluster_fixture')"
for db in first second third; do same "$(pending "$db")" 2; done
worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 3
same "$(pending first):$(pending second):$(pending third)" 1:2:2
PGDATABASE=first worker
same "$(pending first)" 1
grep -q '"reason":"cluster_scheduler_required"' "$tmp/server.log"
worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 3
same "$(pending first):$(pending second):$(pending third)" 1:1:2
worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 3
same "$(pending first):$(pending second):$(pending third)" 1:1:1
worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 3
same "$(pending first):$(pending second):$(pending third)" 1:1:1
grep -q '"reason":"cluster_daily_ddl_limit"' "$tmp/server.log"
worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 6 --cluster-steps 3
same "$(pending first):$(pending second):$(pending third)" 0:0:0
for db in first second third; do
    same "$(PGDATABASE=$db sql -c "SELECT count(*) FROM index_steward.jobs WHERE state='done' AND attempts=1")" 2
done
printf 'Three-database rotation, aggregate DDL limit and resource recovery passed\n'
if [[ ${PGIS_TEST_CLUSTER_TIMESCALE:-0} == 1 ]]; then
    PGDATABASE=third sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE TABLE public.measurement_ts(ts timestamptz NOT NULL, device int NOT NULL);
SELECT create_hypertable('public.measurement_ts','ts',chunk_time_interval=>interval '1 day');
INSERT INTO public.measurement_ts SELECT '2025-01-01 UTC'::timestamptz + i * interval '1 day',i FROM generate_series(1,16) i;
SELECT index_steward.queue_timescale_index('public.measurement_ts',ARRAY['device']::name[]);
UPDATE index_steward.jobs SET reserved_stage='build',reserved_at=now(),reserved_seconds=30
WHERE detail @> '{"timescale":true}' AND state='queued';
SQL
    PGDATABASE=first sql <<'SQL'
INSERT INTO index_steward.jobs(action,target,signature,detail)
VALUES ('create','public.measurement'::regclass,'contending',
 '{"schema":"public","table":"measurement","keys":["seq","device"],"samples":[],"index":"pgis_cluster_competing"}');
SQL
    worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 8
    same "$(PGDATABASE=third sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE detail @> '{\"timescale\":true}' AND action='create'")" done:16
    same "$(pending first)" 1
    PGDATABASE=third sql <<'SQL'
SELECT index_steward.queue_timescale_index('public.measurement_ts',ARRAY['device','ts']::name[]);
UPDATE index_steward.jobs SET reserved_stage='build',reserved_at=now(),reserved_seconds=30
WHERE detail @> '{"timescale":true}' AND state='queued';
SQL
    worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 9
    same "$(pending first)" 0
    same "$(pending third)" 1
    worker "${services[@]}" "${limits[@]}" --cluster-daily-limit 9
    same "$(pending third)" 0
    printf 'Fitting reservations and ordinary jobs shared the DDL slots after worker restart\n'
fi
