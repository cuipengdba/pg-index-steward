"""Compare identical SQL against a mixed rowstore/columnstore fixture."""

import concurrent.futures
import hashlib
import json
import math
import os
from pathlib import Path
import runpy
import statistics
import sys
import time

from hypercore_checkpoint import check_resources, read_json, write_json


QUERIES = {
    'equality': "SELECT device FROM public.scale_events WHERE payload=md5('20123')",
    'range': 'SELECT sum(reading) FROM public.scale_events WHERE reading BETWEEN 20010 AND 20025',
    'grouped': 'SELECT device,count(*) FROM public.scale_events WHERE device<4 GROUP BY device ORDER BY device',
    'latest': 'SELECT reading FROM public.scale_events WHERE device=1 ORDER BY ts DESC, reading DESC LIMIT 1',
}


def measure_query(connect, label, query, worker, trials, resource_path=None, initial=None):
    db = connect()
    try:
        if initial is None:
            explanation = json.loads(db.execute('EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) ' + query)[0])[0]
            result = db.execute(f'SELECT coalesce(jsonb_agg(to_jsonb(r)), jsonb_build_array()) FROM ({query}) r')[0]
            digest = hashlib.sha256(result.encode()).hexdigest()
        else:
            explanation, digest = initial['plan'], initial['result']
            check_resources(resource_path)
            db.execute(query)
        durations = []
        for _ in range(trials):
            if resource_path:
                check_resources(resource_path)
            started = time.perf_counter()
            db.execute(query)
            durations.append((time.perf_counter() - started) * 1000)
        return label, worker, digest, explanation, durations
    finally:
        db.close()


def write_sample(connect, resource_path=None):
    db = connect()
    try:
        durations = []
        for _ in range(20):
            if resource_path:
                check_resources(resource_path)
            db.execute('BEGIN')
            started = time.perf_counter()
            db.execute("""INSERT INTO public.scale_events
                SELECT '2025-01-02 UTC'::timestamptz + i*interval '1 second',i,i,md5(i::text)
                  FROM generate_series(1,100) i
                UNION ALL
                SELECT '2025-01-15 UTC'::timestamptz + i*interval '1 second',i,i,md5(i::text)
                  FROM generate_series(1,100) i""")
            durations.append((time.perf_counter() - started) * 1000)
            db.execute('ROLLBACK')
        return sorted(durations)[18]
    finally:
        db.close()


def measure_resumable(connect, queries, clients, trials, work_file):
    """Commit complete concurrent batches without including a retry in latency samples."""
    if work_file.exists():
        progress = read_json(work_file)
    else:
        progress = {'samples': {}}
    resource_path = work_file.parent
    with concurrent.futures.ThreadPoolExecutor(max_workers=clients) as pool:
        for label, query in queries.items():
            samples = progress['samples']
            if label not in samples:
                check_resources(resource_path)
                _, _, digest, plan, _ = measure_query(connect, label, query, 0, 0)
                samples[label] = {'result': digest, 'plan': plan, 'durations': []}
                write_json(work_file, progress)
            sample = samples[label]
            completed = len(sample['durations'])
            if completed % clients or completed > clients * trials:
                raise ValueError(f'Invalid latency checkpoint for {label}')
            while completed < clients * trials:
                check_resources(resource_path)
                per_client = min(4, trials - completed // clients)
                pending = [pool.submit(measure_query, connect, label, query, worker, per_client,
                                       resource_path, sample) for worker in range(clients)]
                batch = [duration for future in pending for duration in future.result()[4]]
                sample['durations'].extend(batch)
                completed += len(batch)
                write_json(work_file, progress)
                if os.environ.get('PGIS_HYPERCORE_STOP_AFTER') == f'sample:{label}:{completed}':
                    raise SystemExit(75)
    return progress['samples']


def main():
    runner, library, stage, output, mode = sys.argv[1:]
    cold = mode == 'cold'
    database = runpy.run_path(runner)['Database']
    clients = int(os.environ.get('PGIS_HYPERCORE_CLIENTS', 4))
    trials = int(os.environ.get('PGIS_HYPERCORE_TRIALS', 20))
    if not 1 <= clients <= 8 or not 1 <= trials <= 200:
        raise ValueError('Benchmark expects 1–8 clients and 1–200 trials per client')
    selected = os.environ.get('PGIS_HYPERCORE_QUERY')
    queries = {selected: QUERIES[selected]} if selected else QUERIES

    def connect():
        db = database(library, '')
        db.execute("SET statement_timeout='5min'")
        return db

    work_file = os.environ.get('PGIS_HYPERCORE_WARM_CHECKPOINT')
    if work_file and not cold:
        samples = measure_resumable(connect, queries, clients, trials, Path(work_file))
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=1 if cold else clients) as pool:
            pending = [pool.submit(measure_query, connect, label, query, worker, 0 if cold else trials)
                       for label, query in queries.items() for worker in range(1 if cold else clients)]
            samples = {label: {'durations': []} for label in queries}
            for future in concurrent.futures.as_completed(pending):
                label, worker, digest, plan, durations = future.result()
                sample = samples[label]
                if 'result' in sample and sample['result'] != digest:
                    raise ValueError(f'Unstable query result for {label}')
                sample['result'] = digest
                sample['durations'].extend(durations)
                if worker == 0:
                    sample['plan'] = plan
    report = {'stage': stage, 'cache': 'post_restart_shared_buffers' if cold else 'warm',
              'clients': 1 if cold else clients, 'samples': samples}
    if not cold:
        for sample in samples.values():
            sample['p95_ms'] = sorted(sample['durations'])[math.ceil(len(sample['durations']) * .95) - 1]
            sample['median_ms'] = statistics.median(sample['durations'])
        report['rolled_back_insert_p95_ms'] = write_sample(connect, Path(work_file).parent if work_file else None)
    write_json(output, report)


if __name__ == '__main__':
    main()
