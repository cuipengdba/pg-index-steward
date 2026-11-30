ALTER TABLE index_steward.policy ADD COLUMN auto_plan_verified_indexes boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN index_steward.policy.auto_plan_verified_indexes IS
    'Allow ordinary-table join and sort candidates after both HypoPG plans show at least 20 percent lower cost and the write budget passes.';
