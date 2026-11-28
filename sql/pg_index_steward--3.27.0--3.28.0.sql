COMMENT ON COLUMN index_steward.policy.primary_epoch IS
    'Current Primary WAL timeline. After the failover grace period, time-series work is rechecked against replayed catalog state.';
