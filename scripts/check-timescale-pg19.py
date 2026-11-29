"""Read the upstream release, CMake and compatibility table for one candidate."""
import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path


class Tables(HTMLParser):
    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.tables = []
        self.table = self.row = self.cell = None
        self.feed(source)

    def handle_starttag(self, tag, attrs):
        if tag == 'table':
            self.table = []
        elif tag == 'tr' and self.table is not None:
            self.row = []
        elif tag in ('th', 'td') and self.row is not None:
            self.cell = []

    def handle_data(self, data):
        if self.cell is not None:
            self.cell.append(data)

    def handle_endtag(self, tag):
        if tag in ('th', 'td') and self.cell is not None:
            self.row.append(' '.join(''.join(self.cell).split()))
            self.cell = None
        elif tag == 'tr' and self.row is not None:
            self.table.append(self.row)
            self.row = None
        elif tag == 'table' and self.table is not None:
            self.tables.append(self.table)
            self.table = None


def evaluate(release, cmake, matrix):
    version = release.get('tag_name', '')
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version) or release['draft'] or release['prerelease']:
        raise ValueError('Expected a stable upstream release')
    bounds = re.findall(r'\$\{PG_VERSION_MAJOR\}\s+(LESS|GREATER)\s+"?(\d+)', cmake)
    lower = {int(n) for op, n in bounds if op == 'LESS'}
    upper = {int(n) for op, n in bounds if op == 'GREATER'}
    default_build = None if len(lower) != 1 or len(upper) != 1 else min(lower) <= 19 <= max(upper)
    release_lines = release.get('body') or ''
    pg19_notes = any(re.search(r'\b(?:PostgreSQL|Postgres|PG)\s*19(?:\b|\.)', line, re.I)
                     and re.search(r'\b(?:support(?:s|ed)?|compatib\w+)\b', line, re.I)
                     and not re.search(r'\b(?:experimental|preview|unsupported|not\s+(?:yet\s+)?supported)\b', line, re.I)
                     for line in release_lines.splitlines())
    matrix_support = False
    for table in Tables(matrix).tables:
        if not table or table[0][:1] != ['TimescaleDB version'] or 'PostgreSQL 19' not in table[0]:
            continue
        position = table[0].index('PostgreSQL 19')
        series = version.rsplit('.', 1)[0]
        for row in table[1:]:
            label = row[0].removeprefix('v') if row else ''
            if len(row) > position and label in {version, series, series + '.x'}:
                matrix_support |= row[position].casefold() in {'✅', '✓', '✔', 'yes', 'supported'}
    if default_build is False:
        status = 'experimental'
    elif default_build and matrix_support and pg19_notes:
        status = 'candidate'
    else:
        status = 'needs_evidence'
    return dict(version=version, postgres_major=19, status=status, default_build=default_build,
                release_notes=pg19_notes, compatibility_table=matrix_support, release_url=release.get('html_url'))


if __name__ == '__main__':
    release, cmake, matrix = (Path(path).read_text(encoding='utf-8') for path in sys.argv[1:])
    print(json.dumps(evaluate(json.loads(release), cmake, matrix), indent=2))
