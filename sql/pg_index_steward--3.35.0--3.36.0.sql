ALTER TABLE index_steward.policy ADD COLUMN hypercore_batch_chunks integer NOT NULL DEFAULT 4
    CHECK (hypercore_batch_chunks BETWEEN 1 AND 100);

CREATE TABLE index_steward.hypercore_batch_verification (
    job_id bigint NOT NULL REFERENCES index_steward.jobs(id) ON DELETE CASCADE,
    completed_chunks integer NOT NULL,
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    state text NOT NULL,
    before_bytes bigint,
    after_bytes bigint,
    comparison jsonb NOT NULL,
    PRIMARY KEY(job_id,completed_chunks)
);
REVOKE ALL ON index_steward.hypercore_batch_verification FROM PUBLIC;
