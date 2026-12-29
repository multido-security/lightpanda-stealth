import sys
from perfetto.trace_processor import TraceProcessor, TraceProcessorConfig
tp = TraceProcessor(trace=sys.argv[1], config=TraceProcessorConfig(load_timeout=120))
def args(aid):
    if aid is None: return {}
    return {r.key.replace('debug.data.', '').replace('debug.', ''): r.display_value for r in tp.query(f"select key, display_value from args where arg_set_id={aid}")}
ws = list(tp.query("select id, ts, track_id from slice where name = 'WebSocketCreate' order by ts limit 1"))[0]
track = ws.track_id
lo = ws.ts - int(float(sys.argv[2]) * 1e6); hi = ws.ts + int(float(sys.argv[3]) * 1e6)
names = ('TimerInstall', 'TimerFire', 'TimerRemove', 'EventDispatch', 'ResourceSendRequest', 'ResourceFinish', 'ResourceReceiveResponse', 'WebSocketCreate', 'SchedulePostMessage', 'HandlePostMessage', 'XHRReadyStateChange', 'XHRLoad', 'FireIdleCallback', 'FireAnimationFrame', 'RequestAnimationFrame')
q = "select ts, dur, name, depth, arg_set_id from slice where track_id=%d and ts between %d and %d and (name in (%s) or (name='RunMicrotasks' and dur > 5000000) or (name='FunctionCall' and dur > 3000000)) order by ts" % (track, lo, hi, ','.join("'%s'" % n for n in names))
last = None
for r in tp.query(q):
    a = args(r.arg_set_id)
    if r.name in ('RequestAnimationFrame', 'FireAnimationFrame'):
        continue
    keep = {}
    for k in ('type', 'url', 'timerId', 'timeout', 'functionName', 'initiator.fetchType', 'resourceType', 'stackTrace[0].columnNumber', 'readyState', 'didFail', 'encodedDataLength'):
        if k in a: keep[k] = (a[k] or '')[:70]
    print(f"{(r.ts - ws.ts)/1e6:9.2f}ms d{r.depth} {r.name} dur={r.dur/1e6:.2f} {keep}")
