CREATE TABLE index_steward.index_use_history (
    source text NOT NULL,
    index_oid oid NOT NULL,
    fingerprint text NOT NULL,
    reset_marker text NOT NULL,
    last_used_at timestamptz NOT NULL,
    longest_gap_seconds bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (source,index_oid)
);

CREATE TABLE index_steward.covering_predecessors (
    build_job bigint NOT NULL REFERENCES index_steward.jobs ON DELETE CASCADE,
    index_oid oid NOT NULL,
    fingerprint text NOT NULL,
    PRIMARY KEY (build_job,index_oid)
);

REVOKE ALL ON index_steward.index_use_history,index_steward.covering_predecessors FROM PUBLIC;
