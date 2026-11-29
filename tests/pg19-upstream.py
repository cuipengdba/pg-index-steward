import runpy
from pathlib import Path

evaluate = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts/check-timescale-pg19.py'))['evaluate']
release = dict(tag_name='2.33.0', draft=False, prerelease=False, body='Adds official support for PostgreSQL 19.')
cmake = 'if((${PG_VERSION_MAJOR} LESS "16") OR (${PG_VERSION_MAJOR} GREATER "19"))'
matrix = '''<table><tr><th>TimescaleDB version</th><th>PostgreSQL 18</th><th>PostgreSQL 19</th></tr>
<tr><td>2.33.x</td><td>✓</td><td><b>✅</b></td></tr></table>'''
assert evaluate(release, cmake, matrix)['status'] == 'candidate'
assert evaluate(release, cmake.replace('"19"', '"18"'), matrix)['status'] == 'experimental'
assert evaluate(release, '', matrix)['status'] == 'needs_evidence'
assert evaluate(release, cmake, matrix.replace('✅', '❌'))['status'] == 'needs_evidence'
assert evaluate(release, cmake, matrix.replace('2.33.x', '2.33.9'))['status'] == 'needs_evidence'
assert evaluate({**release, 'body': 'Experimental support for PostgreSQL 19.'}, cmake, matrix)['status'] == 'needs_evidence'
try:
    evaluate({**release, 'prerelease': True}, cmake, matrix)
except ValueError:
    pass
else:
    raise AssertionError('Prerelease accepted')
