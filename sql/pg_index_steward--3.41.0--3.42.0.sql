CREATE TABLE index_steward.hypercore_compatibility (
    pg_major integer NOT NULL,
    extension_version text NOT NULL,
    PRIMARY KEY (pg_major, extension_version),
    FOREIGN KEY (pg_major, extension_version)
        REFERENCES index_steward.timescale_compatibility (pg_major, extension_version)
);

INSERT INTO index_steward.hypercore_compatibility VALUES
    (16, '2.32.1'), (17, '2.32.1'), (18, '2.32.1');

CREATE FUNCTION index_steward.hypercore_pair_ready() RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
    SELECT EXISTS (
        SELECT FROM index_steward.timescale_pair_status() p
        JOIN index_steward.hypercore_compatibility h
          ON h.pg_major = p.postgres_major AND h.extension_version = p.timescaledb_version
        WHERE p.support = 'production' AND p.execution_enabled
    );
$$;

REVOKE ALL ON index_steward.hypercore_compatibility FROM PUBLIC;
REVOKE ALL ON FUNCTION index_steward.hypercore_pair_ready() FROM PUBLIC;
