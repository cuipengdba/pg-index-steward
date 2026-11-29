ALTER TABLE index_steward.policy
    ADD COLUMN timescale_min_wal_free_bytes bigint NOT NULL DEFAULT 1073741824
        CHECK (timescale_min_wal_free_bytes >= 0),
    ADD COLUMN timescale_max_retained_wal_bytes bigint NOT NULL DEFAULT 0
        CHECK (timescale_max_retained_wal_bytes >= 0);

COMMENT ON COLUMN index_steward.policy.timescale_max_retained_wal_bytes IS
    'Maximum WAL lag behind the oldest replication slot restart LSN before starting hypertable DDL. Zero disables the limit.';
