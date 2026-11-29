ALTER TABLE index_steward.jobs ADD COLUMN reserved_stage text
    CHECK (reserved_stage IN ('build','cleanup'));

ALTER TABLE index_steward.jobs ADD COLUMN reserved_seconds integer
    CHECK (reserved_seconds > 0);
