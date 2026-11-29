"""Checkpoint and resource checks for the isolated Hypercore benchmark."""

import json
import os
from pathlib import Path
import shutil
import sys
import tempfile


def read_json(path):
    with Path(path).open(encoding='utf-8') as stream:
        return json.load(stream)


def write_json(path, data):
    path = Path(path)
    fd, temporary = tempfile.mkstemp(prefix=f'.{path.name}.', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(data, stream, indent=2, allow_nan=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        Path(temporary).unlink(missing_ok=True)


def check_resources(path, required=None):
    required = int(os.environ.get('PGIS_TEST_DISK_FLOOR_BYTES', 0)) if required is None else required
    available = shutil.disk_usage(path).free
    max_load = int(os.environ.get('PGIS_TEST_MAX_LOAD', 0))
    min_memory = int(os.environ.get('PGIS_TEST_MIN_MEMORY_MIB', 0))
    if min(required, max_load, min_memory) < 0:
        raise ValueError('Benchmark resource thresholds must be nonnegative')
    blockers = []
    if available < required:
        blockers.append(f'disk free {available} bytes, requires {required}')
    if max_load:
        load = os.getloadavg()[0]
        if load > max_load:
            blockers.append(f'one-minute host load {load:.2f}, limit {max_load}')
    if min_memory:
        with open('/proc/meminfo', encoding='ascii') as stream:
            free_kib = next(int(line.split()[1]) for line in stream if line.startswith('MemAvailable:'))
        if free_kib < min_memory * 1024:
            blockers.append(f'host memory available {free_kib // 1024} MiB, requires {min_memory}')
    if blockers:
        print('Hypercore benchmark paused: ' + ', '.join(blockers), file=sys.stderr)
        raise SystemExit(75)


def main():
    mode, target, *values = sys.argv[1:]
    if mode == 'guard':
        check_resources(target, int(values[0]))
        return
    if mode != 'manifest':
        raise ValueError(f'Unknown checkpoint operation {mode}')
    keys = ('format', 'fixture_revision', 'postgres', 'rows', 'chunks', 'columnstore_chunks',
            'distribution', 'optimization', 'clients', 'trials', 'query')
    if len(keys) != len(values):
        raise ValueError('Unexpected number of benchmark parameters')
    manifest = dict(zip(keys, values))
    path = Path(target)
    if path.exists():
        if read_json(path) != manifest:
            raise SystemExit('Benchmark parameters changed. Use a new checkpoint directory.')
    elif any(child.name != 'lock' for child in path.parent.iterdir()):
        raise SystemExit('Checkpoint directory must be empty before the first run.')
    else:
        write_json(path, manifest)


if __name__ == '__main__':
    main()
