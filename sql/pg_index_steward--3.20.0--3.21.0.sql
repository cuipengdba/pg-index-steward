DROP INDEX index_steward.steward_recheck_blockers;
CREATE INDEX steward_recheck_blockers ON index_steward.jobs (coalesce(blocker_checked_at,updated_at),id)
    WHERE state='queued' AND reason IN ('55P03','long_transaction','replication_lag','disk_headroom',
                                       'hypercore_catalog_changed','hypercore_worker_interrupted')
      AND NOT (detail @> '{"advisory":true}'::jsonb);
