ALTER TABLE index_steward.policy
    ADD COLUMN auto_covering_indexes boolean NOT NULL DEFAULT false,
    ADD COLUMN covering_max_write_rows_per_second integer NOT NULL DEFAULT 100
        CHECK (covering_max_write_rows_per_second > 0);

CREATE TABLE index_steward.covering_write_samples (
    table_oid oid PRIMARY KEY,
    relation_name text NOT NULL,
    inserts bigint NOT NULL,
    updates bigint NOT NULL,
    deletes bigint NOT NULL,
    epoch text NOT NULL,
    sampled_at timestamptz NOT NULL
);
REVOKE ALL ON index_steward.covering_write_samples FROM PUBLIC;
