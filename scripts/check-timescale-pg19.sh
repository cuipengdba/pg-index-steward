#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
curl -fsSL --retry 2 https://api.github.com/repos/timescale/timescaledb/releases/latest > "$scratch/release.json"
version=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' < "$scratch/release.json")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
curl -fsSL --retry 2 "https://raw.githubusercontent.com/timescale/timescaledb/$version/CMakeLists.txt" > "$scratch/CMakeLists.txt"
curl -fsSL --retry 2 https://www.tigerdata.com/docs/get-started/timescaledb-supported-platforms > "$scratch/matrix.html"
python3 "$root/check-timescale-pg19.py" "$scratch/release.json" "$scratch/CMakeLists.txt" "$scratch/matrix.html" > "$scratch/report.json"
cat "$scratch/report.json"
if [[ -n ${PGIS_PG19_REPORT:-} ]]; then cp "$scratch/report.json" "$PGIS_PG19_REPORT"; fi
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    printf 'version=%s\nstatus=%s\n' "$version" "$(python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])' < "$scratch/report.json")" >> "$GITHUB_OUTPUT"
fi
