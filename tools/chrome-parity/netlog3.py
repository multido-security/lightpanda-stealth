# List URL requests from a Chrome NetLog: time, method, status, protocol, URL, and request headers.
import json, sys, collections
d = json.load(open(sys.argv[1]))
show_headers = len(sys.argv) > 2 and sys.argv[2] == 'h'
types = {v: k for k, v in d['constants']['logEventTypes'].items()}
by = collections.defaultdict(list)
for e in d['events']:
    by[e['source']['id']].append(e)
rows = []
for src, evs in by.items():
    r = {'url': None, 'method': None, 't': None, 'status': '', 'proto': '', 'hdrs': None, 'mit': False, 'resp': None}
    for e in evs:
        n = types.get(e['type']); p = e.get('params') or {}
        if n == 'URL_REQUEST_START_JOB' and p.get('url'):
            r['url'] = p['url']; r['method'] = p.get('method'); r['t'] = int(e['time'])
        elif n in ('HTTP_TRANSACTION_HTTP2_SEND_REQUEST_HEADERS', 'HTTP_TRANSACTION_QUIC_SEND_REQUEST_HEADERS', 'HTTP_TRANSACTION_SEND_REQUEST_HEADERS'):
            r['proto'] = {'HTTP_TRANSACTION_HTTP2_SEND_REQUEST_HEADERS': 'h2', 'HTTP_TRANSACTION_QUIC_SEND_REQUEST_HEADERS': 'h3'}.get(n, 'h1')
            h = p.get('headers')
            if isinstance(h, dict): h = [f'{k}: {v}' for k, v in h.items()]
            r['hdrs'] = h
        elif n == 'HTTP_TRANSACTION_READ_RESPONSE_HEADERS':
            h = p.get('headers') or []
            if h: r['status'] = h[0]
            r['resp'] = h
            if any(x.lower().startswith('cf-mitigated') for x in h): r['mit'] = True
    if r['url'] and ('topps.com' in r['url'] or 'cloudflare' in r['url']):
        rows.append(r)
rows.sort(key=lambda r: r['t'])
t0 = rows[0]['t']
for r in rows:
    st = r['status'].split(' ')[1] if r['status'] else '-'
    print(f"{r['t'] - t0:6d}ms {r['method'] or '':4s} {st:3s} {r['proto']:2s} {'MITIGATED ' if r['mit'] else ''}{r['url'][:150]}")
    if show_headers and r['hdrs']:
        for h in r['hdrs']:
            print('        >', h[:200])
