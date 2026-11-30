#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Provide an isolated pg_config}
version=${2:?Provide the installed TimescaleDB version}
experimental=${3:-OFF}
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
tmp=$(mktemp -d "${PGIS_DISK_FIXTURE:-/tmp}/pgis-tsmatrix.XXXXXX")
socket=''
cleanup() {
    local rc=$?
    if ((rc)); then tail -80 "$tmp/server.log" >&2 || true; fi
    "$bin/pg_ctl" -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true
    if [[ -n $socket ]]; then rmdir -- "$socket" || true; fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
# PGDATA can sit deep inside a mounted fixture. Keep the Unix socket path short.
socket=$(mktemp -d /tmp/pgis-ts-sock.XXXXXX)
"$bin/initdb" -A trust --no-locale -D "$tmp/data" >/dev/null
cat >> "$tmp/data/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$socket'
shared_preload_libraries = 'timescaledb,pg_stat_statements,pg_index_steward'
timescaledb.telemetry_level = 'off'
timezone = 'UTC'
pg_index_steward.maintenance_window = '$(date -u -d "1 hour ago" +%H:%M)-$(date -u -d "1 hour" +%H:%M)'
EOF
"$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -w start >/dev/null
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR
export PGHOST="$socket" PGDATABASE=postgres
sql() { "$bin/psql" -X -v ON_ERROR_STOP=1 -Atq "$@"; }
worker() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once "$@"; }
same() { [[ $1 == "$2" ]] || { printf 'expected %s, got %s\n' "$2" "$1" >&2; exit 1; }; }
sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE EXTENSION pg_stat_statements;
CREATE TABLE public.matrix_events(ts timestamptz NOT NULL, device integer NOT NULL, reading integer NOT NULL, payload text);
SELECT create_hypertable('public.matrix_events','ts',chunk_time_interval=>interval '1 day');
INSERT INTO public.matrix_events SELECT '2026-01-01 UTC'::timestamptz + i*interval '30 seconds',
    i%1000,i,repeat('a',200) FROM generate_series(0,9999) i;
ANALYZE public.matrix_events;
CREATE EXTENSION pg_index_steward VERSION '3.40.0';
INSERT INTO index_steward.jobs(action,target,signature,detail,state,reason)
    VALUES ('create','public.matrix_events'::regclass,'upgrade-evidence','{}','queued','replication_lag');
ALTER EXTENSION pg_index_steward UPDATE;
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM index_steward.jobs WHERE id=1 AND signature='upgrade-evidence'
                    AND state='queued' AND reason='replication_lag') THEN
        RAISE EXCEPTION 'Upgrade did not preserve pending work';
    END IF;
END $$;
DELETE FROM index_steward.jobs WHERE signature='upgrade-evidence';
ALTER TABLE index_steward.jobs ALTER COLUMN id RESTART WITH 1;
UPDATE index_steward.policy SET min_free_bytes=0,ddl_per_cycle=2;
SQL
has_wal_policy=$(sql -c "SELECT EXISTS(SELECT FROM pg_attribute WHERE attrelid='index_steward.policy'::regclass AND attname='timescale_min_wal_free_bytes')")
if [[ $has_wal_policy == t && -n ${PGIS_DISK_FIXTURE:-} ]]; then
    # The dedicated 256 MiB volume tests exhaustion below the data reserve.
    sql -c 'UPDATE index_steward.policy SET timescale_min_wal_free_bytes=0'
fi
same "$(sql -c "SELECT extversion FROM pg_extension WHERE extname='timescaledb'")" "$version"
if [[ ${PGIS_TEST_PG19_CANDIDATE:-0} == 1 ]]; then
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    same "$(sql -c "SELECT (current_setting('server_version_num')::int/10000)=19 AND NOT timescale_experimental FROM index_steward.policy")" t
    sql -c "INSERT INTO index_steward.timescale_compatibility VALUES (19,'$version','definition',false)
        ON CONFLICT (pg_major,extension_version) DO UPDATE SET experimental=false"
    if [[ $(sql -c "SELECT to_regprocedure('index_steward.hypercore_pair_ready()') IS NOT NULL") == t ]]; then
        same "$(sql -c 'SELECT index_steward.hypercore_pair_ready()')" f
    fi
fi
if [[ $experimental == ON ]]; then
    same "$(sql -c "SELECT support||':'||execution_enabled FROM index_steward.timescale_pair_status()")" experimental:false
    sql -c "UPDATE index_steward.policy SET timescale_experimental=true"
    same "$(sql -c "SELECT support||':'||execution_enabled FROM index_steward.timescale_pair_status()")" experimental:true
    if [[ $(sql -c "SELECT to_regprocedure('index_steward.hypercore_pair_ready()') IS NOT NULL") == t ]]; then
        same "$(sql -c 'SELECT index_steward.hypercore_pair_ready()')" f
    fi
else
    same "$(sql -c "SELECT support||':'||execution_enabled FROM index_steward.timescale_pair_status()")" production:true
fi
query="SELECT * FROM public.matrix_events WHERE device=42 AND ts>='2026-01-01' AND ts<'2026-01-02' ORDER BY ts"
if [[ $(sql -c "SELECT to_regprocedure('index_steward.timescale_upgrade_preflight(text)') IS NOT NULL") == t ]]; then
    expected=validated_target
    if [[ $experimental == ON ]]; then expected=target_experimental; fi
    same "$(sql -c 'SELECT assessment FROM index_steward.timescale_upgrade_preflight()')" "$expected"
    same "$(sql -c "SELECT assessment FROM index_steward.timescale_upgrade_preflight('999.0.0')")" no_installed_upgrade_path
    worker --timescale-preflight | grep -q "$expected"
fi
before=$(sql -c "$query")
sql <<'SQL'
SELECT index_steward.queue_timescale_index('public.matrix_events',ARRAY['device','ts']::name[]);
SELECT index_steward.queue_timescale_index('public.matrix_events',ARRAY['reading']::name[],'brin');
SQL
worker
same "$(sql -c "SELECT count(*) FROM index_steward.jobs WHERE state='done' AND detail->'coverage' @> '{\"chunks\":4,\"indexed\":4}'")" 2
same "$(sql -c "SELECT string_agg(a.amname,',' ORDER BY a.amname) FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid JOIN pg_am a ON a.oid=c.relam WHERE left(c.relname,6)='pgist_' AND i.indrelid='public.matrix_events'::regclass AND i.indisvalid")" brin,btree
plan=$(sql -c "EXPLAIN $query")
[[ $plan == *pgist_* ]]
same "$(sql -c "$query")" "$before"
sql -c "SELECT index_steward.queue_timescale_index('public.matrix_events',ARRAY['device','reading']::name[])"
chunk=$(sql -c "SELECT show_chunks('public.matrix_events') LIMIT 1")
coproc locker { sql; }
lock_pid=$locker_PID
exec {lock_input}>&"${locker[1]}" {lock_output}<&"${locker[0]}"
printf '%s\n' 'BEGIN;' "LOCK $chunk IN SHARE UPDATE EXCLUSIVE MODE;" "SELECT 'locked';" >&"$lock_input"
read -r -t 10 -u "$lock_output" locked
same "$locked" locked
worker
same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=3")" queued:55P03
printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_input"
wait "$lock_pid"
sleep 1.1
worker
same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=3")" queued:timescale_rebuild
worker
same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=3")" done:4
min_free=9223372036854775807
if [[ -n ${PGIS_DISK_FIXTURE:-} ]]; then
    # The fixture uses a dedicated volume. Leave enough space for catalog updates.
    available=$(df -B1 --output=avail "$tmp" | tail -1)
    fallocate -l "$((available - 24 * 1024 * 1024))" "$tmp/filler"
    min_free=$((32 * 1024 * 1024))
fi
sql -c "UPDATE index_steward.policy SET min_free_bytes=$min_free,retry_limit=1; SELECT index_steward.queue_timescale_index('public.matrix_events',ARRAY['reading','ts']::name[])"
worker
same "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=4")" disk_headroom
same "$(sql -c "SELECT kind FROM index_steward.alerts() WHERE job_id=4")" retry_threshold
if [[ -n ${PGIS_DISK_FIXTURE:-} ]]; then
    rm -- "$tmp/filler"
else
    sql -c "UPDATE index_steward.policy SET min_free_bytes=0"
fi
sleep 1.1
worker
same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=4")" done:4
if [[ $version == 2.32.1 ]]; then
    stale=$(sql -c "UPDATE index_steward.policy SET max_table_bytes=1;
        SELECT index_steward.queue_timescale_index('public.matrix_events',ARRAY['reading','device']::name[])")
    worker
    same "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=$stale")" table_size_policy
    sql -c "UPDATE index_steward.jobs SET blocked_since=now()-interval '6 minutes' WHERE id=$stale"
    worker
    same "$(sql -c "SELECT (evidence->>'largest_chunk_bytes')::bigint>(evidence->>'chunk_limit_bytes')::bigint
        FROM index_steward.timeseries_stalls() WHERE job_id=$stale")" t
    sql -c "UPDATE index_steward.policy SET max_table_bytes=5368709120;
            UPDATE index_steward.jobs SET last_diagnosed_at=now()-interval '6 minutes' WHERE id=$stale"
    worker
    same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$stale")" done:4
    grep -q 'stall_recheck_ready' "$tmp/server.log"
fi
if [[ $version == 2.32.1 ]]; then
    if [[ $has_wal_policy == t ]]; then
        # Pin the requested WAL reserve above the actual free capacity. The
        # same job must become runnable when the required capacity changes.
        goodjob=$(sql -c "UPDATE index_steward.policy SET timescale_min_wal_free_bytes=9223372036854775807;
            SELECT index_steward.queue_timescale_index('public.matrix_events',ARRAY['ts','device']::name[],'btree')")
        worker
        same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$goodjob")" queued:timescale_wal_headroom
        sql -c "UPDATE index_steward.policy SET timescale_min_wal_free_bytes=0"
        sleep 1.1
        worker
        same "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$goodjob")" done:4
        grep -q 'blocker_cleared.*timescale_wal_headroom' "$tmp/server.log"
    fi
    sql -c "ALTER TABLE public.matrix_events SET (timescaledb.enable_columnstore=true,timescaledb.segmentby='device',timescaledb.orderby='ts');"
    sql -c "SELECT compress_chunk(chunk) FROM (SELECT show_chunks('public.matrix_events') AS chunk LIMIT 1) s"
    same "$(sql -c "SELECT string_agg(storage||':'||n,',' ORDER BY storage) FROM (SELECT storage,count(*) n FROM index_steward.timescale_storage('public.matrix_events') GROUP BY storage) s")" columnstore:1,rowstore:3
    same "$(sql -c "$query")" "$before"
fi
printf 'Verified B-tree and BRIN on %s with TimescaleDB %s\n' "$("$cfg" --version)" "$version"
