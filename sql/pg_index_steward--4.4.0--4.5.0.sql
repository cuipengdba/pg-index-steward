ALTER TABLE index_steward.policy ADD COLUMN hypercore_min_batch_gain_percent integer NOT NULL DEFAULT 0
    CHECK (hypercore_min_batch_gain_percent BETWEEN 0 AND 99);

COMMENT ON COLUMN index_steward.policy.hypercore_min_batch_gain_percent IS
    'Minimum mean latency reduction for each observed query before expanding a Hypercore batch. Zero preserves the previous 5 percent latency tolerance.';
