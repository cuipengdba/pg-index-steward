"""Run an isolated worker with time for the harness to observe a blocked DDL."""

import runpy
import sys


runner, libpq = sys.argv[1:]
steward = runpy.run_path(runner)
db = steward['Database'](libpq, '')
try:
    db.execute("SET lock_timeout='60s'")
    steward['run_cycle'](db, steward['settings'](db), True)
finally:
    db.close()
