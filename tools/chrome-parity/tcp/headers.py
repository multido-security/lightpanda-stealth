"""Decode a capture's client HEADERS blocks byte by byte.

usage: headers.py NAME...   (work/NAME.chrome against work/NAME.lp)
"""
import json, subprocess, sys, pathlib

W = pathlib.Path(__file__).parent / "work"


def blocks(d):
    out = subprocess.run(
        ["docker", "run", "--rm", "--network", "none", "-v", f"{W}:/w", "lp-tcpcap", "tshark", "-r", f"/w/{d}/cap.pcap",
         "-o", f"tls.keylog_file:/w/{d}/keys.log", "-Y", "http2.type==1 && tcp.dstport<1024", "-T", "json", "-x", "-J", "http2"],
        capture_output=True, text=True).stdout
    res = []

    def walk(o):
        if isinstance(o, dict):
            if "http2.headers_raw" in o:
                hs = o.get("http2.header")
                hs = hs if isinstance(hs, list) else [hs]
                res.append((o.get("http2.streamid"), o.get("http2.headers.weight", "-"), o["http2.headers_raw"][0],
                            [(h.get("http2.header.name"), h.get("http2.header.value"), h.get("http2.header.repr")) for h in hs if h]))
            for v in o.values():
                walk(v)
        elif isinstance(o, list):
            for v in o:
                walk(v)

    walk(json.loads(out, object_pairs_hook=merge))
    return res


def merge(pairs):
    # tshark repeats a key once per header.
    d = {}
    for k, v in pairs:
        if k in d:
            d[k] = (d[k] if isinstance(d[k], list) and k == "http2.header" else [d[k]]) + [v]
        else:
            d[k] = v
    return d


for n in sys.argv[1:]:
    c, l = blocks(f"{n}.chrome"), blocks(f"{n}.lp")
    print(f"== {n}: {len(c)} HEADERS from Chrome, {len(l)} from Lightpanda")
    for (sid, w, raw, hs), (sid2, w2, raw2, hs2) in zip(c, l):
        path = next((v for k, v, _ in hs if k == ":path"), "?")
        path2 = next((v for k, v, _ in hs2 if k == ":path"), "?")
        same = raw == raw2 and w == w2
        print(f"  s{sid} {path} / {path2} weight {w}/{w2} {len(raw)//2}/{len(raw2)//2} bytes: {'SAME' if same else 'DIFF'}")
        if not same:
            for i in range(max(len(hs), len(hs2))):
                a, b = hs[i] if i < len(hs) else None, hs2[i] if i < len(hs2) else None
                if a != b:
                    print("      chrome:", a, "\n      lp:    ", b)
