"""Resolve a V8 --prof log's ticks against Lightpanda's own symbols.

usage: python3 -I v8_ticks.py V8LOG BINARY [TOP] [T0_MS T1_MS]

Capture: run lightpanda from an empty directory with
`--v8_flags_unsafe --prof`; V8 writes isolate-*-v8.log there (the page's
is the large one). Node's --prof-process can't place ticks in the non-PIE
lightpanda executable (the log gives it a negative base); this script reads
the executable's symbols with nm instead, and libc_v8.so's at the logged base.

Prints the VM-state split, then the functions ticks land in (self) and the
Lightpanda functions on the stack (inclusive), for ticks in [T0, T1) ms of the
log's clock when given.
"""
import bisect
import collections
import os
import subprocess
import sys
import tempfile

STATES = {0: 'JS', 1: 'GC', 2: 'PARSER', 3: 'BYTECODE_COMPILER', 4: 'COMPILER',
          5: 'OTHER', 6: 'EXTERNAL', 7: 'ATOMICS_WAIT', 8: 'IDLE', 9: 'LOGGING'}


def load_symbols(path, base=0):
    cache = os.path.join(os.environ.get('TICKS_CACHE', tempfile.gettempdir()), 'nm_' + os.path.basename(path) + '.txt')
    if not os.path.exists(cache) or os.path.getmtime(cache) < os.path.getmtime(path):
        out = subprocess.run(['nm', '--defined-only', '-n', path], capture_output=True, text=True).stdout
        if not out.strip():
            out = subprocess.run(['nm', '-D', '--defined-only', '-n', path], capture_output=True, text=True).stdout
        with open(cache, 'w') as f:
            f.write(out)
    addrs, names = [], []
    for line in open(cache):
        parts = line.split(' ', 2)
        if len(parts) < 3 or parts[1] not in 'tTwW':
            continue
        addrs.append(int(parts[0], 16) + base)
        names.append(parts[2].strip())
    return addrs, names


def main():
    log, binary = sys.argv[1], sys.argv[2]
    top = int(sys.argv[3]) if len(sys.argv) > 3 else 30
    window = (float(sys.argv[4]) * 1000, float(sys.argv[5]) * 1000) if len(sys.argv) > 5 else None

    libs = []  # (start, end, path)
    code = []  # (start, size, name) of JS code objects
    ticks = []
    for line in open(log, errors='replace'):
        if line.startswith('shared-library,'):
            parts = line.rstrip('\n').split(',')
            path = parts[1]
            start = int(parts[2], 16) & 0xffffffffffffffff
            end = int(parts[3], 16) & 0xffffffffffffffff
            libs.append((start, end, path))
        elif line.startswith('code-creation,'):
            parts = line.rstrip('\n').split(',', 6)
            try:
                rest = parts[6].rsplit(',', 2)
                tier = rest[-1] if len(rest) == 3 else ''
                code.append((int(parts[4], 16), int(parts[5]), parts[1] + tier + ':' + rest[0][:70]))
            except (ValueError, IndexError):
                pass
        elif line.startswith('tick,'):
            parts = line.rstrip('\n').split(',')
            pc = int(parts[1], 16)
            t = int(parts[2])
            state = int(parts[5])
            stack = []
            for p in parts[6:]:
                if p.startswith('0x'):
                    stack.append(int(p, 16))
            ticks.append((t, pc, state, stack))

    tables = []
    exe_syms = load_symbols(binary)
    tables.append((0x1000000, 0x10000000, exe_syms, 'lp'))
    for start, end, path in libs:
        if path.endswith('libc_v8.so'):
            tables.append((start, end, load_symbols(path, start), 'v8'))
    code.sort()
    code_starts = [c[0] for c in code]

    def resolve(pc):
        for start, end, (addrs, names), tag in tables:
            if start <= pc < end:
                i = bisect.bisect_right(addrs, pc) - 1
                if i >= 0:
                    return tag, names[i]
                return tag, '?'
        i = bisect.bisect_right(code_starts, pc) - 1
        if i >= 0 and pc < code[i][0] + code[i][1]:
            return 'js', code[i][2]
        for start, end, path in libs:
            if start <= pc < end:
                return 'lib', os.path.basename(path)
        return '?', hex(pc)

    if window:
        ticks = [x for x in ticks if window[0] <= x[0] < window[1]]
    n = len(ticks)
    print(f'{n} ticks')
    states = collections.Counter(STATES.get(s, s) for _, _, s, _ in ticks)
    print('states:', ', '.join(f'{k} {v} ({100 * v / max(n, 1):.0f}%)' for k, v in states.most_common()))

    by_state_tag = collections.Counter()
    for _, pc, state, stack in ticks:
        by_state_tag[(STATES.get(state, state), resolve(pc)[0])] += 1
    print('state x where:', ', '.join(f'{k[0]}/{k[1]} {v}' for k, v in by_state_tag.most_common(14)))
    self_c = collections.Counter()
    incl = collections.Counter()
    for _, pc, state, stack in ticks:
        tag, name = resolve(pc)
        self_c[(tag, name)] += 1
        seen = set()
        for frame in [pc] + stack:
            tag, name = resolve(frame)
            if tag != 'lp' or name in seen:
                continue
            seen.add(name)
            incl[name] += 1
    print('\nself:')
    for (tag, name), c in self_c.most_common(top):
        print(f'  {c:5d} {100 * c / max(n, 1):5.1f}% [{tag}] {name[:150]}')
    js_top = collections.Counter()
    for _, pc, state, stack in ticks:
        for frame in [pc] + stack:
            tag, name = resolve(frame)
            if tag == 'js':
                js_top[name] += 1
                break
        else:
            js_top['(no JS frame)'] += 1
    print('\ninnermost JS function (with what it calls):')
    for name, c in js_top.most_common(top):
        print(f'  {c:5d} {100 * c / max(n, 1):5.1f}% {name[:150]}')
    print('\nlightpanda functions on the stack (inclusive):')
    for name, c in incl.most_common(top):
        print(f'  {c:5d} {100 * c / max(n, 1):5.1f}% {name[:150]}')


main()
