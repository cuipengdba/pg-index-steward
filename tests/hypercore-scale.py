"""Compare identical SQL against a mixed rowstore/columnstore fixture."""

import concurrent.futures
import hashlib
import json
import math
import os
import runpy
import statistics
import sys
import time


QUERIES = {
    'equality': "SELECT device FROM public.scale_events WHERE payload=md5('20123')",
    'range': 'SELECT sum(reading) FROM public.scale_events WHERE reading BETWEEN 20010 AND 20025',
    'grouped': 'SELECT device,count(*) FROM public.scale_events WHERE device<4 GROUP BY device ORDER BY device',
    'latest': 'SELECT reading FROM public.scale_events WHERE device=1 ORDER BY ts DESC, reading DESC LIMIT 1',
}


def measure_query(connect, label, query, worker, trials):
    db = connect()
    try:
        explanation = json.loads(db.execute('EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) ' + query)[0])[0]
        result = db.execute(f'SELECT coalesce(jsonb_agg(to_jsonb(r)), jsonb_build_array()) FROM ({query}) r')[0]
        durations = []
        for _ in range(trials):
            started = time.perf_counter()
            db.execute(query)
            durations.append((time.perf_counter() - started) * 1000)
        return label, worker, hashlib.sha256(result.encode()).hexdigest(), explanation, durations
    finally:
        db.close()


def write_sample(connect):
    db = connect()
    try:
        durations = []
        for _ in range(20):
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
        report['rolled_back_insert_p95_ms'] = write_sample(connect)
    with open(output, 'w', encoding='utf-8') as stream:
        json.dump(report, stream, indent=2)


if __name__ == '__main__':
    main()
