ALTER TABLE index_steward.policy
    ADD COLUMN hypercore_auto boolean NOT NULL DEFAULT false,
    ADD COLUMN hypercore_max_write_rows_per_second integer NOT NULL DEFAULT 1000
        CHECK (hypercore_max_write_rows_per_second > 0);

CREATE TABLE index_steward.hypercore_candidates (
    target oid PRIMARY KEY,
    relation_name text NOT NULL,
    sampled_at timestamptz NOT NULL,
    writes bigint NOT NULL,
    stats_reset timestamptz,
    outcome text NOT NULL DEFAULT 'sampling',
    logged_at timestamptz
);
