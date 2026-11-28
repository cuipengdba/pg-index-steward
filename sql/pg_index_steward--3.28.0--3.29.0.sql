ALTER TABLE index_steward.jobs ADD COLUMN last_diagnosed_at timestamptz;

CREATE FUNCTION index_steward.timeseries_stalls(page_size integer DEFAULT 50)
RETURNS TABLE(job_id bigint,state text,reason text,wait_seconds bigint,
              next_attempt_at timestamptz,diagnosed_at timestamptz,evidence jsonb)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT j.id,j.state,j.reason,
        extract(epoch FROM (CASE WHEN j.state='queued' THEN now() ELSE j.updated_at END)
            -coalesce(j.blocked_since,j.created_at))::bigint,
        j.next_attempt_at,j.last_diagnosed_at,j.detail->'stall_evidence'
    FROM index_steward.jobs j
    WHERE j.last_diagnosed_at IS NOT NULL AND j.state IN ('queued','failed')
    ORDER BY j.last_diagnosed_at DESC,j.id
    LIMIT greatest(1,least(500,coalesce(page_size,50)))
$$;
REVOKE ALL ON FUNCTION index_steward.timeseries_stalls(integer) FROM PUBLIC;
