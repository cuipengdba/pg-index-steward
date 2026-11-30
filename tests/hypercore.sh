#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Provide an isolated pg_config}
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
tmp=$(mktemp -d /tmp/pgis-hypercore.XXXXXX)
cleanup() {
    rc=$?
    if ((rc)); then
        grep -E 'PG Index Steward|compress_index|columnstore' "$tmp/server.log" | tail -35 >&2 || true
        tail -30 "$tmp/server.log" >&2 || true
    fi
    "$bin/pg_ctl" -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
"$bin/initdb" -A trust --no-locale -D "$tmp/data" >/dev/null
mkdir "$tmp/socket"
cat >> "$tmp/data/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$tmp/socket'
shared_preload_libraries = 'timescaledb,pg_stat_statements,pg_index_steward'
timescaledb.telemetry_level = 'off'
timezone = 'UTC'
pg_index_steward.maintenance_window = '$(date -u -d "1 hour ago" +%H:%M)-$(date -u -d "1 hour" +%H:%M)'
EOF
"$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -w start >/dev/null
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR
export PGHOST="$tmp/socket" PGDATABASE=postgres
sql() { "$bin/psql" -X -v ON_ERROR_STOP=1 -Atq "$@"; }
worker() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once "$@"; }
same() { [[ $1 == "$2" ]] || { printf 'expected %s, got %s\n' "$2" "$1" >&2; exit 1; }; }
if [[ ${PGIS_TEST_PG19_CANDIDATE:-0} == 1 ]]; then
    sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward;
INSERT INTO index_steward.timescale_compatibility
    SELECT 19,extversion,'definition',false FROM pg_extension WHERE extname='timescaledb';
INSERT INTO index_steward.hypercore_compatibility
    SELECT 19,extversion FROM pg_extension WHERE extname='timescaledb';
SQL
fi
sql <<'SQL'
CREATE EXTENSION IF NOT EXISTS timescaledb;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_index_steward;
CREATE TABLE public.telemetry(ts timestamptz NOT NULL, device integer, reading integer, payload text, device_group integer);
SELECT create_hypertable('public.telemetry','ts',chunk_time_interval=>interval '1 day');
ALTER TABLE public.telemetry SET (timescaledb.enable_columnstore=true,timescaledb.orderby='ts');
INSERT INTO public.telemetry SELECT '2026-01-01 UTC'::timestamptz+i*interval '0.5 seconds',i,i,md5(i::text),i%4
  FROM generate_series(1,160000) i;
SELECT compress_chunk(c) FROM show_chunks('public.telemetry') c;
ANALYZE public.telemetry;
SQL
same "$(sql -c 'SELECT index_steward.hypercore_pair_ready() AND NOT timescale_experimental FROM index_steward.policy')" t
same "$(sql -c "SELECT count(*) FROM index_steward.timescale_storage('public.telemetry') WHERE storage='columnstore'")" 1
same "$(sql -c "SELECT index_steward.hypercore_settings('public.telemetry')->>'orderby'")" ts
point="SELECT device FROM public.telemetry WHERE payload=md5('20123')"
range='SELECT sum(reading) FROM public.telemetry WHERE reading BETWEEN 20010 AND 20025'
point_before=$(sql -c "$point")
range_before=$(sql -c "$range")
benchmark() {
    python3 - "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$point" "$range" <<'PY'
import json
import runpy
import sys

db = runpy.run_path(sys.argv[1])['Database'](sys.argv[2], '')
try:
    for query in sys.argv[3:]:
        durations = []
        for trial in range(110):
            result = json.loads(db.execute('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' + query)[0])[0]
            if trial >= 10:
                durations.append(result['Execution Time'])
        print(sorted(durations)[94])
finally:
    db.close()
PY
}
benchmark > "$tmp/before-p95"
sql -c "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) $point" > "$tmp/point-before.json"
sql -c "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) $range" > "$tmp/range-before.json"
sql -c "UPDATE index_steward.policy SET hypercore_changes=true,min_free_bytes=0; SELECT index_steward.queue_hypercore_sparse('public.telemetry','payload','reading')"
worker
same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=1")" done:hypercore_sparse_applied
sql -c "SELECT index_steward.queue_hypercore_rebuild('public.telemetry')"
worker
same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=2")" queued:hypercore_chunk_complete
worker
same "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=2")" done:hypercore_rebuild_complete
same "$(sql -c "$point")" "$point_before"
same "$(sql -c "$range")" "$range_before"
sql -c "SELECT s.index FROM timescaledb_information.chunk_columnstore_settings s WHERE hypertable='public.telemetry'::regclass" | grep -q 'bloom'
sql -c "SELECT s.index FROM timescaledb_information.chunk_columnstore_settings s WHERE hypertable='public.telemetry'::regclass" | grep -q 'minmax'
point_plan=$(sql -c "EXPLAIN (ANALYZE, BUFFERS) $point")
range_plan=$(sql -c "EXPLAIN (ANALYZE, BUFFERS) $range")
[[ $point_plan == *bloom1_contains* && $range_plan == *_ts_meta_v2_max_reading* ]]
benchmark > "$tmp/after-p95"
python3 - "$tmp/before-p95" "$tmp/after-p95" <<'PY'
import pathlib
import sys

before, after = (list(map(float, pathlib.Path(path).read_text().split())) for path in sys.argv[1:])
for label, baseline, measured in zip(('Bloom', 'minmax'), before, after):
    print(f'{label} execution P95: {baseline:.3f} ms -> {measured:.3f} ms ({1-measured/baseline:.1%} lower)')
assert all(measured <= baseline * .8 for baseline, measured in zip(before, after))
PY
layout_query='SELECT first(reading,ts),last(reading,ts),count(*) FROM public.telemetry WHERE device_group=1'
latest_before=$(sql -c "$layout_query")
layout_plan() {
    sql -c "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON, TIMING OFF) $layout_query" > "$tmp/layout-$1.json"
}
layout_plan before
sql -c "SELECT index_steward.queue_hypercore_layout('public.telemetry','device_group','ts')"
worker
same "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=3")" hypercore_layout_applied
worker
worker
same "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=3")" done
same "$(sql -c "SELECT segmentby FROM timescaledb_information.chunk_columnstore_settings WHERE hypertable='public.telemetry'::regclass")" device_group
same "$(sql -c "$layout_query")" "$latest_before"
layout_plan after
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

for stage in ('before', 'after'):
    plan = json.loads((Path(sys.argv[1]) / f'layout-{stage}.json').read_text())[0]
    root = plan['Plan']
    blocks = root.get('Shared Hit Blocks', 0) + root.get('Shared Read Blocks', 0)
    print(f'Hypercore segmentby {stage}: first/last/count execution {plan["Execution Time"]:.3f} ms, {blocks} shared blocks')
PY
same "$(sql -c "$point")" "$point_before"
same "$(sql -c "$range")" "$range_before"
sql <<'SQL'
INSERT INTO index_steward.query_diagnostics(userid,queryid,toplevel,sampled_at,elapsed_ms,planning_ms,calls,plans,shared_blocks,temp_blocks,category,dimensions)
SELECT oid,42001,true,now(),50,0,50,0,50,0,'execution',
       '{"relation":{"schema_name":"public","table_name":"telemetry"},"period_seconds":60}'
FROM pg_roles WHERE rolname=current_user;
UPDATE index_steward.policy SET hypercore_validate_batches=true;
SELECT index_steward.queue_hypercore_layout('public.telemetry','device_group','reading');
SQL
worker
worker
same "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=4")" hypercore_observing
python3 - "$root/bin/pg-index-steward" "$lib/libpq.so.5" <<'PY'
import runpy
import sys

steward = runpy.run_path(sys.argv[1])
db = steward['Database'](sys.argv[2], '')
try:
    policy = db.one('SELECT * FROM index_steward.policy WHERE singleton')
    row = db.one('SELECT baseline->0 AS sample,extract(epoch FROM indexed_at)::float8 AS cutoff FROM index_steward.verdicts WHERE job_id=4')
    for minute in range(1, 4):
        sample = {**row['sample'], 'sampled_epoch': row['cutoff'] + minute * 60 + 1,
                  'elapsed': 150, 'hits': 150, 'wal_bytes': 0}
        steward['measure'](db, [sample], policy)
finally:
    db.close()
PY
same "$(sql -c 'SELECT state FROM index_steward.verdicts WHERE job_id=4')" regression_review
sql -c 'SELECT index_steward.approve_hypercore_rollback(4)'
worker
worker
worker
same "$(sql -c 'SELECT state FROM index_steward.verdicts WHERE job_id=4')" rolled_back
same "$(sql -c "SELECT orderby FROM timescaledb_information.chunk_columnstore_settings WHERE hypertable='public.telemetry'::regclass")" ts
same "$(sql -c "$point")" "$point_before"
same "$(sql -c "$range")" "$range_before"
printf 'Verified columnstore baseline on %s\n' "$("$cfg" --version)"

sql <<'SQL'
CREATE TABLE public.auto_events(ts timestamptz NOT NULL,device int NOT NULL,reading int NOT NULL,payload text);
SELECT create_hypertable('public.auto_events','ts',chunk_time_interval=>interval '1 day');
ALTER TABLE public.auto_events SET (timescaledb.enable_columnstore=true,timescaledb.orderby='ts');
INSERT INTO public.auto_events SELECT ts,device,reading,payload FROM public.telemetry;
UPDATE index_steward.policy SET hypercore_batch_chunks=1;
INSERT INTO public.auto_events
SELECT '2026-01-05 UTC'::timestamptz+d*interval '1 day'+i*interval '1 second',
       i,i,md5((i+d*160000)::text)
FROM generate_series(0,1) d CROSS JOIN generate_series(1,20000) i;
SELECT compress_chunk(c) FROM show_chunks('public.auto_events') c;
ANALYZE public.auto_events;
UPDATE index_steward.policy SET hypercore_auto=true,hypercore_validate_batches=false,
    hypercore_max_write_rows_per_second=1;
SQL
auto_sample() {
    python3 - "$root/bin/pg-index-steward" "$lib/libpq.so.5" <<'PY'
import runpy
import sys

steward = runpy.run_path(sys.argv[1])
db = steward['Database'](sys.argv[2], '')
try:
    deltas = []
    for predicate in ("payload = 'abc'", 'reading > 20000'):
        shape = db.one("SELECT index_steward.candidates(" +
                       steward['literal']('SELECT reading FROM public.auto_events WHERE ' + predicate) +
                       ') AS shape')['shape']
        assert shape, predicate
        deltas.append({'calls': 100, 'elapsed': 3000, 'candidate_shape': shape})
    steward['propose_hypercore'](db, deltas, db.one('SELECT * FROM index_steward.policy WHERE singleton'))
    if 'hypercore_sparse_choice' in steward:
        columns = [dict(attname='payload', type=25, n_distinct=200, null_frac=0, correlation=0),
                   dict(attname='reading', type=23, n_distinct=200, null_frac=0, correlation=.1)]
        scores = {'equal': {'payload': 30}, 'range': {'reading': 90}}
        choose = steward['hypercore_sparse_choice']
        assert choose(columns, {}, scores) == ('payload', None)
        assert choose(columns[1:], {}, scores) == (None, None)
        columns[1]['correlation'] = .95
        assert choose(columns[1:], {}, scores) == (None, 'reading')
        assert choose(columns, {'orderby': 'reading DESC'}, scores) == ('payload', None)
finally:
    db.close()
PY
}
auto_sample
same "$(sql -c 'SELECT count(*) FROM index_steward.hypercore_candidates')" 0
sql -c "UPDATE index_steward.policy SET allowed_tables=ARRAY['\"public\".\"auto_events\"']"
auto_sample
same "$(sql -c "SELECT outcome FROM index_steward.hypercore_candidates WHERE target='public.auto_events'::regclass")" awaiting_write_sample
sql -c "INSERT INTO public.auto_events
    SELECT '2026-01-03 UTC'::timestamptz+i*interval '1 second',i,i,md5(i::text)
    FROM generate_series(1,100) i"
sql -c "ANALYZE public.auto_events"
sql -c "UPDATE index_steward.hypercore_candidates SET sampled_at=clock_timestamp()-interval '15 seconds'"
auto_sample
same "$(sql -c "SELECT outcome FROM index_steward.hypercore_candidates WHERE target='public.auto_events'::regclass")" write_budget
sql -c "UPDATE index_steward.hypercore_candidates SET sampled_at=clock_timestamp()-interval '15 seconds'"
auto_sample
same "$(sql -c "SELECT outcome FROM index_steward.hypercore_candidates WHERE target='public.auto_events'::regclass")" queued_sparse
auto_job=$(sql -c "SELECT id FROM index_steward.jobs WHERE detail->>'source'='hypercore_workload'")
sql <<'SQL'
UPDATE index_steward.policy SET hypercore_validate_batches=true,hypercore_auto_rollback=true,
    hypercore_max_chunk_growth_percent=200,daily_limit=30;
INSERT INTO index_steward.query_diagnostics(userid,queryid,toplevel,sampled_at,elapsed_ms,planning_ms,calls,plans,shared_blocks,temp_blocks,category,dimensions)
SELECT oid,42002,true,now(),100,0,50,0,100,0,'execution',
       '{"relation":{"schema_name":"public","table_name":"auto_events"},"period_seconds":60}'
FROM pg_roles WHERE rolname=current_user;
SQL
auto_point="SELECT device FROM public.auto_events WHERE payload=md5('20123')"
auto_range='SELECT sum(reading) FROM public.auto_events WHERE reading BETWEEN 20010 AND 20025'
auto_before=$(sql -c "$auto_point; $auto_range")
worker
worker
same "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=$auto_job")" hypercore_observing
feed_canary() {
    python3 - "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$auto_job" "$@" <<'PY'
import runpy
import sys

steward = runpy.run_path(sys.argv[1])
db = steward['Database'](sys.argv[2], '')
try:
    job = int(sys.argv[3])
    row = db.one(f'SELECT baseline->0 AS sample,extract(epoch FROM indexed_at)::float8 AS cutoff '
                 f'FROM index_steward.verdicts WHERE job_id={job}')
    policy = db.one('SELECT * FROM index_steward.policy WHERE singleton')
    for minute, ratio in enumerate(map(float, sys.argv[5:]), start=int(sys.argv[4])):
        sample = {**row['sample'], 'sampled_epoch': row['cutoff'] + minute * 60 + 1,
                  'elapsed': row['sample']['elapsed'] * ratio, 'hits': int(row['sample']['hits'] * ratio)}
        steward['measure'](db, [sample], policy)
finally:
    db.close()
PY
}
feed_canary 1 3
same "$(sql -c "SELECT state FROM index_steward.verdicts WHERE job_id=$auto_job")" observing
feed_canary 2 .5 .5
same "$(sql -c "SELECT state FROM index_steward.verdicts WHERE job_id=$auto_job")" observing
sql -c "UPDATE index_steward.policy SET hypercore_min_batch_gain_percent=20"
same "$(sql -c "SELECT detail->>'canary_observation_reason' FROM index_steward.jobs WHERE id=$auto_job")" benefit_or_cost_budget
if [[ ${PGIS_HYPERCORE_CANARY_REGRESSION:-0} == 1 ]]; then
    feed_canary 4 .1 .1 .1
    worker
    same "$(sql -c "SELECT reason||':'||(detail->>'last_observed_chunks') FROM index_steward.jobs WHERE id=$auto_job")" hypercore_observing:2
    feed_canary 1 3 3 3
    same "$(sql -c "SELECT state FROM index_steward.verdicts WHERE job_id=$auto_job")" regression_review
    worker
    if [[ $(sql -c "SELECT col_description('index_steward.jobs'::regclass,attnum) LIKE '%transactional Hypercore%' FROM pg_attribute WHERE attrelid='index_steward.jobs'::regclass AND attname='execution_pid'") == t ]]; then
        rollback_job=$(sql -c "SELECT id FROM index_steward.jobs WHERE detail->>'source_job'='$auto_job'")
        # The layout has been restored at the root. Interrupt the first chunk
        # while it waits for a lock so the transaction cannot have committed.
        locked_chunk=$(sql -c "SELECT chunk::regclass FROM timescaledb_information.chunk_columnstore_settings
            WHERE hypertable='public.auto_events'::regclass AND index::text LIKE '%bloom%' ORDER BY chunk::oid LIMIT 1")
        coproc rollback_locker { sql; }
        locker_pid=$rollback_locker_PID
        exec {lock_in}>&"${rollback_locker[1]}" {lock_out}<&"${rollback_locker[0]}"
        printf '%s\n' 'BEGIN;' "LOCK TABLE $locked_chunk IN SHARE MODE;" "SELECT 'locked';" >&"$lock_in"
        read -r -t 10 -u "$lock_out" locked
        same "$locked" locked
        worker >"$tmp/rollback-worker.log" 2>&1 &
        interrupted_worker=$!
        victim=''
        for _ in {1..40}; do
            victim=$(sql -c "SELECT a.pid FROM index_steward.jobs j JOIN pg_stat_activity a ON a.pid=j.execution_pid
                WHERE j.id=$rollback_job AND a.wait_event_type='Lock'")
            [[ -z $victim ]] || break
            sleep .025
        done
        [[ $victim =~ ^[0-9]+$ ]]
        same "$(sql -c "SELECT pg_terminate_backend($victim,5000)")" t
        wait "$interrupted_worker" || true
        same "$(sql -c "SELECT state||':'||jsonb_array_length(detail->'completed_chunks') FROM index_steward.jobs WHERE id=$rollback_job")" running:0
        printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_in"
        wait "$locker_pid"
        "$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -m fast -w restart >/dev/null
        worker
        grep -q '"event":"recovery_queued".*"reason":"hypercore_worker_interrupted"' "$tmp/server.log"
    fi
    for _ in {1..3}; do worker; done
    same "$(sql -c "SELECT state FROM index_steward.verdicts WHERE job_id=$auto_job")" rolled_back
    same "$(sql -c "SELECT detail->'before'=index_steward.hypercore_settings(target) FROM index_steward.jobs WHERE id=$auto_job")" t
    same "$(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
        WHERE hypertable='public.auto_events'::regclass AND index::text LIKE '%bloom%'")" 0
    grep -q 'hypercore_rollback_automatic' "$tmp/server.log"
else
    feed_canary 4 .1 .1 .1
    worker
    for n in 2 3; do
        same "$(sql -c "SELECT reason||':'||(detail->>'last_observed_chunks') FROM index_steward.jobs WHERE id=$auto_job")" "hypercore_observing:$n"
        feed_canary 1 .95 .95 .95
        same "$(sql -c "SELECT reason||':'||(detail->>'canary_observation_reason') FROM index_steward.jobs WHERE id=$auto_job")" hypercore_observing:benefit_or_cost_budget
        feed_canary 4 .4 .4 .4
        worker
    done
    same "$(sql -c "SELECT state||':'||jsonb_array_length(detail->'completed_chunks') FROM index_steward.jobs WHERE id=$auto_job")" done:3
    same "$(sql -c "SELECT count(*) FROM index_steward.hypercore_batch_verification WHERE job_id=$auto_job")" 3
    [[ $(sql -c "EXPLAIN (ANALYZE) $auto_point") == *bloom1_contains* ]]
    [[ $(sql -c "EXPLAIN (ANALYZE) $auto_range") == *_ts_meta_v2_max_reading* ]]
fi
same "$(sql -c "$auto_point; $auto_range")" "$auto_before"
grep -q 'write_budget' "$tmp/server.log"
sql -c "UPDATE index_steward.policy SET allowed_tables=NULL,hypercore_auto=false"

if [[ -n ${PGIS_HYPERCORE_ROWS:-} ]]; then
    [[ $PGIS_HYPERCORE_ROWS =~ ^[1-9][0-9]*$ ]]
    distribution=${PGIS_HYPERCORE_DISTRIBUTION:-skewed}
    restarts=${PGIS_HYPERCORE_COLD_RESTARTS:-1}
    [[ $distribution == skewed || $distribution == uniform ]]
    [[ $restarts =~ ^([1-9]|1[0-9]|20)$ ]]
    sql -v rows="$PGIS_HYPERCORE_ROWS" -v distribution="$distribution" <<'SQL'
CREATE TABLE public.scale_events(ts timestamptz NOT NULL,device int NOT NULL,reading int NOT NULL,payload text);
SELECT create_hypertable('public.scale_events','ts',chunk_time_interval=>interval '1 day');
ALTER TABLE public.scale_events SET (timescaledb.enable_columnstore=true,timescaledb.orderby='ts');
INSERT INTO public.scale_events
SELECT '2025-01-01 UTC'::timestamptz+(i%16)*interval '1 day'+i*interval '1 millisecond',
       CASE WHEN :'distribution'='uniform' OR i%5=0 THEN i%128 ELSE 1 END, i::int, md5(i::text)
FROM generate_series(1,:rows) i;
SELECT compress_chunk(c) FROM show_chunks('public.scale_events',older_than=>'2025-01-13 UTC'::timestamptz) c;
ANALYZE public.scale_events;
UPDATE index_steward.policy SET hypercore_validate_batches=false,ddl_per_cycle=6,daily_limit=100;
SQL
    same "$(sql -c "SELECT count(*) FROM index_steward.timescale_storage('public.scale_events') WHERE storage='columnstore'")" 12
    same "$(sql -c "SELECT count(*) FROM index_steward.timescale_storage('public.scale_events') WHERE storage='rowstore'")" 4
    before_bytes=$(sql -c "SELECT hypertable_size('public.scale_events')")
    scale_measure() {
        local stage=$1 pass
        for ((pass=1; pass<=restarts; pass++)); do
            "$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -m fast -w restart >/dev/null
            python3 "$root/tests/hypercore-scale.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" \
                "$stage" "$tmp/scale-$stage-cold-$pass.json" cold
        done
        python3 "$root/tests/hypercore-scale.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" "$1" "$tmp/scale-$1.json" warm
    }
    scale_measure before
    sql -c "SELECT index_steward.queue_hypercore_sparse('public.scale_events','payload','reading')"
    worker
    rebuild=$(sql -c "SELECT index_steward.queue_hypercore_rebuild('public.scale_events')")
    for _ in {1..13}; do worker; done
    same "$(sql -c "SELECT state||':'||jsonb_array_length(detail->'completed_chunks') FROM index_steward.jobs WHERE id=$rebuild")" done:12
    after_bytes=$(sql -c "SELECT hypertable_size('public.scale_events')")
    scale_measure after
    python3 - "$tmp" "$PGIS_HYPERCORE_ROWS" "$before_bytes" "$after_bytes" "$distribution" <<'PY'
import json
import math
import os
import pathlib
import sys

directory = pathlib.Path(sys.argv[1])
before, after = (json.loads((directory / f'scale-{stage}.json').read_text()) for stage in ('before', 'after'))
for label, sample in before['samples'].items():
    assert sample['result'] == after['samples'][label]['result'], label
    print(f"{label}: concurrent P95 {sample['p95_ms']:.3f} -> {after['samples'][label]['p95_ms']:.3f} ms")
print('Mixed-storage insert P95 (rolled back): '
      f"{before['rolled_back_insert_p95_ms']:.3f} -> {after['rolled_back_insert_p95_ms']:.3f} ms")
print(f'Total relation bytes: {sys.argv[3]} -> {sys.argv[4]}')
cold = [json.loads(path.read_text()) for path in sorted(directory.glob('scale-*-cold-*.json'))]
for run in cold:
    for label, sample in run['samples'].items():
        assert sample['result'] == before['samples'][label]['result'], label
for label in before['samples']:
    values = [sorted(run['samples'][label]['plan']['Execution Time'] for run in cold if run['stage'] == stage)
              for stage in ('before', 'after')]
    if len(values[0]) > 1:
        first, last = (a[math.ceil(.95 * len(a)) - 1] for a in values)
        print(f'{label}: post-restart execution P95 {first:.3f} -> {last:.3f} ms ({len(values[0])} restarts)')
report = {'rows': int(sys.argv[2]), 'distribution': sys.argv[5], 'rowstore_chunks': 4, 'columnstore_chunks': 12,
          'before_bytes': int(sys.argv[3]), 'after_bytes': int(sys.argv[4]), 'runs': [before, after, *cold]}
destination = os.environ.get('PGIS_HYPERCORE_REPORT')
if destination:
    pathlib.Path(destination).write_text(json.dumps(report, indent=2), encoding='utf-8')
PY
fi
