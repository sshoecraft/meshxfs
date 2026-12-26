#!/usr/bin/env python3
"""Print line ranges of a C file without comments and blank lines, each line under its own number.

    python3 tools/c_code_only.py FILE OUT FIRST-LAST [FIRST-LAST ...]

For reading the logic of a long, heavily commented file at about half the size.  String and character
constants are kept; tabs become two spaces.  OUT "-" writes to stdout.
"""
import re
import sys


def main():
    path, out, ranges = sys.argv[1], sys.argv[2], [tuple(map(int, r.split('-'))) for r in sys.argv[3:]]
    text = open(path, encoding='utf-8', errors='replace').read()
    token = re.compile(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|/\*.*?\*/|//[^\n]*', re.S)
    text = token.sub(lambda m: m.group(0) if m.group(0)[0] in '"\'' else re.sub(r'[^\n]', '', m.group(0)), text)
    lines = text.split('\n')
    sink = sys.stdout if out == '-' else open(out, 'w', encoding='utf-8')
    for first, last in ranges:
        for n in range(first, min(last, len(lines)) + 1):
            line = lines[n - 1].rstrip()
            if line:
                sink.write('%d %s\n' % (n, line.replace('\t', '  ')))
        sink.write('----\n')


if __name__ == '__main__':
    main()
