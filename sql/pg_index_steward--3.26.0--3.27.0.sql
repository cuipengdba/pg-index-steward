ALTER TABLE index_steward.policy
    ADD COLUMN hypercore_auto_rollback boolean NOT NULL DEFAULT false,
    ADD COLUMN hypercore_max_chunk_growth_percent integer NOT NULL DEFAULT 25
        CHECK (hypercore_max_chunk_growth_percent BETWEEN 0 AND 200);

CREATE FUNCTION index_steward.approve_hypercore_rollback(change_id bigint, automatic boolean)
RETURNS bigint LANGUAGE plpgsql VOLATILE SET search_path=pg_catalog AS $$
DECLARE
    source_job index_steward.jobs%ROWTYPE;
    rollback_job bigint;
BEGIN
    SELECT j.* INTO source_job FROM index_steward.jobs j
    JOIN index_steward.verdicts v ON v.job_id=j.id
    WHERE j.id=change_id AND j.detail->>'step' IN ('layout_rebuild','rebuild')
      AND j.detail ? 'before' AND v.state='regression_review'
      AND jsonb_array_length(j.detail->'completed_chunks')>0
      AND j.detail->'after'=index_steward.hypercore_settings(j.target::regclass)
      AND (j.state='done' OR (j.state='queued' AND j.next_attempt_at='infinity'))
    FOR UPDATE OF j;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF automatic AND NOT EXISTS (
        SELECT FROM index_steward.policy p WHERE p.singleton AND NOT p.paused
        AND p.hypercore_changes AND p.hypercore_validate_batches AND p.hypercore_auto_rollback
        AND ('"'||replace(source_job.detail->>'schema','"','""')||'"."'||
                  replace(source_job.detail->>'table','"','""')||'"')=ANY(p.allowed_tables)
        AND (p.allowed_schemas IS NULL OR (source_job.detail->>'schema')=ANY(p.allowed_schemas))
    ) THEN RETURN NULL; END IF;
    INSERT INTO index_steward.jobs(action,target,signature,detail)
    VALUES ('create',source_job.target,md5('hypercore_rollback:'||change_id),
        jsonb_build_object('hypercore',true,'step',
          CASE source_job.detail->>'step' WHEN 'rebuild' THEN 'sparse_rollback' ELSE 'layout_rollback' END,
          'rollback',true,'source',CASE WHEN automatic THEN 'hypercore_auto_rollback' ELSE 'manual' END,
          'schema',source_job.detail->>'schema','table',source_job.detail->>'table',
          'before',source_job.detail->'after','restore',source_job.detail->'before',
          'source_job',change_id,'rollback_chunks',source_job.detail->'completed_chunks'))
    ON CONFLICT(action,target,signature) WHERE state IN ('queued','running') DO NOTHING
    RETURNING id INTO rollback_job;
    IF rollback_job IS NOT NULL THEN
        UPDATE index_steward.jobs SET state='cancelled',reason='hypercore_rollback_approved',
            updated_at=clock_timestamp() WHERE id=change_id AND state='queued';
        PERFORM index_steward.log_event('queued',rollback_job,'create',
            CASE WHEN automatic THEN 'hypercore_rollback_automatic' ELSE 'hypercore_rollback_approved' END,NULL);
    END IF;
    RETURN rollback_job;
END
$$;
REVOKE ALL ON FUNCTION index_steward.approve_hypercore_rollback(bigint,boolean) FROM PUBLIC;

CREATE OR REPLACE FUNCTION index_steward.approve_hypercore_rollback(change_id bigint) RETURNS bigint
LANGUAGE sql VOLATILE SET search_path=pg_catalog AS $$
    SELECT index_steward.approve_hypercore_rollback(change_id,false)
$$;
