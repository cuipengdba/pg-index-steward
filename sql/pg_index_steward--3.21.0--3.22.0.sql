ALTER TABLE index_steward.jobs ADD COLUMN reserved_window text;
COMMENT ON COLUMN index_steward.jobs.reserved_window IS
    'Maintenance window in effect when this job reserved its next opportunity';
