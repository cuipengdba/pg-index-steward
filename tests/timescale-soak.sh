#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Pass the private PG18 pg_config with TimescaleDB 2.32.1}
volume=${2:?Pass a dedicated mounted tmpfs owned by the test user}
results=${3:?Pass an empty results directory}
duration=${PGIS_SOAK_SECONDS:-172800}
interval=${PGIS_SOAK_INTERVAL:-1800}
[[ $duration =~ ^[1-9][0-9]*$ && $interval =~ ^[1-9][0-9]*$ ]]
include_resource_chain=${PGIS_SOAK_RESOURCE_CHAIN:-0}
[[ $include_resource_chain == 0 || $include_resource_chain == 1 ]]
[[ $(findmnt -rn -o FSTYPE --mountpoint "$volume") == tmpfs ]]
mkdir -- "$results"
started=$SECONDS
round=0
printf 'round\tcase\telapsed_seconds\tcase_seconds\tstatus\n' >"$results/events.tsv"
run_case() {
    local name=$1
    shift
    local begin=$SECONDS status=pass
    "$@" >"$results/$round-$name.log" 2>&1 || status=fail
    printf '%s\t%s\t%s\t%s\t%s\n' "$round" "$name" "$((SECONDS-started))" "$((SECONDS-begin))" "$status" >>"$results/events.tsv"
    [[ $status == pass ]]
}
while :; do
    ((round+=1))
    run_case lock_disk env PGIS_DISK_FIXTURE="$volume" bash "$root/tests/timescale-matrix.sh" "$cfg" 2.32.1 OFF
    run_case interruption bash "$root/tests/timescale-large.sh" "$cfg"
    run_case replay_promotion bash "$root/tests/failover.sh" "$cfg" scale
    if [[ $include_resource_chain == 1 ]]; then
        run_case resource_chain env PGIS_LARGE_DATA_VOLUME="$volume" \
            PGIS_SCALE_REPORT="$results/$round-resource-chain.json" \
            bash "$root/tests/failover.sh" "$cfg" scale resource-smoke
    fi
    elapsed=$((SECONDS-started))
    if ((elapsed >= duration)); then
        printf 'rounds=%s\nelapsed_seconds=%s\ncase_failures=0\n' "$round" "$elapsed" >"$results/completed"
        break
    fi
    sleep "$((interval < duration-elapsed ? interval : duration-elapsed))"
done
