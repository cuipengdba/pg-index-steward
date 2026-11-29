"""Summarize result-checked Hypercore benchmarks and their measured trade-offs."""

import os
import sys

from hypercore_checkpoint import read_json, write_json


def difference(before, after):
    return (after - before) * 100 / before if before else None


def compare(report, expected_trials):
    runs = report['runs']
    before, after = runs['before_warm'], runs['after_warm']
    labels = {'equality', 'range', 'grouped', 'latest'}
    expected_stages = {'before_warm', 'before_cold', 'after_warm', 'after_cold'}
    if set(runs) != expected_stages or any(set(stage['samples']) != labels for stage in runs.values()):
        raise ValueError('The matrix requires all four SQL workloads in every stage')
    queries = {}
    for label in sorted(labels):
        first, last = before['samples'][label], after['samples'][label]
        if len(first['durations']) != expected_trials or len(last['durations']) != expected_trials:
            raise ValueError(f'Unexpected sample count for {label}')
        if any(run['samples'][label]['result'] != first['result'] for run in runs.values()):
            raise ValueError(f'Result digest changed for {label}')
        p95_change = difference(first['p95_ms'], last['p95_ms'])
        baseline_plan = runs['before_cold']['samples'][label]['plan']
        changed_plan = runs['after_cold']['samples'][label]['plan']
        queries[label] = {
            'observations_per_stage': expected_trials,
            'before_p95_ms': first['p95_ms'], 'after_p95_ms': last['p95_ms'],
            'p95_change_pct': p95_change,
            'p95_reduction_at_least_20_pct': p95_change is not None and p95_change <= -20,
            'post_restart_shared_read_blocks': [plan['Plan'].get('Shared Read Blocks', 0)
                                                for plan in (baseline_plan, changed_plan)],
            'post_restart_execution_ms': [plan['Execution Time'] for plan in (baseline_plan, changed_plan)],
        }
    return {
        'distribution': report['distribution'], 'optimization': report['optimization'],
        'queries': queries, 'space_bytes': [report['before_bytes'], report['after_bytes']],
        'rolled_back_insert_p95_ms': [run['rolled_back_insert_p95_ms'] for run in (before, after)],
    }


def main():
    output, *inputs = sys.argv[1:]
    expected_cases = {(distribution, optimization) for distribution in ('skewed', 'uniform')
                      for optimization in ('bloom', 'minmax', 'layout')}
    rows = int(os.environ['PGIS_HYPERCORE_ROWS'])
    chunks = int(os.environ['PGIS_HYPERCORE_CHUNKS'])
    column_chunks = int(os.environ['PGIS_HYPERCORE_COLUMN_CHUNKS'])
    clients = int(os.environ['PGIS_HYPERCORE_CLIENTS'])
    trials = clients * int(os.environ['PGIS_HYPERCORE_TRIALS'])
    cases = []
    for path in inputs:
        report = read_json(path)
        case = (report['distribution'], report['optimization'])
        if case not in expected_cases:
            raise ValueError(f'Unexpected or duplicate Hypercore case {case}')
        expected_cases.remove(case)
        actual_size = (report['rows'], report['chunks'], report['columnstore_chunks'])
        if actual_size != (rows, chunks, column_chunks):
            raise ValueError(f'Unexpected fixture size {actual_size} in {path}')
        if any(report['runs'][f'{stage}_warm']['clients'] != clients for stage in ('before', 'after')):
            raise ValueError(f'Unexpected concurrent client count in {path}')
        cases.append(compare(report, trials))
    if expected_cases:
        raise ValueError(f'Missing Hypercore cases {sorted(expected_cases)}')
    write_json(output, {'rows': rows, 'chunks': chunks, 'columnstore_chunks': column_chunks,
                        'clients': clients, 'matrix': cases})


if __name__ == '__main__':
    main()
