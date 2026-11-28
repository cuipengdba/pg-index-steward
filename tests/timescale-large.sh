#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Path to an isolated PostgreSQL pg_config}
size=${2:-smoke}
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pgis-large.XXXXXX")
cleanup() {
    rc=$?
    if ((rc)); then tail -60 "$tmp/server.log" >&2 || true; fi
    "$bin/pg_ctl" -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR
mkdir "$tmp/socket"
export PGHOST="$tmp/socket" PGDATABASE=postgres
"$bin/initdb" -A trust --no-locale -D "$tmp/data" >/dev/null
short="$(date -u -d '1 hour ago' +%H:%M)-$(date -u -d '2 minutes' +%H:%M)"
long="$(date -u -d '1 hour ago' +%H:%M)-$(date -u -d '2 hours' +%H:%M)"
cat >> "$tmp/data/postgresql.conf" <<EOF
listen_addresses=''
unix_socket_directories='$PGHOST'
timezone='UTC'
shared_preload_libraries='timescaledb,pg_stat_statements,pg_index_steward'
max_wal_size='4GB'
timescaledb.telemetry_level='off'
pg_index_steward.maintenance_window='$long'
EOF
"$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -w start >/dev/null
sql() { "$bin/psql" -X -v ON_ERROR_STOP=1 -Atq "$@"; }
worker() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once; }
same() { [[ $1 == "$2" ]] || { printf 'expected %s, got %s\n' "$2" "$1" >&2; exit 1; }; }
window() {
    sql -c "ALTER SYSTEM SET pg_index_steward.maintenance_window='$1'"
    sql -c "SELECT pg_reload_conf()" >/dev/null
    for _ in {1..20}; do
        [[ $(sql -c "SHOW pg_index_steward.maintenance_window") == "$1" ]] && return
        sleep .25
    done
    return 1
}
rows_per_chunk=64
rate=1
if [[ $size == full ]]; then rows_per_chunk=50000; rate=16; fi
sql -v n="$rows_per_chunk" -v rate="$rate" <<'SQL'
CREATE EXTENSION timescaledb;
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward;
CREATE TABLE public.large_events(ts timestamptz NOT NULL, device int NOT NULL, payload text);
ALTER TABLE public.large_events ALTER COLUMN payload SET STORAGE PLAIN;
SELECT create_hypertable('public.large_events','ts',chunk_time_interval=>interval '1 day');
INSERT INTO public.large_events
SELECT '2025-01-01 UTC'::timestamptz + d*interval '1 day' + i*interval '1 second',
       i%1024, repeat(md5((i+d)::text),57)
FROM generate_series(0,127) d CROSS JOIN generate_series(1,:n) i;
CREATE TABLE public.small_events(ts timestamptz NOT NULL, device int NOT NULL, reading int);
SELECT create_hypertable('public.small_events','ts');
INSERT INTO public.small_events VALUES ('2025-01-01',1,1);
UPDATE index_steward.policy SET min_free_bytes=0,timescale_build_mib_per_second=:rate;
SQL
if [[ ${PGIS_TEST_PG19_CANDIDATE:-0} == 1 ]]; then
    sql -c "INSERT INTO index_steward.timescale_compatibility
        SELECT 19,extversion,'definition',false FROM pg_extension WHERE extname='timescaledb' ON CONFLICT DO NOTHING"
fi
if [[ $size == full ]]; then
    same "$(sql -c "SELECT sum(pg_relation_size(c))>=10::bigint*1024*1024*1024 AND count(*)=128 FROM show_chunks('public.large_events') c")" t
fi
sql -c "SELECT sum(pg_relation_size(c)) AS heap_bytes,count(*) AS chunks FROM show_chunks('public.large_events') c"
short="$(date -u -d '1 hour ago' +%H:%M)-$(date -u -d '2 minutes' +%H:%M)"
window "$short"
job=$(sql -c "SELECT index_steward.queue_timescale_index('public.large_events',ARRAY['device']::name[])")
# The smoke fixture exercises the scheduler with an explicit persisted budget.
if [[ $size != full ]]; then sql -c "UPDATE index_steward.jobs SET required_seconds=180 WHERE id=$job"; fi
small=$(sql -c "SELECT index_steward.queue_timescale_index('public.small_events',ARRAY['device']::name[])")
worker
same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$job")" queued:window_capacity
same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$small")" done
window "$long"
small=$(sql -c "SELECT index_steward.queue_timescale_index('public.small_events',ARRAY['reading']::name[])")
worker
same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$job")" done:128
worker
same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$small")" done
same "$(sql -c "SELECT count(*) FROM public.large_events")" "$((128*rows_per_chunk))"
interrupted=$(sql -c "SELECT index_steward.queue_timescale_index('public.large_events',ARRAY['ts','device']::name[])")
chunk=$(sql -c "SELECT show_chunks('public.large_events') LIMIT 1")
coproc locker { sql; }
lock_pid=$locker_PID
exec {lock_input}>&"${locker[1]}" {lock_output}<&"${locker[0]}"
printf '%s\n' 'BEGIN;' "LOCK $chunk IN SHARE UPDATE EXCLUSIVE MODE;" "SELECT 'locked';" >&"$lock_input"
read -r -t 10 -u "$lock_output" locked
same "$locked" locked
worker >"$tmp/interrupted-worker.log" 2>&1 &
worker_pid=$!
victims="SELECT pid FROM pg_stat_activity WHERE application_name='pg-index-steward' AND query LIKE 'CREATE INDEX %' AND wait_event_type='Lock'"
victim=''
for _ in {1..300}; do
    victim=$(sql -c "$victims")
    [[ -z $victim ]] || break
    sleep .1
done
[[ $victim =~ ^[0-9]+$ ]]
same "$(sql -c "SELECT pg_terminate_backend($victim)")" t
wait "$worker_pid" || true
same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$interrupted")" running
printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_input"
wait "$lock_pid"
worker
worker
same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$interrupted")" done:128
same "$(sql -c "SELECT indisvalid FROM pg_index i JOIN index_steward.jobs j ON i.indexrelid=(j.detail->'owned_index'->>'oid')::oid WHERE j.id=$job")" t
grep -q 'recovery_queued' "$tmp/server.log"
printf 'Verified reserved-window scheduling and final coverage with fixture %s\n' "$size"
