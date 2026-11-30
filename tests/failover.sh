#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cfg=${1:?Pass pg_config}
bin=$("$cfg" --bindir)
lib=$("$cfg" --libdir)
mode=${2:-native}
size=${3:-smoke}
interrupt_phase=${PGIS_SCALE_INTERRUPT_PHASE:-early}
case "$interrupt_phase" in early|middle|late) ;; *) exit 2 ;; esac
large_resource=false
case "$size" in
    smoke|full) ;;
    resource) large_resource=true; minimum_gib=50; chunk_count=512; rows_per_chunk=53000 ;;
    resource-smoke) large_resource=true; minimum_gib=0; chunk_count=16; rows_per_chunk=128; minimum_free_mib=512 ;;
    resource100) large_resource=true; minimum_gib=100; chunk_count=1024; rows_per_chunk=53000; minimum_free_mib=$((450*1024)) ;;
    resource250) large_resource=true; minimum_gib=250; chunk_count=2048; rows_per_chunk=65000; minimum_free_mib=$((1100*1024)) ;;
    resource500) large_resource=true; minimum_gib=500; chunk_count=4096; rows_per_chunk=65000; minimum_free_mib=$((2200*1024)) ;;
    *) printf 'Unknown test size %s\n' "$size" >&2; exit 2 ;;
esac
if $large_resource; then
    if [[ $mode != scale || -z ${PGIS_LARGE_DATA_VOLUME:-} ]]; then
        printf '%s requires scale mode and a dedicated mounted test volume\n' "$size" >&2
        exit 2
    fi
    volume=$(realpath "$PGIS_LARGE_DATA_VOLUME")
    if [[ $volume == / || $volume == /home || $volume == /var || $volume == /tmp ||
          $(findmnt -rn -o TARGET --mountpoint "$volume") != "$volume" ]]; then
        printf '%s is not a dedicated mount point\n' "$volume" >&2
        exit 2
    fi
    if [[ $size != resource ]]; then
        # Both copies and the build reserve must fit on the dedicated test volume.
        # Reject bind mounts of the host filesystems as a source of extra capacity.
        for path in / /home /var/tmp; do
            if [[ $(stat -c %d "$volume") == "$(stat -c %d "$path")" ]]; then
                printf '%s uses the same filesystem as %s\n' "$volume" "$path" >&2
                exit 2
            fi
        done
        available=$(df -B1 --output=avail "$volume" | tail -1)
        required=$((minimum_free_mib * 1024 * 1024))
        if ((available < required)); then
            printf '%s requires %s bytes free on the dedicated volume, available %s\n' "$size" "$required" "$available" >&2
            exit 1
        fi
    fi
fi
preload=pg_stat_statements,pg_index_steward
if [[ $mode != native ]]; then preload=timescaledb,$preload; fi
tmp=$(mktemp -d /tmp/pgis-ha.XXXXXX)
primary="$tmp/primary"
standby="$tmp/standby"
if $large_resource; then
    primary=$(mktemp -d "$volume/pgis-resource.XXXXXX")/primary
    if [[ $size != resource ]]; then standby="${primary%/*}/standby"; fi
fi
cleanup() {
    rc=$?
    if ((rc)); then tail -n 30 "$tmp/primary.log" "$tmp/standby.log" "$tmp/interrupted-worker.log" >&2 || true; fi
    "$bin/pg_ctl" -D "$standby" -m fast stop >/dev/null 2>&1 || true
    "$bin/pg_ctl" -D "$primary" -m fast stop >/dev/null 2>&1 || true
    if $large_resource; then rm -rf -- "${primary%/*}"; fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
unset PGPORT PGUSER PGSERVICE PGOPTIONS PGHOSTADDR PGREQUIRESSL PGSSLMODE PGPASSFILE PGDATABASE
export PGDATABASE=postgres
export PGHOST="$tmp/main-sock"
mkdir "$PGHOST" "$tmp/standby-sock"
"$bin/initdb" -A trust -D "$primary" >/dev/null
cat >> "$primary/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$PGHOST'
shared_preload_libraries = '$preload'
timescaledb.telemetry_level = 'off'
timezone = 'UTC'
pg_index_steward.maintenance_window = '$(date -u -d "1 hour ago" +%H:%M)-$(date -u -d "1 hour" +%H:%M)'
EOF
if $large_resource; then
    cat >> "$primary/postgresql.conf" <<EOF
max_wal_size = '8GB'
wal_compression = on
autovacuum = off
max_locks_per_transaction = 512
pg_index_steward.maintenance_window = '$(date -u -d '15 minutes ago' +%H:%M)-$(date -u -d '45 minutes ago' +%H:%M)'
EOF
    if [[ $size == resource-smoke ]]; then
        printf "max_wal_size = '128MB'\nmin_wal_size = '32MB'\n" >> "$primary/postgresql.conf"
    fi
fi
"$bin/pg_ctl" -D "$primary" -l "$tmp/primary.log" -w start >/dev/null
sql() { "$bin/psql" -X -v ON_ERROR_STOP=1 -Atq "$@"; }
cycle() { python3 "$root/bin/pg-index-steward" --libpq "$lib/libpq.so.5" --once "$@"; }
check() { if [[ $1 != "$2" ]]; then printf 'expected %s, got %s\n' "$2" "$1" >&2; exit 1; fi; }
open_scale_window() {
    # Loading and copying the fixture can take hours. Open an executable
    # window before fault injection rather than consuming it during setup.
    local start end window
    start=$(date -u -d '15 minutes ago' +%H:%M)
    end=$(date -u -d '45 minutes ago' +%H:%M)
    window="$start-$end"
    sql -c "ALTER SYSTEM SET pg_index_steward.maintenance_window='$window'"
    check "$(sql -c 'SELECT pg_reload_conf()')" t
    for _ in {1..40}; do
        [[ $(sql -c 'SHOW pg_index_steward.maintenance_window') == "$window" ]] && return
        sleep .25
    done
    check "$(sql -c 'SHOW pg_index_steward.maintenance_window')" "$window"
}
sql <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_index_steward VERSION '1.0.0';
INSERT INTO index_steward.jobs(action,target,signature,detail) VALUES('create','pg_class'::regclass,'upgrade-fixture','{}');
ALTER EXTENSION pg_index_steward UPDATE;
CREATE TABLE public.mixed(id int, payload text);
INSERT INTO public.mixed SELECT i,repeat('a',200) FROM generate_series(1,30000) AS i;
ANALYZE public.mixed;
UPDATE index_steward.policy SET min_free_bytes=0;
SQL
check "$(sql -c "SELECT count(*) FROM index_steward.jobs WHERE signature='upgrade-fixture'")" 1
sql -c "DELETE FROM index_steward.jobs WHERE signature='upgrade-fixture'"
if [[ $mode == timescale ]]; then
    sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE TABLE public.events(ts timestamptz NOT NULL, device int);
SELECT create_hypertable('public.events','ts',chunk_time_interval=>interval '1 day');
INSERT INTO public.events SELECT '2026-01-01 UTC'::timestamptz+i*interval '30 seconds', i%100
  FROM generate_series(1,10000) i;
SQL
fi
if [[ $mode == scale ]]; then
    rows=64
    chunks=128
    if [[ $size == full ]]; then rows=50000; fi
    if $large_resource; then rows=$rows_per_chunk; chunks=$chunk_count; fi
    sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE TABLE public.events(ts timestamptz NOT NULL,device int NOT NULL,payload text);
ALTER TABLE public.events ALTER COLUMN payload SET STORAGE PLAIN;
SELECT create_hypertable('public.events','ts',chunk_time_interval=>interval '1 day');
SQL
    batch=$chunks
    if $large_resource; then batch=16; fi
    for ((first=0; first<chunks; first+=batch)); do
        last=$((first + batch - 1))
        sql -v rows="$rows" -v first="$first" -v last="$last" <<'SQL'
INSERT INTO public.events
SELECT '2025-01-01 UTC'::timestamptz+d*interval '1 day'+i*interval '1 second',
   i%1024,repeat(md5((i+d)::text),57)
FROM generate_series(:first,:last) d CROSS JOIN generate_series(1,:rows) i;
SQL
        if $large_resource; then printf 'Loaded %s/%s chunks\n' "$((last+1))" "$chunks"; fi
    done
    sql -c "SELECT sum(pg_relation_size(c)),count(*) FROM show_chunks('public.events') c"
    if [[ $size == full ]]; then
        check "$(sql -c "SELECT sum(pg_relation_size(c))>=10::bigint*1024*1024*1024 FROM show_chunks('public.events') c")" t
    fi
    if $large_resource; then
        bytes=$(sql -c "SELECT sum(pg_relation_size(c)) FROM show_chunks('public.events') c")
        ((bytes >= minimum_gib * 1024 * 1024 * 1024))
        check "$(sql -c "SELECT count(*) FROM show_chunks('public.events')")" "$chunks"
        if [[ $size == resource500 ]]; then
            # The estimate must leave headroom for storage and per-chunk work.
            sql -c "UPDATE index_steward.policy SET timescale_build_mib_per_second=16,ddl_timeout_seconds=43200"
        else
            sql -c "UPDATE index_steward.policy SET timescale_build_mib_per_second=128,ddl_timeout_seconds=14400"
        fi
        if [[ $size == resource-smoke ]]; then
            # The data guard must trigger while both servers can still allocate WAL.
            sql -c "UPDATE index_steward.policy SET min_free_bytes=125829120,
                timescale_min_wal_free_bytes=16777216,failover_grace_seconds=0"
        fi
        sql -c 'CHECKPOINT'
    fi
fi
if [[ $mode == hypercore ]]; then
    sql <<'SQL'
CREATE EXTENSION timescaledb;
CREATE TABLE public.telemetry(ts timestamptz NOT NULL, device int, reading int);
SELECT create_hypertable('public.telemetry','ts',chunk_time_interval=>interval '1 day');
ALTER TABLE public.telemetry SET (timescaledb.enable_columnstore=true,timescaledb.orderby='ts');
INSERT INTO public.telemetry SELECT '2026-01-01 UTC'::timestamptz+i*interval '60 seconds',i%100,i
  FROM generate_series(1,3000) i;
SELECT compress_chunk(c) FROM show_chunks('public.telemetry') c;
UPDATE index_steward.policy SET hypercore_changes=true;
SELECT index_steward.queue_hypercore_sparse('public.telemetry','device','reading');
SQL
    cycle
    sql -c "SELECT index_steward.queue_hypercore_rebuild('public.telemetry')"
    cycle
    check "$(sql -c "SELECT jsonb_array_length(detail->'completed_chunks') FROM index_steward.jobs WHERE detail->>'step'='rebuild'")" 1
fi
cycle --observe-only
if [[ $mode == native ]]; then sql <<'SQL'
INSERT INTO index_steward.jobs(action,target,signature,detail)
VALUES('create','public.mixed'::regclass,'promote-fixture',
       '{"schema":"public","table":"mixed","keys":["id"],"index":"pgis_mixed_ha","samples":[]}');
SQL
fi
"$bin/pg_basebackup" -D "$standby" -Xs -R -c fast -d "application_name=steward_reader"
cat >> "$standby/postgresql.conf" <<EOF
unix_socket_directories = '$tmp/standby-sock'
EOF
standby_wait=60
if $large_resource; then standby_wait=1800; fi
"$bin/pg_ctl" -D "$standby" -l "$tmp/standby.log" -t "$standby_wait" -w start >/dev/null
old_socket=$PGHOST
export PGHOST="$tmp/standby-sock"
check "$(sql -c 'SELECT pg_is_in_recovery()')" t
if [[ $mode == hypercore ]]; then
    export PGHOST="$old_socket"
    sql -c "SELECT drop_chunks('public.telemetry',older_than=>'2026-01-02 UTC'::timestamptz);
            INSERT INTO public.telemetry VALUES ('2026-01-02 03:45 UTC',1,-1),('2026-01-05 UTC',1,-2)"
    lsn=$(sql -c 'SELECT pg_current_wal_flush_lsn()')
    export PGHOST="$tmp/standby-sock"
    for _ in {1..100}; do
        [[ $(sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn") == t ]] && break
        sleep .1
    done
    check "$(sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn")" t
    cycle
    check "$(sql -c "SELECT state FROM index_steward.jobs WHERE detail->>'step'='rebuild'")" queued
    "$bin/pg_ctl" -D "$primary" -m immediate -w stop >/dev/null
    "$bin/pg_ctl" -D "$standby" -w promote >/dev/null
    cycle
    check "$(sql -c "SELECT jsonb_array_length(detail->'completed_chunks') FROM index_steward.jobs WHERE detail->>'step'='rebuild'")" 1
    sql -c "UPDATE index_steward.policy SET primary_epoch_at=now()-interval '301 seconds'"
    for _ in {1..3}; do cycle; done
    check "$(sql -c "SELECT state||':'||(detail->>'reconciled_retired_chunks') FROM index_steward.jobs WHERE detail->>'step'='rebuild'")" done:1
    check "$(sql -c 'SELECT count(*) FROM public.telemetry WHERE reading IN (-1,-2)')" 2
    check "$(sql -c "SELECT count(*) FROM timescaledb_information.chunk_columnstore_settings
        WHERE hypertable='public.telemetry'::regclass AND index::text LIKE '%bloom%'")" 2
    grep -q 'PG Index Steward .*"event":"hypercore_reconciled".*"reason":"timeline_changed"' "$tmp/standby.log"
    grep -q 'PG Index Steward .*"reason":"hypercore_rebuild_complete"' "$tmp/standby.log"
    printf 'Resumed a columnstore maintenance job on the promoted standby\n'
    exit 0
fi
if [[ $mode == scale ]]; then
    export PGHOST="$old_socket"
    sql -c "UPDATE index_steward.policy SET retry_limit=1"
    streaming="SELECT EXISTS(SELECT FROM pg_stat_replication
        WHERE application_name='steward_reader' AND state='streaming' AND replay_lsn IS NOT NULL)"
    for _ in {1..300}; do
        [[ $(sql -c "$streaming") == t ]] && break
        sleep .1
    done
    check "$(sql -c "$streaming")" t
    if $large_resource; then open_scale_window; fi
    job=$(sql -c "SELECT index_steward.queue_timescale_index('public.events',ARRAY['device','ts']::name[])")
    chain=$(sql -c "SELECT to_regclass('index_steward.steward_blocker_checks') IS NOT NULL")
    if [[ $chain == t && $size == smoke ]]; then
        sql -c "UPDATE index_steward.policy SET timescale_max_retained_wal_bytes=1048576;
                SELECT lsn FROM pg_create_physical_replication_slot('steward_held_wal',true)" >/dev/null
        sql -c "SELECT count(pg_logical_emit_message(false,'steward-slot',repeat('w',1048576))) FROM generate_series(1,4)" >/dev/null
        cycle
        check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$job")" queued:timescale_retained_wal
        cycle
        sleep 1.1
    fi
    if $large_resource; then
        original="SELECT count(*),min(ts) FROM public.events WHERE device=42 AND ts>='2025-01-05 UTC' AND ts<'2025-01-07 UTC'"
        expected=$(sql -c "$original")
        free=$(df -B1 --output=avail "$primary" | tail -1)
        guard=$(sql -c "SELECT greatest(min_free_bytes,2*$bytes) FROM index_steward.policy")
        slack=$((free - guard))
        # Keep room for PostgreSQL bookkeeping while forcing the data guard to fail.
        if ((slack > 0)); then fallocate -l "$((slack + guard/16))" "$primary.filler"; fi
        cycle
        check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$job")" queued:disk_headroom
        sql -c "SELECT detail->'resource_check' FROM index_steward.jobs WHERE id=$job"
        rm -f -- "$primary.filler"
        sleep 1.1
        if [[ $size == resource500 || $size == resource-smoke ]]; then
            # Block DDL at the root without blocking the read-only inventory.
            coproc resource_locker { sql; }
            lock_pid=$resource_locker_PID
            exec {lock_in}>&"${resource_locker[1]}" {lock_out}<&"${resource_locker[0]}"
            printf '%s\n' 'BEGIN;' 'LOCK TABLE ONLY public.events IN SHARE UPDATE EXCLUSIVE MODE;' "SELECT 'locked';" >&"$lock_in"
            read -r -t 10 -u "$lock_out" locked
            check "$locked" locked
            cycle
            check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$job")" queued:55P03
            printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_in"
            wait "$lock_pid"
            sleep 1.1
        fi
    fi
    PGHOST="$tmp/standby-sock" sql -c "SELECT pg_wal_replay_pause()" >/dev/null
    replay_paused="SELECT pg_get_wal_replay_pause_state()='paused'"
    for _ in {1..300}; do
        [[ $(PGHOST="$tmp/standby-sock" sql -c "$replay_paused") == t ]] && break
        sleep .1
    done
    check "$(PGHOST="$tmp/standby-sock" sql -c "$replay_paused")" t
    sql -c "SELECT count(pg_logical_emit_message(false,'steward-scale',repeat('w',1048576))) FROM generate_series(1,72);
            SELECT 1"
    if ! $large_resource; then sql -c "SELECT drop_chunks('public.events',older_than=>'2025-01-02 UTC'::timestamptz)"; fi
    check "$(sql -c "SELECT EXISTS(SELECT FROM pg_stat_replication WHERE application_name='steward_reader'
        AND pg_wal_lsn_diff(pg_current_wal_lsn(),replay_lsn)>67108864)")" t
    if [[ $chain == t && $size == smoke ]]; then
        sql -c "SELECT pg_drop_replication_slot('steward_held_wal')"
    fi
    if ! $large_resource; then
        cat >"$tmp/events.sql" <<'EOF'
SELECT count(*) FROM public.events WHERE ts >= '2025-01-03 UTC' AND ts < '2025-01-04 UTC' AND device=12;
INSERT INTO public.events VALUES ('2025-05-10 UTC',-1,'new'), ('2025-01-03 UTC',-1,'late');
EOF
        "$bin/pgbench" -n -c 2 -j 2 -R 4 -T 10 -f "$tmp/events.sql" >"$tmp/bench.log" 2>&1 &
        load_pid=$!
    fi
    cycle
    check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$job")" queued:replication_lag
    if [[ $chain == t && $size == smoke ]]; then
        grep -q '"event":"blocker_changed".*"reason":"timescale_retained_wal->replication_lag"' "$tmp/primary.log"
    fi
    if ! $large_resource; then wait "$load_pid"; fi
    PGHOST="$tmp/standby-sock" sql -c "SELECT pg_wal_replay_resume()" >/dev/null
    lsn=$(sql -c 'SELECT pg_current_wal_flush_lsn()')
    export PGHOST="$tmp/standby-sock"
    for _ in {1..300}; do
        [[ $(sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn") == t ]] && break
        sleep .1
    done
    check "$(sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn")" t
    if $large_resource; then
        export PGHOST="$old_socket"
        if [[ $size == resource-smoke ]]; then
            # Recycle WAL from the delay injection before admitting the next build.
            sql -c 'CHECKPOINT'
            free=$(df -B1 --output=avail "$primary" | tail -1)
            required=$(sql -c 'SELECT min_free_bytes+timescale_min_wal_free_bytes FROM index_steward.policy')
            check "$((free >= required))" 1
        fi
        sleep 1.1
        committed_chunks=0
        validation_log="$tmp/primary.log"
        if [[ $size == resource500 || $size == resource-smoke ]]; then
            # Interrupt real DDL after it has committed a subset of child indexes.
            case "$interrupt_phase" in
                early) position=$((chunks / 4)) ;;
                middle) position=$((chunks / 2)) ;;
                late) position=$((chunks - chunks / 8)) ;;
            esac
            chunk=$(sql -c "SELECT c FROM show_chunks('public.events') c ORDER BY c::oid OFFSET $position LIMIT 1")
            prior_index=$(sql -c "SELECT indexrelid FROM pg_index WHERE indrelid='public.events'::regclass AND indisvalid")
            [[ $prior_index =~ ^[0-9]+$ ]]
            coproc chunk_locker { sql; }
            lock_pid=$chunk_locker_PID
            exec {lock_in}>&"${chunk_locker[1]}" {lock_out}<&"${chunk_locker[0]}"
            printf '%s\n' 'BEGIN;' "LOCK $chunk IN SHARE UPDATE EXCLUSIVE MODE;" "SELECT 'locked';" >&"$lock_in"
            read -r -t 10 -u "$lock_out" locked
            check "$locked" locked
            # Keep the DDL observable while the test polls for the chunk lock.
            python3 "$root/tests/timescale-interrupt.py" "$root/bin/pg-index-steward" "$lib/libpq.so.5" \
                >"$tmp/interrupted-worker.log" 2>&1 &
            worker_pid=$!
            deadline=$((SECONDS+43200))
            victim=''
            while ((SECONDS < deadline)) && kill -0 "$worker_pid" 2>/dev/null; do
                victim=$(sql -c "SELECT a.pid FROM pg_stat_activity a JOIN pg_locks l USING(pid)
                    WHERE a.application_name='pg-index-steward' AND a.query LIKE 'CREATE INDEX %'
                    AND NOT l.granted AND l.relation='$chunk'::regclass")
                [[ -z $victim ]] || break
                sleep .2
            done
            if [[ ! $victim =~ ^[0-9]+$ ]]; then
                sql -c "SELECT state,reason,detail->'resource_check' FROM index_steward.jobs WHERE id=$job" >&2
                printf 'The interrupted build did not reach the target chunk lock\n' >&2
                exit 1
            fi
            check "$(sql -c "SELECT pg_terminate_backend($victim,5000)")" t
            wait "$worker_pid" || true
            check "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$job")" running
            interrupted_index=$(sql -c "SELECT detail->>'index' FROM index_steward.jobs WHERE id=$job")
            committed_chunks=$(sql -c "SELECT count(*) FROM pg_class c JOIN pg_index i ON i.indexrelid=c.oid
                JOIN pg_inherits h ON h.inhrelid=i.indrelid
                WHERE h.inhparent='public.events'::regclass AND right(c.relname,length('$interrupted_index'))='$interrupted_index'")
            check "$committed_chunks" "$position"
            printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_in"
            wait "$lock_pid"
            lsn=$(sql -c 'SELECT pg_current_wal_flush_lsn()')
            export PGHOST="$tmp/standby-sock"
            deadline=$((SECONDS+1800))
            while ((SECONDS < deadline)); do
                [[ $(sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn") == t ]] && break
                sleep 1
            done
            check "$(sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn")" t
            "$bin/pg_ctl" -D "$primary" -m immediate -w stop >/dev/null
            test ! -S "$old_socket/.s.PGSQL.5432" || ! PGHOST="$old_socket" "$bin/pg_isready" >/dev/null
            "$bin/pg_ctl" -D "$standby" -w promote >/dev/null
            check "$(sql -c 'SELECT pg_is_in_recovery()')" f
            open_scale_window
            validation_log="$tmp/standby.log"
        fi
        recover_wait=1800
        if [[ $size == resource500 ]]; then recover_wait=$((43200+1800)); fi
        deadline=$((SECONDS+recover_wait))
        while ((SECONDS < deadline)); do
            cycle
            state=$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$job")
            [[ $state == done ]] && break
            check "$state" queued
            sleep 2
        done
        check "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$job")" "done:$chunks"
        check "$(sql -c "SELECT indisvalid FROM pg_index WHERE indexrelid=(SELECT (detail->'owned_index'->>'oid')::oid FROM index_steward.jobs WHERE id=$job)")" t
        check "$(sql -c "$original")" "$expected"
        if ((committed_chunks > 0)); then
            check "$(sql -c "SELECT indisvalid FROM pg_index WHERE indexrelid=$prior_index")" t
            check "$(sql -c "SELECT to_regclass(format('public.%I','$interrupted_index')) IS NULL")" t
            check "$(sql -c "SELECT count(*) FROM pg_index WHERE indrelid='public.events'::regclass AND indisvalid")" 2
            check "$(sql -c "SELECT index_steward.timescale_recovery_evidence($job)
                ->'last_interruption'->'coverage'->>'indexed'")" "$committed_chunks"
            check "$(sql -c "SELECT (e->'last_promotion'->>'from_epoch' <> e->'last_promotion'->>'to_epoch')
                FROM index_steward.timescale_recovery_evidence($job) AS e")" t
            grep -q '"event":"timescale_reconciled".*"reason":"timeline_changed"' "$validation_log"
        fi
        grep -q '"event":"blocker_cleared".*"reason":"replication_lag"' "$tmp/primary.log"
        if [[ -n ${PGIS_SCALE_REPORT:-} ]]; then
            sql -c "SELECT json_build_object('heap_bytes',$bytes,'chunks',$chunks,'job_id',id,'state',state,
                'coverage',detail->'coverage','build_seconds',detail->'build_elapsed_seconds',
                'interrupted_after_chunks',$committed_chunks,'interruption_phase','$interrupt_phase',
                'interrupted_build',detail->'last_interrupted_build',
                'failover_reconciliation',detail->'last_failover_reconciliation','promoted',$((committed_chunks > 0))=1,
                'original_query_verified',true,'root_index_valid',true)
                FROM index_steward.jobs WHERE id=$job" > "$PGIS_SCALE_REPORT"
        fi
        printf 'Recovered job %s with all %s chunks and %s heap bytes\n' "$job" "$chunks" "$bytes"
        exit 0
    fi
    "$bin/pg_ctl" -D "$primary" -m immediate -w stop >/dev/null
    test ! -S "$old_socket/.s.PGSQL.5432" || ! PGHOST="$old_socket" "$bin/pg_isready" >/dev/null
    "$bin/pg_ctl" -D "$standby" -w promote >/dev/null
    cycle
    check "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$job")" queued
    sql -c "UPDATE index_steward.policy SET primary_epoch_at=now()-interval '301 seconds'"
    before=$(sql -c "SELECT count(*) FROM public.events WHERE device=-1")
    [[ $before -gt 0 ]]
    cycle
    check "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$job")" done:128
    check "$(sql -c "SELECT count(*) FROM public.events WHERE device=-1")" "$before"
    check "$(sql -c "SELECT indisvalid FROM pg_index WHERE indexrelid=(SELECT (detail->'owned_index'->>'oid')::oid FROM index_steward.jobs WHERE id=$job)")" t
    printf 'Completed the same blocked index job on the fenced standby with all 128 current chunks (%s)\n' "$size"
    exit 0
fi
if [[ $mode == timescale ]]; then
    export PGHOST="$old_socket"
    for _ in {1..100}; do
        [[ $(sql -c "SELECT EXISTS(SELECT FROM pg_stat_replication WHERE state='streaming' AND replay_lsn IS NOT NULL)") == t ]] && break
        sleep .1
    done
    check "$(sql -c "SELECT EXISTS(SELECT FROM pg_stat_replication WHERE state='streaming' AND replay_lsn IS NOT NULL)")" t
    lag_job=$(sql -c "UPDATE index_steward.policy SET retry_limit=1; SELECT index_steward.queue_timescale_index('public.events',ARRAY['device']::name[],'brin')")
    PGHOST="$tmp/standby-sock" sql -c "SELECT pg_wal_replay_pause()" >/dev/null
    sql -c "SELECT count(pg_logical_emit_message(false,'steward-fixture',repeat('w',1048576))) FROM generate_series(1,72)" >/dev/null
    cycle
    check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE id=$lag_job")" queued:replication_lag
    check "$(sql -c "SELECT kind FROM index_steward.alerts() WHERE job_id=$lag_job")" retry_threshold
    PGHOST="$tmp/standby-sock" sql -c "SELECT pg_wal_replay_resume()" >/dev/null
    caught_up="SELECT EXISTS(SELECT FROM pg_stat_replication WHERE state='streaming' AND pg_wal_lsn_diff(pg_current_wal_lsn(),replay_lsn)<1048576)"
    for _ in {1..100}; do
        [[ $(sql -c "$caught_up") == t ]] && break
        sleep .1
    done
    check "$(sql -c "$caught_up")" t
    sleep 1.1
    cycle
    check "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$lag_job")" done:4
    grep -q 'PG Index Steward .*"event":"blocker_cleared".*"reason":"replication_lag"' "$tmp/primary.log"
    sql -c "SELECT format('DROP INDEX public.%I',detail->>'index') FROM index_steward.jobs WHERE id=$lag_job" | sql
    if [[ $(sql -c "SELECT count(*) FROM information_schema.columns WHERE table_schema='index_steward' AND table_name='policy' AND column_name='timescale_replica_retirement'") == 1 ]]; then
        cat > "$tmp/services.conf" <<EOF
[steward_reader]
host=$tmp/standby-sock
dbname=postgres
EOF
        export PGSERVICEFILE="$tmp/services.conf"
        retire_job=$(sql -c "SELECT index_steward.queue_timescale_index('public.events',ARRAY['device']::name[])")
        cycle
        check "$(sql -c "SELECT state FROM index_steward.jobs WHERE id=$retire_job")" done
        retiring=$(sql -c "SELECT detail->'owned_index'->>'oid' FROM index_steward.jobs WHERE id=$retire_job")
        lsn=$(sql -c 'SELECT pg_current_wal_flush_lsn()')
        for _ in {1..100}; do
            [[ $(PGHOST="$tmp/standby-sock" sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn") == t ]] && break
            sleep .1
        done
        check "$(PGHOST="$tmp/standby-sock" sql -c "SELECT pg_last_wal_replay_lsn()>='$lsn'::pg_lsn")" t
        sql -c "UPDATE index_steward.policy SET timescale_replica_retirement=true,replica_services=ARRAY['steward_reader']"
        cycle --observe-only
        check "$(sql -c "SELECT count(*) FROM index_steward.replica_usage WHERE service='steward_reader' AND index_oid=$retiring")" 1
        sql -c "UPDATE index_steward.timescale_usage SET observed_at=now()-interval '2 minutes',idle_since=now()-interval '61 days' WHERE build_job=$retire_job;
                UPDATE index_steward.replica_usage SET idle_since=now()-interval '61 days' WHERE service='steward_reader'"
        PGHOST="$tmp/standby-sock" sql -c "SET enable_seqscan=off; SELECT count(*) FROM public.events WHERE device=1" >/dev/null
        sleep 1.1
        cycle
        check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE action='drop' AND target=$retiring")" queued:replica_usage_unverified
        sql -c "UPDATE index_steward.replica_usage SET idle_since=now()-interval '61 days' WHERE service='steward_reader';
                UPDATE index_steward.jobs SET next_attempt_at=now() WHERE action='drop' AND target=$retiring"
        cycle
        check "$(sql -c "SELECT state||':'||reason FROM index_steward.jobs WHERE action='drop' AND target=$retiring")" done:idle
        sql -c "UPDATE index_steward.policy SET timescale_replica_retirement=false,replica_services='{}'"
    fi
    job=$(sql -c "SELECT index_steward.queue_timescale_index('public.events',ARRAY['device','ts']::name[])")
    chunk=$(sql -c "SELECT show_chunks('public.events') LIMIT 1")
    coproc locker { sql; }
    pid=$locker_PID
    exec {lock_input}>&"${locker[1]}" {lock_output}<&"${locker[0]}"
    printf '%s\n' 'BEGIN;' "LOCK $chunk IN SHARE UPDATE EXCLUSIVE MODE;" "SELECT 'locked';" >&"$lock_input"
    read -r -t 10 -u "$lock_output" locked
    check "$locked" locked
    cycle
    check "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=$job")" 55P03
    printf '%s\n' 'ROLLBACK;' '\q' >&"$lock_input"
    wait "$pid"
    sql -c "UPDATE index_steward.jobs SET next_attempt_at=now() WHERE id=$job"
    wal=$(sql -c 'SELECT pg_current_wal_flush_lsn()')
    export PGHOST="$tmp/standby-sock"
    for _ in {1..100}; do
        [[ $(sql -c "SELECT pg_last_wal_replay_lsn()>='$wal'::pg_lsn") == t ]] && break
        sleep .1
    done
    check "$(sql -c "SELECT pg_last_wal_replay_lsn()>='$wal'::pg_lsn")" t
    cycle
    check "$(sql -c "SELECT state||':'||attempts FROM index_steward.jobs WHERE id=$job")" queued:1
    "$bin/pg_ctl" -D "$primary" -m immediate -w stop >/dev/null
    "$bin/pg_ctl" -D "$standby" -w promote >/dev/null
    cycle
    check "$(sql -c "SELECT state||':'||attempts FROM index_steward.jobs WHERE id=$job")" queued:1
    grep -q 'PG Index Steward .*"reason":"failover_grace"' "$tmp/standby.log"
    sql -c "UPDATE index_steward.policy SET primary_epoch_at=now()-interval '301 seconds'"
    cycle
    check "$(sql -c "SELECT reason FROM index_steward.jobs WHERE id=$job")" timescale_rebuild
    cycle
    check "$(sql -c "SELECT state||':'||(detail->'coverage'->>'indexed') FROM index_steward.jobs WHERE id=$job")" done:4
    grep -q 'PG Index Steward .*"event":"timescale_reconciled".*"reason":"timeline_changed"' "$tmp/standby.log"
    printf 'Replayed and rebuilt a partial hypertable index after fenced promotion\n'
    exit 0
fi
cycle
check "$(sql -c "SELECT state FROM index_steward.jobs WHERE signature='promote-fixture'")" queued
# Simulate a fenced former primary. The extension does not fence hosts.
"$bin/pg_ctl" -D "$primary" -m immediate -w stop >/dev/null
test ! -S "$old_socket/.s.PGSQL.5432" || ! PGHOST="$old_socket" "$bin/pg_isready" >/dev/null
"$bin/pg_ctl" -D "$standby" -w promote >/dev/null
check "$(sql -c 'SELECT pg_is_in_recovery()')" f
cycle
check "$(sql -c "SELECT state FROM index_steward.jobs WHERE signature='promote-fixture'")" queued
grep -q 'PG Index Steward .*"event":"primary_epoch_changed"' "$tmp/standby.log"
grep -q 'PG Index Steward .*"reason":"failover_grace"' "$tmp/standby.log"
# Advance just the persisted grace timestamp in this disposable test cluster.
sql -c "UPDATE index_steward.policy SET primary_epoch_at=now()-interval '301 seconds'"
cycle
check "$(sql -c "SELECT state||':'||attempts FROM index_steward.jobs WHERE signature='promote-fixture'")" done:1
check "$(sql -c "SELECT indisvalid FROM pg_index WHERE indexrelid='public.pgis_mixed_ha'::regclass")" t
cat > "$tmp/mixed.sql" <<'EOF'
\set id random(1, 30000)
SELECT payload FROM public.mixed WHERE id = :id;
UPDATE public.mixed SET payload = repeat('b',200) WHERE id = :id;
EOF
"$bin/pgbench" -n -c 2 -j 2 -T 5 -f "$tmp/mixed.sql" > "$tmp/bench.log" &
workload=$!
for _ in {1..4}; do cycle; sleep 1; done
wait "$workload"
check "$(sql -c "SELECT count(*) FROM index_steward.attempts a JOIN index_steward.jobs j ON j.id=a.job_id WHERE j.signature='promote-fixture'")" 1
printf 'Upgrade, fenced failover, and concurrent read/write smoke test passed\n'
