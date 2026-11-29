#!/usr/bin/env bash
# Dedicated large benchmark. Run inside a resource-limited service with a private test directory.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Provide the isolated pg_config}
scratch=$(realpath "${2:?Provide a writable scratch directory}")
report=$(realpath -m "${3:?Provide the JSON report path}")
reserve=${PGIS_TEST_DISK_FLOOR_BYTES:-53687091200}
export PGIS_TEST_DISK_FLOOR_BYTES=$reserve
rows=${PGIS_HYPERCORE_ROWS:-100000000}
chunks=${PGIS_HYPERCORE_CHUNKS:-64}
column_chunks=${PGIS_HYPERCORE_COLUMN_CHUNKS:-48}
distribution=${PGIS_HYPERCORE_DISTRIBUTION:-skewed}
optimization=${PGIS_HYPERCORE_OPTIMIZATION:-combined}
[[ $rows =~ ^[1-9][0-9]{0,8}$ && $chunks =~ ^[1-9][0-9]{0,2}$ && $column_chunks =~ ^[1-9][0-9]{0,2}$ ]]
(( rows >= chunks && chunks > column_chunks ))
[[ $distribution == skewed || $distribution == uniform ]]
case "$optimization" in combined|bloom|minmax|layout) ;; *) exit 2 ;; esac
[[ $(id -u) != 0 ]]
[[ ! -e $report ]]
[[ $reserve =~ ^[1-9][0-9]{0,15}$ ]]
resume=${PGIS_HYPERCORE_RUN_ID:-}
checkpoint="$root/tests/hypercore_checkpoint.py"
retry_seconds=${PGIS_HYPERCORE_RETRY_SECONDS:-0}
[[ $retry_seconds =~ ^(0|[1-9][0-9]{0,3})$ ]]
if ((retry_seconds)); then
    [[ -n $resume ]]
    export PGIS_HYPERCORE_RETRY_SECONDS=0
    while :; do
        status=0
        bash "$0" "$cfg" "$scratch" "$report" || status=$?
        if ((status != 75)); then exit "$status"; fi
        sleep "$retry_seconds"
    done
fi
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
if [[ -n $resume ]]; then
    [[ $resume =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$ ]]
    fixture="$scratch/pgis-resume-$resume"
    if [[ ! -e $fixture ]]; then mkdir -m 0700 -- "$fixture"; fi
    [[ ! -L $fixture && -d $fixture && -O $fixture && $(stat -c %a "$fixture") == 700 ]]
    [[ ! -L $fixture/lock && ! -L $fixture/data && ! -L $fixture/init-data ]]
    exec 9>"$fixture/lock"
    flock -n 9 || { echo 'The benchmark checkpoint is in use' >&2; exit 1; }
    revision=$(sha256sum "$root/tests/hypercore-large.sh" "$checkpoint" "$root/tests/hypercore-scale.py" \
        "$root/bin/pg-index-steward" | cut -d ' ' -f1 | sha256sum | cut -d ' ' -f1)
    python3 "$checkpoint" manifest "$fixture/manifest.json" 1 "$revision" "$("$cfg" --version)" \
        "$rows" "$chunks" "$column_chunks" "$distribution" "$optimization" \
        "${PGIS_HYPERCORE_CLIENTS:-4}" "${PGIS_HYPERCORE_TRIALS:-20}" "${PGIS_HYPERCORE_QUERY:-all}"
else
    fixture=$(mktemp -d "$scratch/pgis-hc.XXXXXXXX")
fi
socket=$(mktemp -d /tmp/pgis-hc-sock.XXXXXXXX)
server_owned=false
cleanup() {
    local rc=$?
    if ((rc && rc != 75)) && [[ -f $fixture/server.log ]]; then tail -50 "$fixture/server.log" >&2; fi
    if $server_owned && "$bin/pg_ctl" -D "$fixture/data" status >/dev/null 2>&1; then
        "$bin/pg_ctl" -D "$fixture/data" -t 120 -m fast -w stop >/dev/null || return 1
    fi
    if [[ -z $resume ]]; then rm -rf -- "$fixture"; fi
    rm -rf -- "$socket"
}
trap cleanup EXIT
trap 'exit 75' TERM INT
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR PGPASSWORD PGSERVICEFILE PGPASSFILE
export PGHOST="$socket" PGDATABASE=postgres
if [[ ! -d $fixture/data ]]; then
    # An unfinished initdb can be discarded before it is transferred into place.
    rm -rf -- "$fixture/init-data"
    # Peak room for heap, rowstore indexes, columnstore conversion and WAL.
    python3 "$checkpoint" guard "$fixture" "$((reserve + rows * 256 + 3 * 1024 * 1024 * 1024))"
    "$bin/initdb" -A trust --no-locale -D "$fixture/init-data" >/dev/null
    cat >> "$fixture/init-data/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = ''
shared_preload_libraries = 'timescaledb,pg_stat_statements,pg_index_steward'
timescaledb.telemetry_level = 'off'
shared_buffers = '256MB'
work_mem = '8MB'
maintenance_work_mem = '128MB'
temp_file_limit = '2GB'
max_connections = 24
max_parallel_workers_per_gather = 0
max_wal_size = '2GB'
timezone = 'UTC'
pg_index_steward.maintenance_window = '00:00-23:59'
EOF
    mv -- "$fixture/init-data" "$fixture/data"
fi
sql() { "$bin/psql" -XAtq -v ON_ERROR_STOP=1 "$@"; }
start() {
    "$bin/pg_ctl" -D "$fixture/data" -l "$fixture/server.log" -o "-k '$socket'" -t 120 -w "$1" 9>&- >/dev/null
}
worker() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once; }
guard() { python3 "$checkpoint" guard "$fixture" "$reserve"; }
stop_after() { if [[ ${PGIS_HYPERCORE_STOP_AFTER:-} == "$1" ]]; then exit 75; fi; }
guard
if "$bin/pg_ctl" -D "$fixture/data" status >/dev/null 2>&1; then
    echo 'The checkpoint PostgreSQL is still running. Stop that isolated instance before resuming.' >&2
    exit 1
fi
server_owned=true
start start
if [[ $(sql -c "SELECT to_regclass('public.pgis_benchmark_progress') IS NOT NULL") == f ]]; then
    sql <<'SQL'
BEGIN;
CREATE EXTENSION timescaledb;
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward;
CREATE TABLE public.scale_events(ts timestamptz NOT NULL,device int NOT NULL,reading int NOT NULL,payload text);
CREATE TABLE public.pgis_benchmark_progress(chunk int PRIMARY KEY, loaded_rows bigint NOT NULL);
CREATE TABLE public.pgis_benchmark_jobs(step text PRIMARY KEY, job_id bigint NOT NULL);
SELECT create_hypertable('public.scale_events','ts',chunk_time_interval=>interval '1 day');
ALTER TABLE public.scale_events SET (timescaledb.enable_columnstore=true,timescaledb.orderby='ts');
UPDATE index_steward.policy SET hypercore_changes=true,hypercore_validate_batches=false,ddl_per_cycle=10,daily_limit=100;
COMMIT;
SQL
fi
for ((chunk=0; chunk<chunks; chunk++)); do
    guard
    first=$((chunk*rows/chunks+1))
    last=$(((chunk+1)*rows/chunks))
    loaded=$(sql -c "SELECT loaded_rows FROM public.pgis_benchmark_progress WHERE chunk=$chunk")
    if [[ -n $loaded ]]; then
        [[ $loaded == "$((last-first+1))" ]]
    else
        sql -v chunk="$chunk" -v first="$first" -v last="$last" -v distribution="$distribution" <<'SQL'
BEGIN;
INSERT INTO public.scale_events
SELECT '2025-01-01 UTC'::timestamptz + :chunk * interval '1 day' + (i - :first) * interval '10 microseconds',
       CASE WHEN :'distribution'='uniform' OR i%5=0 THEN (i%128)::int ELSE 1 END, i::int, md5(i::text)
FROM generate_series(:first,:last) i;
INSERT INTO public.pgis_benchmark_progress VALUES (:chunk,:last-:first+1);
COMMIT;
SQL
        printf 'Loaded chunk %s/%s (%s rows through this chunk)\n' "$((chunk+1))" "$chunks" "$last"
        stop_after "load:$((chunk+1))"
    fi
    if [[ ! -f $fixture/before-cold.json ]] && ((chunk < column_chunks)); then
        guard
        sql -v chunk="$chunk" <<'SQL'
SELECT compress_chunk(format('%I.%I',chunk_schema,chunk_name)::regclass)
FROM timescaledb_information.chunks WHERE hypertable_schema='public' AND hypertable_name='scale_events'
    AND NOT is_compressed AND range_start='2025-01-01 UTC'::timestamptz+:chunk*interval '1 day';
SQL
    fi
done
if [[ ! -f $fixture/before-cold.json ]]; then
    sql -c 'ANALYZE public.scale_events'
    [[ $(sql -c 'SELECT count(*) FROM public.scale_events') == "$rows" ]]
    [[ $(sql -c "SELECT count(*) FILTER (WHERE is_compressed) || '/' || count(*) FROM timescaledb_information.chunks WHERE hypertable_schema='public' AND hypertable_name='scale_events'") == "$column_chunks/$chunks" ]]
fi
measure() {
    local stage=$1
    [[ ! -f $fixture/$stage-warm.json ]] || return 0
    guard
    sql -Atc "SELECT hypertable_size('public.scale_events')" > "$fixture/$stage.bytes"
    if [[ ! -f $fixture/$stage-cold.json ]]; then
        start restart
        python3 "$root/tests/hypercore-scale.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$stage" "$fixture/$stage-cold.json" cold
    fi
    local PGIS_HYPERCORE_WARM_CHECKPOINT=''
    if [[ -n $resume ]]; then PGIS_HYPERCORE_WARM_CHECKPOINT="$fixture/$stage-samples.json"; fi
    export PGIS_HYPERCORE_WARM_CHECKPOINT
    python3 "$root/tests/hypercore-scale.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$stage" "$fixture/$stage-warm.json" warm
    printf 'Measured %s\n' "$stage"
}
measure before
queue_once() {
    local step=$1 operation=$2 job
    job=$(sql -c "SELECT job_id FROM public.pgis_benchmark_jobs WHERE step='$step'")
    if [[ -z $job ]]; then
        job=$(sql -c "INSERT INTO public.pgis_benchmark_jobs VALUES ('$step',$operation) RETURNING job_id")
    fi
    [[ $job =~ ^[1-9][0-9]*$ ]]
    printf '%s\n' "$job"
}
case "$optimization" in
    combined) bloom="'payload'"; minmax="'reading'" ;;
    bloom) bloom="'payload'"; minmax=NULL ;;
    minmax) bloom=NULL; minmax="'reading'" ;;
    layout) job=$(queue_once layout "index_steward.queue_hypercore_layout('public.scale_events','device','ts')") ;;
esac
if [[ $optimization != layout ]]; then
    configuration=$(queue_once configure "index_steward.queue_hypercore_sparse('public.scale_events',$bloom,$minmax)")
    if [[ $(sql -c "SELECT state FROM index_steward.jobs WHERE id=$configuration") != done ]]; then
        guard
        worker
    fi
    job=$(queue_once rebuild "index_steward.queue_hypercore_rebuild('public.scale_events')")
fi
# Layout jobs can require one configuration cycle, all chunk cycles, and final verification.
for ((i=0; i<column_chunks+2; i++)); do
    [[ $(sql -c "SELECT state FROM index_steward.jobs WHERE id=$job") == done ]] && break
    guard
    worker
done
job_result=$(sql -c "SELECT state||':'||coalesce(jsonb_array_length(detail->'completed_chunks'),0) FROM index_steward.jobs WHERE id=$job")
if [[ $job_result != "done:$column_chunks" ]]; then
    sql -c "SELECT state,reason,next_attempt_at FROM index_steward.jobs WHERE id=$job" >&2
    printf 'Expected hypercore job %s to complete %s chunks, got %s\n' "$job" "$column_chunks" "$job_result" >&2
    exit 1
fi
case "$optimization" in
    combined|bloom)
        [[ $(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
            WHERE hypertable='public.scale_events'::regclass AND index::text LIKE '%bloom%payload%'") == "$column_chunks" ]] ;;
    layout)
        [[ $(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
            WHERE hypertable='public.scale_events'::regclass AND segmentby='device' AND orderby='ts'") == "$column_chunks" ]] ;;
esac
if [[ $optimization == combined || $optimization == minmax ]]; then
    [[ $(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
        WHERE hypertable='public.scale_events'::regclass AND index::text LIKE '%minmax%reading%'") == "$column_chunks" ]]
fi
measure after
PYTHONPATH="$root/tests" python3 - "$fixture" "$report" "$rows" "$chunks" "$column_chunks" "$distribution" "$optimization" <<'PY'
import json
import sys
from pathlib import Path
from hypercore_checkpoint import write_json

directory, output, rows, chunks, column_chunks, distribution, optimization = sys.argv[1:]
directory = Path(directory)
runs = {f'{stage}_{cache}': json.loads((directory / f'{stage}-{cache}.json').read_text())
        for stage in ('before', 'after') for cache in ('cold', 'warm')}
for name, original in runs['before_warm']['samples'].items():
    assert all(run['samples'][name]['result'] == original['result'] for run in runs.values()), name
    optimized = runs['after_warm']['samples'][name]
    print(f'{name} P95 {original["p95_ms"]:.3f} -> {optimized["p95_ms"]:.3f} ms')
report = dict(rows=int(rows), chunks=int(chunks), columnstore_chunks=int(column_chunks), distribution=distribution,
              optimization=optimization,
              before_bytes=int((directory / 'before.bytes').read_text()),
              after_bytes=int((directory / 'after.bytes').read_text()), runs=runs)
write_json(output, report)
PY
