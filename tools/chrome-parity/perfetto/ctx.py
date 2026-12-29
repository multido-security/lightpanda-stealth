import sys
from perfetto.trace_processor import TraceProcessor, TraceProcessorConfig
tp = TraceProcessor(trace=sys.argv[1], config=TraceProcessorConfig(load_timeout=120))
def args(aid):
    if aid is None: return {}
    return {r.key: r.display_value for r in tp.query(f"select key, display_value from args where arg_set_id={aid}")}
ws = list(tp.query("select id, ts, track_id from slice where name = 'WebSocketCreate' order by ts limit 1"))[0]
track = ws.track_id
lo = ws.ts - int(float(sys.argv[2]) * 1e6); hi = ws.ts + int(float(sys.argv[3]) * 1e6)
skip = {'RunTask', 'UpdateCounters', 'V8.BytecodeBudgetInterrupt', 'V8.HandleInterrupts', 'V8.StackGuard', 'V8.BytecodeBudgetInterruptWithStackCheck', 'IntersectionObserverController::computeIntersections'}
rows = tp.query(f"select id, ts, dur, name, depth, arg_set_id from slice where track_id={track} and ts between {lo} and {hi} order by ts")
for r in rows:
    if r.name in skip: continue
    a = args(r.arg_set_id)
    keep = {}
    for k, v in a.items():
        kk = k.replace('debug.data.', '').replace('debug.', '')
        if any(x in kk for x in ('type', 'url', 'timerId', 'timeout', 'singleShot', 'stackTrace[0].columnNumber', 'requestId', 'priority', 'initiator', 'renderBlocking', 'resourceType', 'functionName')):
            keep[kk] = (v or '')[:90]
    print(f"{(r.ts - ws.ts)/1e6:9.2f}ms d{r.depth} {r.name} dur={r.dur/1e6:.2f} {keep}")
