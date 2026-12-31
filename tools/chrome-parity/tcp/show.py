"""Print what the client put on the wire. usage: show.py [--acks] [--server] DIR..."""
import sys

H2 = ["DATA", "HEADERS", "PRIORITY", "RST_STREAM", "SETTINGS", "PUSH_PROMISE", "PING", "GOAWAY", "WINDOW_UPDATE", "CONTINUATION"]
COLS = "t stream dport sport flags win seq len opts ttl tos ipf otype ctype rlen h2type h2len h2flags h2sid method uri wsop wslen alert wu".split()


def rows(d):
    for line in open(f"{d}/flow.tsv"):
        r = dict(zip(COLS, line.rstrip("\n").split("\t")))
        r["client"] = int(r["dport"]) < 1024
        yield r


def describe(r):
    flags = r["flags"].replace("·", "")
    out = [f"{flags:3} len={r['len']:>5}"]
    if r["rlen"]:
        out.append("rec[" + r["rlen"] + "]")
    if r["h2type"]:
        wu = iter(r["wu"].split(",") if r["wu"] else [])
        fr = []
        for t, l, f, s in zip(*(r[k].split(",") for k in ("h2type", "h2len", "h2flags", "h2sid"))):
            n = H2[int(t)] if int(t) < 10 else t
            fr.append(f"{n}({l},{int(f, 16):#x},s{s}{',+' + next(wu, '?') if n == 'WINDOW_UPDATE' else ''})")
        out.append(" ".join(fr))
    if r["method"]:
        out.append(f"{r['method']} {r['uri']}")
    if r["wsop"]:
        out.append(f"ws op={r['wsop']} len={r['wslen']}")
    if r["alert"]:
        out.append(f"alert={r['alert']}")
    if "S" in flags:
        out.append("opts=" + r["opts"][:12] + ".. win=" + r["win"])
    return " ".join(out)


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    for d in args:
        print(f"== {d}")
        last = {}
        for r in rows(d):
            bare = r["len"] == "0" and r["flags"].replace("·", "") == "A"
            if bare and "--acks" not in sys.argv:
                continue
            if not r["client"] and "--server" not in sys.argv and not ("F" in r["flags"] or "R" in r["flags"]):
                continue
            side = "C" if r["client"] else "   S"
            print(f"{float(r['t']):9.4f} #{r['stream']}:{r['dport'] if r['client'] else r['sport']} {side} {describe(r)}")
