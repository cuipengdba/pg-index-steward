#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
pg_config=${1:?Pass the isolated pg_config}
scratch=$(realpath "${2:?Pass a private writable test directory}")
matrix_id=${3:?Pass a unique benchmark ID}
[[ $matrix_id =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,35}$ ]]
[[ $(id -u) != 0 && -O $scratch && $(stat -c %a "$scratch") == 700 ]]
export PGIS_HYPERCORE_ROWS=${PGIS_HYPERCORE_ROWS:-100000000}
export PGIS_HYPERCORE_CHUNKS=${PGIS_HYPERCORE_CHUNKS:-64}
export PGIS_HYPERCORE_COLUMN_CHUNKS=${PGIS_HYPERCORE_COLUMN_CHUNKS:-48}
export PGIS_HYPERCORE_CLIENTS=${PGIS_HYPERCORE_CLIENTS:-2}
export PGIS_HYPERCORE_TRIALS=${PGIS_HYPERCORE_TRIALS:-100}
export PGIS_HYPERCORE_QUERY=''
unset PGIS_HYPERCORE_STOP_AFTER
exec 9>"$scratch/$matrix_id.lock"
flock -n 9 || { echo 'This Hypercore matrix is in use' >&2; exit 1; }
revision=$(sha256sum "$root/tests/hypercore-large.sh" "$root/tests/hypercore-scale.py" \
    "$root/tests/hypercore_checkpoint.py" "$root/bin/pg-index-steward" | cut -d ' ' -f1 | sha256sum | cut -d ' ' -f1)
matrix="${matrix_id}-matrix"
mkdir -m 0700 -p -- "$scratch/$matrix"
[[ ! -L $scratch/$matrix && -O $scratch/$matrix && $(stat -c %a "$scratch/$matrix") == 700 ]]
python3 "$root/tests/hypercore_checkpoint.py" manifest "$scratch/$matrix/manifest.json" 1 \
    "$revision" "$("$pg_config" --version)" "$PGIS_HYPERCORE_ROWS" "$PGIS_HYPERCORE_CHUNKS" \
    "$PGIS_HYPERCORE_COLUMN_CHUNKS" 'skewed,uniform' 'bloom,minmax,layout' \
    "$PGIS_HYPERCORE_CLIENTS" "$PGIS_HYPERCORE_TRIALS" all
reports=()
for distribution in skewed uniform; do
    for optimization in bloom minmax layout; do
        run="$matrix_id-$distribution-$optimization"
        report="$scratch/$run.json"
        if [[ ! -f $report ]]; then
            PGIS_HYPERCORE_RUN_ID="$run" PGIS_HYPERCORE_DISTRIBUTION="$distribution" \
                PGIS_HYPERCORE_OPTIMIZATION="$optimization" \
                bash "$root/tests/hypercore-large.sh" "$pg_config" "$scratch" "$report" 9>&-
        fi
        reports+=("$report")
    done
done
python3 "$root/tests/hypercore-matrix.py" "$scratch/$matrix_id-summary.json" "${reports[@]}"
