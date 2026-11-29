CREATE INDEX steward_blocker_checks ON index_steward.jobs (coalesce(blocker_checked_at, updated_at), id)
    WHERE state = 'queued' AND reason IN ('55P03', 'long_transaction', 'replication_lag', 'disk_headroom',
        'timescale_wal_headroom', 'timescale_retained_wal', 'hypercore_catalog_changed', 'hypercore_worker_interrupted');
