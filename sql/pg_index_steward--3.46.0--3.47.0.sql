COMMENT ON FUNCTION index_steward.queue_hypercore_sparse(regclass,name,name) IS
    'Queue a Bloom index, minmax index, or both for a validated columnstore. A null column omits that index type.';
