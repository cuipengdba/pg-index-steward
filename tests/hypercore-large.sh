#!/usr/bin/env bash
# Dedicated large benchmark. Run inside a resource-limited service with a private test directory.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Provide the isolated pg_config}
scratch=$(realpath "${2:?Provide a writable scratch directory}")
report=$(realpath -m "${3:?Provide the JSON report path}")
reserve=${PGIS_TEST_DISK_FLOOR_BYTES:-53687091200}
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
available=$(df -B1 --output=avail "$scratch" | tail -1)
# Peak room for heap, rowstore indexes, columnstore conversion and WAL.
required=$((reserve + rows * 256 + 3 * 1024 * 1024 * 1024))
if ((available < required)); then
    printf 'Hypercore fixture needs %s free bytes including the reserve, available %s\n' "$required" "$available" >&2
    exit 1
fi
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
fixture=$(mktemp -d "$scratch/pgis-hc.XXXXXXXX")
socket=$(mktemp -d /tmp/pgis-hc-sock.XXXXXXXX)
cleanup() {
    local rc=$?
    if ((rc)); then tail -50 "$fixture/server.log" >&2 || true; fi
    "$bin/pg_ctl" -D "$fixture/data" -m fast -w stop >/dev/null 2>&1 || true
    rm -rf -- "$fixture" "$socket"
}
trap cleanup EXIT
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR PGPASSWORD PGSERVICEFILE PGPASSFILE
export PGHOST="$socket" PGDATABASE=postgres
"$bin/initdb" -A trust --no-locale -D "$fixture/data" >/dev/null
cat >> "$fixture/data/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$socket'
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
sql() { "$bin/psql" -XAtq -v ON_ERROR_STOP=1 "$@"; }
start() { "$bin/pg_ctl" -D "$fixture/data" -l "$fixture/server.log" -t 120 -w "$1" >/dev/null; }
worker() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once; }
check_disk() {
    local free
    free=$(df -B1 --output=avail "$fixture" | tail -1)
    if ((free < reserve)); then
        printf 'Disk reserve reached: %s bytes available\n' "$free" >&2
        exit 1
    fi
}
start start
sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward;
CREATE TABLE public.scale_events(ts timestamptz NOT NULL,device int NOT NULL,reading int NOT NULL,payload text);
SELECT create_hypertable('public.scale_events','ts',chunk_time_interval=>interval '1 day');
ALTER TABLE public.scale_events SET (timescaledb.enable_columnstore=true,timescaledb.orderby='ts');
UPDATE index_steward.policy SET hypercore_changes=true,hypercore_validate_batches=false,ddl_per_cycle=10,daily_limit=100;
SQL
for ((chunk=0; chunk<chunks; chunk++)); do
    check_disk
    first=$((chunk*rows/chunks+1))
    last=$(((chunk+1)*rows/chunks))
    sql -v chunk="$chunk" -v first="$first" -v last="$last" -v distribution="$distribution" <<'SQL'
INSERT INTO public.scale_events
SELECT '2025-01-01 UTC'::timestamptz + :chunk * interval '1 day' + (i - :first) * interval '10 microseconds',
       CASE WHEN :'distribution'='uniform' OR i%5=0 THEN (i%128)::int ELSE 1 END, i::int, md5(i::text)
FROM generate_series(:first,:last) i;
SQL
    if ((chunk < column_chunks)); then
        sql -v chunk="$chunk" <<'SQL'
SELECT compress_chunk(format('%I.%I',chunk_schema,chunk_name)::regclass)
FROM timescaledb_information.chunks WHERE hypertable_schema='public' AND hypertable_name='scale_events'
    AND range_start='2025-01-01 UTC'::timestamptz+:chunk*interval '1 day';
SQL
    fi
    printf 'Loaded chunk %s/%s (%s rows through this chunk)\n' "$((chunk+1))" "$chunks" "$last"
done
sql -c 'ANALYZE public.scale_events'
[[ $(sql -c 'SELECT count(*) FROM public.scale_events') == "$rows" ]]
[[ $(sql -c "SELECT count(*) FILTER (WHERE is_compressed) || '/' || count(*) FROM timescaledb_information.chunks WHERE hypertable_schema='public' AND hypertable_name='scale_events'") == "$column_chunks/$chunks" ]]
measure() {
    local stage=$1
    sql -Atc "SELECT hypertable_size('public.scale_events')" > "$fixture/$stage.bytes"
    start restart
    python3 "$root/tests/hypercore-scale.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$stage" "$fixture/$stage-cold.json" cold
    python3 "$root/tests/hypercore-scale.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$stage" "$fixture/$stage-warm.json" warm
    printf 'Measured %s\n' "$stage"
}
measure before
case "$optimization" in
    combined) bloom="'payload'"; minmax="'reading'" ;;
    bloom) bloom="'payload'"; minmax=NULL ;;
    minmax) bloom=NULL; minmax="'reading'" ;;
    layout) job=$(sql -c "SELECT index_steward.queue_hypercore_layout('public.scale_events','device','ts')") ;;
esac
if [[ $optimization != layout ]]; then
    sql -c "SELECT index_steward.queue_hypercore_sparse('public.scale_events',$bloom,$minmax)"
fi
worker
if [[ $optimization != layout ]]; then
    job=$(sql -c "SELECT index_steward.queue_hypercore_rebuild('public.scale_events')")
fi
[[ $job =~ ^[1-9][0-9]*$ ]]
for ((i=0; i<=column_chunks; i++)); do
    check_disk
    worker
    [[ $(sql -c "SELECT state FROM index_steward.jobs WHERE id=$job") == done ]] && break
done
[[ $(sql -c "SELECT state||':'||jsonb_array_length(detail->'completed_chunks') FROM index_steward.jobs WHERE id=$job") == "done:$column_chunks" ]]
case "$optimization" in
    combined|bloom)
        [[ $(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
            WHERE hypertable='public.scale_events'::regclass AND index::text LIKE '%bloom%payload%'") == "$column_chunks" ]] ;;
    minmax)
        [[ $(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
            WHERE hypertable='public.scale_events'::regclass AND index::text LIKE '%minmax%reading%'") == "$column_chunks" ]] ;;
    layout)
        [[ $(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
            WHERE hypertable='public.scale_events'::regclass AND segmentby='device' AND orderby='ts'") == "$column_chunks" ]] ;;
esac
measure after
python3 - "$fixture" "$report" "$rows" "$chunks" "$column_chunks" "$distribution" "$optimization" <<'PY'
import json
import sys
from pathlib import Path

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
Path(output).write_text(json.dumps(report, indent=2), encoding='utf-8')
PY
