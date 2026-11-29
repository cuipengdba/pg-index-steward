ALTER TABLE index_steward.policy
    DROP CONSTRAINT policy_ddl_timeout_seconds_check,
    ADD CONSTRAINT policy_ddl_timeout_seconds_check CHECK (ddl_timeout_seconds BETWEEN 30 AND 43200);

ALTER TABLE index_steward.jobs
    DROP CONSTRAINT jobs_required_seconds_check,
    ADD CONSTRAINT jobs_required_seconds_check CHECK (required_seconds BETWEEN 30 AND 43205);
