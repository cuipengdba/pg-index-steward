#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Path to an isolated PostgreSQL pg_config}
size=${2:-smoke}
python3 - "$root/bin/pg-index-steward" <<'PY'
import runpy
import sys

retry = runpy.run_path(sys.argv[1])['timescale_retry_budget']
assert retry(3600, 14405) == (7205, False)
assert retry(10000, 14405) == (14405, False)
assert retry(14400, 14405) == (14406, True)
assert retry(43200, 43205) == (43205, True)
PY
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pgis-large.XXXXXX")
cleanup() {
    rc=$?
    if ((rc)); then
        grep 'PG Index Steward' "$tmp/server.log" | tail -40 >&2 || true
        sql -c "SELECT id,state,reason,message,detail->'build_estimate' FROM index_steward.jobs ORDER BY id" >&2 || true
        tail -30 "$tmp/server.log" >&2 || true
    fi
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
UPDATE index_steward.policy SET min_free_bytes=0,timescale_build_mib_per_second=:rate,daily_limit=40;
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
has_stage=$(sql -c "SELECT EXISTS(SELECT FROM pg_attribute WHERE attrelid='index_steward.jobs'::regclass AND attname='reserved_stage')")
if [[ $has_stage == t ]]; then
    same "$(sql -c "SELECT reserved_stage||':'||(reserved_seconds>=180) FROM index_steward.jobs WHERE id=$job")" build:true
fi
same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$small")" done
window "$long"
small=$(sql -c "SELECT index_steward.queue_timescale_index('public.small_events',ARRAY['reading']::name[])")
worker
same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$job")" done:128
worker
same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$small")" done
same "$(sql -c "SELECT count(*) FROM public.large_events")" "$((128*rows_per_chunk))"
interrupt_at() {
    local position=$1 keys=$2 method=$3 restart=$4 interrupted chunk lock_pid lock_input lock_output
    local worker_pid victims victim index found expected state retry deadline
    interrupted=$(sql -c "SELECT index_steward.queue_timescale_index('public.large_events',$keys,'$method')")
    chunk=$(sql -c "SELECT c FROM show_chunks('public.large_events') c ORDER BY c::oid OFFSET $position LIMIT 1")
    coproc locker { sql; }
    lock_pid=$locker_PID
    exec {lock_input}>&"${locker[1]}" {lock_output}<&"${locker[0]}"
    printf '%s\n' 'BEGIN;' "LOCK $chunk IN SHARE UPDATE EXCLUSIVE MODE;" "SELECT 'locked';" >&"$lock_input"
    read -r -t 10 -u "$lock_output" locked
    same "$locked" locked
    # Give the fixture time to observe the backend before terminating it even
    # when the test host is busy. Production workers retain their lock timeout.
    python3 - "$root/bin/pg-index-steward" "$lib/libpq.so.5" >"$tmp/interrupted-worker.log" 2>&1 <<'PY' &
import runpy
import sys

steward = runpy.run_path(sys.argv[1])
db = steward['Database'](sys.argv[2], '')
try:
    db.execute("SET lock_timeout='60s'")
    steward['run_cycle'](db, steward['settings'](db), True)
finally:
    db.close()
PY
    worker_pid=$!
    victims="SELECT pid FROM pg_stat_activity WHERE application_name='pg-index-steward' AND query LIKE 'CREATE INDEX %' AND wait_event_type='Lock'"
    victim=''
    for _ in {1..300}; do
    victim=$(sql -c "$victims")
    [[ -z $victim ]] || break
    sleep .1
    done
    [[ $victim =~ ^[0-9]+$ ]]
    if [[ $(sql -c "SELECT to_regprocedure('index_steward.timescale_job_progress(bigint)') IS NOT NULL") == t ]]; then
        same "$(sql -c "SELECT state||':'||wait_event_type||':'||committed_chunks||':'||coverage_source
            FROM index_steward.timescale_job_progress($interrupted)")" "running:Lock:$position:live_catalog"
    fi
    if [[ $(sql -c "SELECT col_description('index_steward.jobs'::regclass,attnum) LIKE 'Matched together%' FROM pg_attribute WHERE attrelid='index_steward.jobs'::regclass AND attname='execution_backend_start'") == t ]]; then
        python3 - "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$interrupted" <<'PY'
import runpy
import sys

steward = runpy.run_path(sys.argv[1])
db = steward['Database'](sys.argv[2], '')
try:
    steward['recover_jobs'](db, db.one('SELECT * FROM index_steward.policy'))
    assert db.one(f'SELECT state FROM index_steward.jobs WHERE id={int(sys.argv[3])}')['state'] == 'running'
finally:
    db.close()
PY
        grep -q '"event":"recovery_waiting".*"reason":"build_backend_active"' "$tmp/server.log"
    fi
    same "$(sql -c "SELECT pg_terminate_backend($victim)")" t
    wait "$worker_pid" || true
    same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$interrupted")" running
    index=$(sql -c "SELECT detail->>'index' FROM index_steward.jobs WHERE id=$interrupted")
    found=$(sql -c "SELECT count(*) FROM pg_class c JOIN pg_index i ON i.indexrelid=c.oid
    JOIN pg_inherits h ON h.inhrelid=i.indrelid
    WHERE h.inhparent='public.large_events'::regclass AND right(c.relname,length('$index'))='$index'")
    expected=$position
    same "$found" "$expected"
    printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_input"
    wait "$lock_pid"
    if [[ $restart == restart ]]; then
        "$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -m fast -w restart >/dev/null
    fi
    if [[ $has_stage == t && $size == smoke && $position == 63 ]]; then
        sql -c "UPDATE index_steward.jobs SET required_seconds=180 WHERE id=$interrupted"
        short="$(date -u -d '1 hour ago' +%H:%M)-$(date -u -d '2 minutes' +%H:%M)"
        window "$short"
        worker
        same "$(sql -c "SELECT state||':'||reason||':'||reserved_stage FROM index_steward.jobs WHERE id=$interrupted")" queued:timescale_rebuild:build
        worker
        same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$interrupted")" queued:window_capacity
        window "$long"
    fi
    if [[ $size == smoke && $position == 0 && ${PGIS_TEST_INTERRUPTION_PHASES:-first} == all ]]; then
        sql <<'SQL'
CREATE FUNCTION public.slow_fixture_drop() RETURNS event_trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_sleep(15.2);
END
$$;
CREATE EVENT TRIGGER slow_fixture_drop ON sql_drop WHEN TAG IN ('DROP INDEX')
    EXECUTE FUNCTION public.slow_fixture_drop();
SQL
    fi
    deadline=$((SECONDS+1200))
    while ((SECONDS < deadline)); do
        worker
        state=$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$interrupted")
        if [[ $state == done ]]; then break; fi
        same "$state" queued
        retry=$(sql -c "SELECT CASE WHEN isfinite(next_attempt_at) THEN
                   greatest(0,ceil(extract(epoch FROM next_attempt_at-clock_timestamp())))::integer
                   ELSE 0 END FROM index_steward.jobs WHERE id=$interrupted")
        if ((retry > 10)); then retry=10; fi
        if ((retry > 0)); then sleep "$retry"; fi
    done
    same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$interrupted")" done:128
    if [[ $(sql -c "SELECT to_regprocedure('index_steward.timescale_job_progress(bigint)') IS NOT NULL") == t ]]; then
        same "$(sql -c "SELECT state||':'||committed_chunks||':'||coverage_source
            FROM index_steward.timescale_job_progress($interrupted)")" "done:128:last_verified"
        grep -q "\"job_id\":$interrupted,\"event\":\"timescale_build_interrupted\".*committed_chunks=$position/128" "$tmp/server.log"
    fi
    if [[ $size == smoke && $position == 0 && ${PGIS_TEST_INTERRUPTION_PHASES:-first} == all ]]; then
        grep -q 'timescale_cleanup_timeout' "$tmp/server.log"
        same "$(sql -c "SELECT (detail->>'cleanup_budget_seconds')::int>=30 FROM index_steward.jobs WHERE id=$interrupted")" t
        sql -c 'DROP EVENT TRIGGER slow_fixture_drop'
    fi
    sql -c "SELECT 'cleanup budget seconds='||(detail->>'cleanup_budget_seconds') FROM index_steward.jobs WHERE id=$interrupted"
    printf 'Recovered job %s after %s committed child indexes\n' "$interrupted" "$found"
}

original_query="SELECT count(*),min(ts) FROM public.large_events WHERE device=42"
before=$(sql -c "$original_query")
interrupt_at 0 "ARRAY['ts','device']::name[]" btree online
if [[ ${PGIS_TEST_INTERRUPTION_PHASES:-first} == all ]]; then
    interrupt_at 63 "ARRAY['device','ts']::name[]" btree restart
    interrupt_at 126 "ARRAY['device']::name[]" brin online
fi
same "$(sql -c "$original_query")" "$before"
same "$(sql -c "SELECT indisvalid FROM pg_index i JOIN index_steward.jobs j ON i.indexrelid=(j.detail->'owned_index'->>'oid')::oid WHERE j.id=$job")" t
grep -q 'recovery_queued' "$tmp/server.log"
printf 'Verified reserved-window scheduling and final coverage with fixture %s\n' "$size"
