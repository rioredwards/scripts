#!/usr/bin/env python3
"""Validate the Markdown table produced by pr-loc in a saved PR body."""
import re
import sys


def valid(body):
    lines = body.splitlines()
    visible = []
    fence = None
    for line in lines:
        marker = re.match(r'^\s*(`{3,}|~{3,})', line)
        if marker:
            if fence is None:
                fence = marker.group(1)
            elif marker.group(1)[0] == fence[0] and len(marker.group(1)) >= len(fence):
                fence = None
            continue
        if fence is None:
            visible.append(line)
    def cells(line):
        return [cell.strip() for cell in line.strip().strip('|').split('|')]
    for i in range(len(visible) - 2):
        if cells(visible[i]) != ['Subsystem', 'Files', '+', '−', 'Mostly']:
            continue
        separator = cells(visible[i + 1])
        if len(separator) != 5 or not all(re.fullmatch(r':?-{3,}:?', c) for c in separator):
            continue
        rows = []
        for line in visible[i + 2:]:
            if not line.strip().startswith('|'):
                break
            row = cells(line)
            if len(row) != 5:
                break
            rows.append(row)
        if len(rows) < 2:
            continue
        total = rows[-1]
        if total[0] != '**Total**' or not all(re.fullmatch(r'\*\*\d+\*\*', c) for c in total[1:4]) or not total[4]:
            continue
        if all(row[0] and all(re.fullmatch(r'\d+', c) for c in row[1:4]) and row[4]
               or re.fullmatch(r'… \d+ more', row[0]) and row[1:] == ['', '', '', '']
               for row in rows[:-1]):
            return True
    return False


if __name__ == '__main__':
    if valid(sys.stdin.read()):
        print('Saved PR body contains a lines-changed table.')
    else:
        sys.exit('Missing or malformed lines-changed table. Run pr-loc and add its output to the PR body.')
