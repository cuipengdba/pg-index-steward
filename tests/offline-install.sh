#!/usr/bin/env bash
set -euo pipefail
archive=${1:?Pass a verified release archive}
cfg=${2:?Pass the isolated PostgreSQL pg_config}
owner=${3:?Pass the non-root PostgreSQL OS user}
bin=$("$cfg" --bindir)
tmp=$(mktemp -d /tmp/pgis-offline.XXXXXX)
as_pg=(runuser -u "$owner" --)
cleanup() {
    "${as_pg[@]}" "$bin/pg_ctl" -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
chown "$owner" "$tmp"
"${as_pg[@]}" "$bin/initdb" -A trust --no-locale -D "$tmp/data" >/dev/null
"${as_pg[@]}" mkdir "$tmp/socket"
printf "listen_addresses=''\nunix_socket_directories='%s/socket'\n" "$tmp" >>"$tmp/data/postgresql.conf"
mkdir "$tmp/bundle"
tar -xzf "$archive" --strip-components=1 -C "$tmp/bundle"
expected=$(sed -nE "s/^default_version = '([^']+)'$/\1/p" "$tmp/bundle/pg_index_steward.control")
for _ in 1 2; do
    bash "$tmp/bundle/install.sh" --pg-config "$cfg" --data-dir "$tmp/data" --pg-user "$owner" --no-service
done
test "$(grep -c '^# BEGIN PG INDEX STEWARD$' "$tmp/data/postgresql.conf")" -eq 1
"${as_pg[@]}" "$bin/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" -w start >/dev/null
sql() { "${as_pg[@]}" "$bin/psql" -X -Atq -v ON_ERROR_STOP=1 -h "$tmp/socket" -d postgres "$@"; }
sql -c 'CREATE EXTENSION pg_stat_statements; CREATE EXTENSION pg_index_steward;'
test "$(sql -c "SELECT extversion FROM pg_extension WHERE extname='pg_index_steward'")" = "$expected"
test "$(sql -c "SELECT auto_create||','||maintenance_window||','||auto_drop_existing||','||auto_drop_managed
    FROM index_steward.settings()")" = 'true,23:00-06:00,false,true'
if [[ $expected == 3.40.0 ]]; then
    sql -c 'CREATE DATABASE upgrade_fixture'
    "${as_pg[@]}" "$bin/psql" -X -Atq -v ON_ERROR_STOP=1 -h "$tmp/socket" -d upgrade_fixture <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward VERSION '3.30.0';
UPDATE index_steward.policy SET timescale_discovery='execute';
CREATE TABLE public.events(ts timestamptz);
INSERT INTO index_steward.jobs(action,target,signature,detail,reason)
VALUES ('create','public.events'::regclass,'offline-fixture','{"timescale":true}','replication_lag');
ALTER EXTENSION pg_index_steward UPDATE TO '3.40.0';
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM index_steward.jobs WHERE signature='offline-fixture'
                    AND state='queued' AND reason='replication_lag') OR
       NOT EXISTS (SELECT FROM index_steward.policy WHERE timescale_discovery='execute' AND NOT auto_covering_indexes)
    THEN RAISE EXCEPTION 'Offline upgrade did not preserve the queue and policy'; END IF;
END $$;
SQL
fi
printf 'Offline bundle %s installed and started on %s\n' "$expected" "$(uname -m)"
