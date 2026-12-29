import sys
from perfetto.trace_processor import TraceProcessor, TraceProcessorConfig
tp = TraceProcessor(trace=sys.argv[1], config=TraceProcessorConfig(load_timeout=120))
def args(aid):
    if aid is None: return {}
    return {r.key: r.display_value for r in tp.query(f"select key, display_value from args where arg_set_id={aid}")}
ws = list(tp.query("select id, ts, name, dur, track_id, arg_set_id from slice where name like '%WebSocket%' order by ts"))
print(len(ws), 'websocket slices')
t0 = None
for r in ws[:6]:
    print('==', r.id, r.ts, r.name, r.dur)
    for k, v in args(r.arg_set_id).items():
        print('    ', k, '=', (v or '')[:200])
if ws:
    first = ws[0]
    print('--- ancestors of', first.id)
    for a in tp.query(f"select id, ts, name, dur, depth, arg_set_id from ancestor_slice({first.id}) order by depth"):
        aa = args(a.arg_set_id)
        brief = {k: (v or '')[:120] for k, v in aa.items() if any(x in k for x in ('type', 'url', 'functionName', 'scriptName', 'timerId', 'timeout', 'lineNumber', 'columnNumber', 'frame'))}
        print('  depth', a.depth, a.name, a.ts, a.dur, brief)
