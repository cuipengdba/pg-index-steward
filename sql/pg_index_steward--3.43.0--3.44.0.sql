CREATE INDEX steward_window_reservations ON index_steward.jobs (reserved_at, id)
    WHERE state = 'queued' AND reserved_stage IS NOT NULL AND reserved_at IS NOT NULL;

COMMENT ON COLUMN index_steward.jobs.reserved_at IS
    'First reservation time retained across maintenance windows and shared by the instance scheduler.';
