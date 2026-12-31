#!/bin/bash
# usage: run_probe.sh NAME [lp-binary]
#
# Serves probe/NAME.html on 127.0.0.1:8766 and opens it in the local Chrome,
# driven by zendriver (headed, in a compositor of its own), and in Lightpanda.
# Each page POSTs a JSON object to /<NAME>_<browser>; this prints every key,
# "same" or "!!DIFF" with both values.
#
# Env: HEADLESS=1 (plain headless Chrome at an exact 1920x1080 viewport),
# SKIP_CHROME=1 (reuse Chrome's last result), CHROME_FLAGS, CHROME_WAIT
# (seconds, default 40), LP_EXTRA (extra fetch flags, e.g.
# "--load-resources worker"), LP_WAIT (ms), LP_LOG (log level), SERIAL=1 (one
# browser at a time, for probes that measure time), WIDTH (of a printed value,
# default 700), PROBES (another directory of probe pages), PARITY_WORK (results and Chrome profiles, default ./work).
#
# Pages need <meta charset="utf-8">, and no script may throw before the POST.
T=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$T/../.." && pwd)
S=${PARITY_WORK:-$T/work}
mkdir -p "$S/results"
N=$1; LP=${2:-$REPO/zig-out/debug/bin/lightpanda}
OUT_LP="$S/results/${N}_lp.json"; OUT_CHROME="$S/results/${N}_chrome.json"
rm -f "$OUT_LP"; [ -z "$SKIP_CHROME" ] && rm -f "$OUT_CHROME"
python3 -I "$T/collect.py" 8766 "$S/results" "${PROBES:-$T/probe}" > "$S/collect.log" 2>&1 & SERVER=$!
trap 'kill $SERVER 2>/dev/null' EXIT
sleep 0.5

chrome() {
  local url="http://127.0.0.1:8766/$N.html#${N}_chrome"
  if [ -z "$HEADLESS" ]; then
    "$T/tcp/headed.sh" python3 -P "$T/zen_probe.py" "$url" "$OUT_CHROME" "${CHROME_WAIT:-40}"
    return
  fi
  # Layout probes: an exact 1920x1080 viewport, which a compositor can't resize.
  google-chrome --headless=new --window-size=1920,1167 --user-data-dir="$S/chrome-headless" --no-first-run --no-default-browser-check "$url" > /dev/null 2>&1 & local pid=$!
  for _ in $(seq 1 $((${CHROME_WAIT:-40} * 5))); do [ -f "$OUT_CHROME" ] && break; sleep 0.2; done
  kill $pid 2>/dev/null
}
lightpanda() {
  timeout 90 "$LP" fetch $LP_EXTRA --log-level ${LP_LOG:-fatal} --wait-ms ${LP_WAIT:-10000} --wait-script "document.title === 'done'" "http://127.0.0.1:8766/$N.html#${N}_lp" > "$S/lp_run.log" 2>&1
}
if [ -n "$SKIP_CHROME" ]; then lightpanda
elif [ -n "$SERIAL" ]; then chrome; lightpanda
else chrome & C=$!; lightpanda; wait $C; fi

python3 -I - "$OUT_CHROME" "$OUT_LP" "${WIDTH:-700}" <<'PY'
import json, sys, os
a = json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
b = json.load(open(sys.argv[2])) if os.path.exists(sys.argv[2]) else {}
if not a or not b:
    sys.exit('no result from ' + ('Chrome' if not a else 'Lightpanda'))
w = int(sys.argv[3])
for k in dict.fromkeys([*a, *b]):
    x, y = a.get(k), b.get(k)
    print(('  same ' if x == y else '!!DIFF ') + k)
    if x != y:
        print('     chrome:', json.dumps(x, ensure_ascii=False)[:w]); print('     lp:    ', json.dumps(y, ensure_ascii=False)[:w])
PY
