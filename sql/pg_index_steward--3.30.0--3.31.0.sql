ALTER TABLE index_steward.jobs ADD COLUMN execution_pid integer;
ALTER TABLE index_steward.jobs ADD COLUMN execution_backend_start timestamptz;

CREATE FUNCTION index_steward.timescale_build_snapshot(target_oid oid, root_name text)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
    result jsonb;
BEGIN
    IF root_name IS NULL THEN
        RETURN NULL;
    END IF;
    IF to_regclass('_timescaledb_catalog.chunk_index') IS NOT NULL THEN
        EXECUTE $query$
            SELECT jsonb_build_object('chunks',count(*),'indexed',count(*) FILTER (WHERE EXISTS (
                SELECT FROM _timescaledb_catalog.chunk ch
                JOIN _timescaledb_catalog.chunk_index m ON m.chunk_id=ch.id AND m.hypertable_id=ch.hypertable_id
                JOIN pg_index ix ON ix.indrelid=c.oid AND ix.indisvalid AND ix.indisready AND ix.indislive
                JOIN pg_class ci ON ci.oid=ix.indexrelid AND ci.relname=m.index_name
                WHERE ch.schema_name=n.nspname AND ch.table_name=c.relname AND NOT ch.dropped
                    AND m.hypertable_index_name=$2
            )))
            FROM pg_inherits h JOIN pg_class c ON c.oid=h.inhrelid
            JOIN pg_namespace n ON n.oid=c.relnamespace WHERE h.inhparent=$1
        $query$ INTO result USING target_oid, root_name;
    ELSE
        SELECT jsonb_build_object('chunks',count(*),'indexed',count(*) FILTER (WHERE EXISTS (
            SELECT FROM pg_index ix JOIN pg_class ci ON ci.oid=ix.indexrelid
            WHERE ix.indrelid=c.oid AND ix.indisvalid AND ix.indisready AND ix.indislive
                AND ci.relname::text=c.relname::text||'_'||root_name
        ))) INTO result
        FROM pg_inherits h JOIN pg_class c ON c.oid=h.inhrelid WHERE h.inhparent=target_oid;
    END IF;
    RETURN result;
END
$$;
REVOKE ALL ON FUNCTION index_steward.timescale_build_snapshot(oid,text) FROM PUBLIC;

CREATE FUNCTION index_steward.timescale_job_progress(job_id bigint)
RETURNS TABLE (id bigint,state text,phase text,wait_event_type text,wait_event text,
               chunks bigint,committed_chunks bigint,remaining_window_seconds integer,
               retry_at timestamptz,coverage_source text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    WITH window_bounds AS (
        SELECT split_part(maintenance_window,'-',1)::time AS opens,
            split_part(maintenance_window,'-',2)::time AS closes,localtime AS observed
        FROM index_steward.settings()
    ), window_budget AS (
        SELECT CASE WHEN opens<closes AND observed>=opens AND observed<closes
            THEN floor(extract(epoch FROM closes-observed))::integer
            WHEN opens>closes AND (observed>=opens OR observed<closes)
            THEN floor(extract(epoch FROM closes-observed)+CASE WHEN observed>=opens THEN 86400 ELSE 0 END)::integer
            ELSE 0 END AS seconds FROM window_bounds
    )
    SELECT j.id,j.state,
        coalesce(p.phase,CASE WHEN j.state='running' AND a.pid IS NULL THEN 'awaiting_recovery' ELSE j.reason END),
        a.wait_event_type,a.wait_event,
        (coverage.snapshot->>'chunks')::bigint,(coverage.snapshot->>'indexed')::bigint,
        w.seconds,CASE WHEN isfinite(j.next_attempt_at) THEN j.next_attempt_at END,
        CASE WHEN live.snapshot IS NOT NULL THEN 'live_catalog'
             WHEN j.detail ? 'coverage' THEN 'last_verified' END
    FROM index_steward.jobs j CROSS JOIN window_budget w
    LEFT JOIN pg_stat_activity a ON a.pid=j.execution_pid AND a.backend_start=j.execution_backend_start
        AND j.state='running' AND a.datid=(SELECT oid FROM pg_database WHERE datname=current_database())
    LEFT JOIN pg_stat_progress_create_index p ON p.pid=a.pid AND p.datid=a.datid
        AND (p.relid=j.target OR EXISTS (SELECT FROM pg_inherits WHERE inhparent=j.target AND inhrelid=p.relid))
    LEFT JOIN LATERAL (
        SELECT index_steward.timescale_build_snapshot(j.target,j.detail->>'build_intent') AS snapshot
        WHERE j.state='running' AND j.reason='timescale_create' AND j.detail->>'build_intent'=j.detail->>'index'
    ) live ON true
    CROSS JOIN LATERAL (SELECT coalesce(live.snapshot,j.detail->'coverage') AS snapshot) coverage
    WHERE j.id=job_id AND j.action='create' AND j.detail @> '{"timescale":true}'
$$;
REVOKE ALL ON FUNCTION index_steward.timescale_job_progress(bigint) FROM PUBLIC;
