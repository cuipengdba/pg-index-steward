CREATE FUNCTION index_steward.timescale_recovery_evidence(job_id bigint)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT jsonb_strip_nulls(jsonb_build_object('job_id',j.id,'state',j.state,
        'last_interruption',j.detail->'last_interrupted_build',
        'last_promotion',j.detail->'last_failover_reconciliation',
        'coverage',j.detail->'coverage'))
    FROM index_steward.jobs j
    WHERE j.id=$1 AND j.action='create' AND j.detail @> '{"timescale":true}'
$$;
REVOKE ALL ON FUNCTION index_steward.timescale_recovery_evidence(bigint) FROM PUBLIC;
