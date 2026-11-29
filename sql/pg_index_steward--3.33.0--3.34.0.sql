CREATE FUNCTION index_steward.timescale_upgrade_preflight(to_version text DEFAULT NULL)
RETURNS TABLE (postgres_major integer, installed_version text, target_version text,
    installed_support text, target_support text, upgrade_path text, assessment text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    WITH installed AS (
        SELECT p.*,coalesce(to_version,p.timescaledb_version) AS requested
        FROM index_steward.timescale_pair_status() p
    )
    SELECT p.postgres_major,p.timescaledb_version,p.requested,p.support,
        CASE WHEN p.requested IS NULL THEN 'not_installed'
             WHEN m.pg_major IS NULL THEN 'unvalidated' WHEN m.experimental THEN 'experimental'
             ELSE 'production' END,
        CASE WHEN p.requested=p.timescaledb_version THEN p.requested ELSE u.path END,
        CASE WHEN p.timescaledb_version IS NULL THEN 'timescaledb_not_installed'
             WHEN p.requested<>p.timescaledb_version AND u.path IS NULL THEN 'no_installed_upgrade_path'
             WHEN m.pg_major IS NULL THEN 'target_unvalidated'
             WHEN m.experimental THEN 'target_experimental'
             ELSE 'validated_target' END
    FROM installed p
    LEFT JOIN index_steward.timescale_compatibility m ON m.pg_major=p.postgres_major AND m.extension_version=p.requested
    LEFT JOIN LATERAL (SELECT x.path FROM pg_extension_update_paths('timescaledb') x
        WHERE x.source=p.timescaledb_version AND x.target=p.requested AND p.requested<>p.timescaledb_version
        AND p.timescaledb_version IS NOT NULL) u ON true
$$;
REVOKE ALL ON FUNCTION index_steward.timescale_upgrade_preflight(text) FROM PUBLIC;
