"""Diff the HTTP/1.1 requests of two captures. usage: h1.py NAME... (work/NAME.chrome vs .lp)"""
import difflib, pathlib, subprocess, sys

W = pathlib.Path(__file__).parent / "work"


def requests(d):
    out = subprocess.run(
        ["docker", "run", "--rm", "--network", "none", "-v", f"{W}:/w", "lp-tcpcap", "tshark", "-r", f"/w/{d}/cap.pcap",
         "-o", f"tls.keylog_file:/w/{d}/keys.log", "-Y", "http.request", "-T", "fields", "-E", "separator=|", "-E", "aggregator=\x1f",
         "-e", "http.request.method", "-e", "http.request.uri", "-e", "http.request.line"], capture_output=True, text=True).stdout
    res = {}
    for line in out.splitlines():
        m, u, h = line.split("|", 2)
        res[f"{m} {u}"] = [x.replace("\\r\\n", "") for x in h.split("\x1f")]
    return res


for n in sys.argv[1:]:
    a, b = requests(f"{n}.chrome"), requests(f"{n}.lp")
    print(f"== {n}\n  order chrome: {', '.join(a)}\n  order lp:     {', '.join(b)}")
    for k in a:
        if a[k] == b.get(k):
            print("  SAME", k)
        elif k in b:
            print("  DIFF", k)
            for l in difflib.unified_diff(a[k], b[k], "chrome", "lp", lineterm="", n=0):
                if not l.startswith(("---", "+++", "@@")):
                    print("     ", l)
