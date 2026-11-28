#!/usr/bin/env bash
set -euo pipefail
version=$(curl -fsSL --retry 2 https://api.github.com/repos/timescale/timescaledb/releases/latest |
    python3 -c 'import json,sys; r=json.load(sys.stdin); assert not r["prerelease"] and not r["draft"]; print(r["tag_name"])')
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
cmake=$(curl -fsSL --retry 2 "https://raw.githubusercontent.com/timescale/timescaledb/$version/CMakeLists.txt")
# A declared support range that includes 19 is a candidate for the default-build test.
# Unknown upstream formats remain visible so they can be reviewed.
supported=$(python3 -c '
import re, sys
source = sys.stdin.read()
limits = re.findall(r"PG_VERSION_MAJOR\}\s+GREATER\s+\"?(\d+)", source)
if not limits:
    raise SystemExit("Cannot determine the upstream PostgreSQL support range")
print(str(int(limits[0]) >= 19).lower())
' <<< "$cmake")
printf 'TimescaleDB %s default build includes PG19: %s\n' "$version" "$supported"
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    printf 'version=%s\nsupported=%s\n' "$version" "$supported" >> "$GITHUB_OUTPUT"
fi
