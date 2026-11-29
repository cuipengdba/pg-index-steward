#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
pg_config=${1:?Pass the isolated pg_config}
scratch=$(mktemp -d "${2:-/tmp}/pgis-hc-resume.XXXXXXXX")
trap 'rc=$?; if ((rc)); then tail -35 "$scratch/run.log" >&2; fi; rm -rf -- "$scratch"' EXIT
export PGIS_HYPERCORE_ROWS=48000 PGIS_HYPERCORE_CHUNKS=4 PGIS_HYPERCORE_COLUMN_CHUNKS=3
export PGIS_HYPERCORE_CLIENTS=2 PGIS_HYPERCORE_TRIALS=5 PGIS_HYPERCORE_QUERY=equality
export PGIS_TEST_DISK_FLOOR_BYTES=1073741824 PGIS_HYPERCORE_RUN_ID=regression
fixture="$scratch/pgis-resume-$PGIS_HYPERCORE_RUN_ID"
run() { bash "$root/tests/hypercore-large.sh" "$pg_config" "$scratch" "$scratch/report.json" >> "$scratch/run.log" 2>&1; }
paused() {
    local rc=0
    "$@" || rc=$?
    if ((rc != 75)); then printf 'Expected benchmark pause, exit status %s\n' "$rc" >&2; return 1; fi
    [[ ! -f $fixture/data/postmaster.pid ]]
}
# Invoke the benchmark in separate processes, including its private PostgreSQL restart.
PGIS_HYPERCORE_STOP_AFTER=load:2 paused run
[[ $(grep -c '^Loaded chunk ' "$scratch/run.log") == 2 ]]
PGIS_TEST_DISK_FLOOR_BYTES=999999999999999 paused run
grep -q 'benchmark paused: disk free' "$scratch/run.log"
PGIS_HYPERCORE_STOP_AFTER=sample:equality:8 paused run
[[ $(grep -c '^Loaded chunk ' "$scratch/run.log") == 4 ]]
cp "$fixture/before-samples.json" "$scratch/saved-samples.json"
run
[[ $(grep -c '^Loaded chunk ' "$scratch/run.log") == 4 ]]
python3 - "$scratch" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
saved = json.loads((root / 'saved-samples.json').read_text())['samples']['equality']
report = json.loads((root / 'report.json').read_text())
before = report['runs']['before_warm']['samples']['equality']
after = report['runs']['after_warm']['samples']['equality']
assert report['rows'] == 48000 and report['columnstore_chunks'] == 3
assert len(saved['durations']) == 8 and len(before['durations']) == len(after['durations']) == 10
assert before['durations'][:8] == saved['durations']
assert before['result'] == saved['result'] == after['result']
PY
printf 'Resumed after two committed chunks, disk pressure, and eight recorded query samples\n'
