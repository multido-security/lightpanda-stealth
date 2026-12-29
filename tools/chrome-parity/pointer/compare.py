# Diffs two probe runs' event streams, field by field, parent page and iframe.
# usage: python3 -I compare.py RESULTS_DIR TAG_A TAG_B
import difflib, json, os, sys

d, a, b = sys.argv[1:4]
F = ['type', 'target', 'movementX', 'movementY', 'clientX', 'clientY', 'button', 'buttons', 'pressure', 'related']
SKIP = {'pointerrawupdate'}


def load(name):
    path = os.path.join(d, name + '.json')
    if not os.path.exists(path):
        return None
    out = []
    for e in json.load(open(path)):
        if e['type'] in SKIP or (e['type'].endswith('enter') and e['target'] == '#document'):
            continue
        out.append(repr(tuple(e.get(f) for f in F)))
    return out


for part in ['-top2', '-top', '']:
    x, y = load(a + part), load(b + part)
    if x is None or y is None:
        continue
    print('==', part or 'iframe', len(x), len(y))
    for line in difflib.unified_diff(x, y, a, b, n=0, lineterm=''):
        print(line)
