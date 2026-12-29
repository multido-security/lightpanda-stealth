#!/bin/bash
# usage: run_probe.sh NAME [lp-binary]
#
# Serves probe/NAME.html on 127.0.0.1:8766, opens it in the local Chrome, then
# in Lightpanda. Each page POSTs a JSON object to /<NAME>_<browser>; this
# prints every key, "same" or "!!DIFF" with both values.
#
# Env: HEADLESS=1 (headless Chrome at an exact 1920x1080 viewport),
# SKIP_CHROME=1 (reuse Chrome's last result), CHROME_FLAGS, CHROME_WAIT
# (half-seconds, default 40), LP_EXTRA (extra fetch flags, e.g.
# "--load-resources worker"), LP_WAIT (ms), LP_LOG (log level),
# PARITY_WORK (results and Chrome profiles, default ./work next to this file).
#
# Pages need <meta charset="utf-8">, and no script may throw before the POST.
T=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$T/../.." && pwd)
S=${PARITY_WORK:-$T/work}
mkdir -p "$S/results"
N=$1; LP=${2:-$REPO/zig-out/debug/bin/lightpanda}
rm -f "$S/results/${N}_lp.json"; [ -z "$SKIP_CHROME" ] && rm -f "$S/results/${N}_chrome.json"
(python3 -I "$T/collect.py" 8766 "$S/results" "$T/probe" > "$S/collect.log" 2>&1 & echo $! > "$S/collect.pid") && sleep 1
if [ -z "$SKIP_CHROME" ]; then
  if [ -n "$HEADLESS" ]; then
    # Layout probes: an exact 1920x1080 viewport, which a compositor can't resize.
    (google-chrome --headless=new --window-size=1920,1167 --user-data-dir="$S/chrome-headless" --no-first-run --no-default-browser-check "http://127.0.0.1:8766/$N.html#${N}_chrome" > /dev/null 2>&1 & echo $! > "$S/chrome.pid")
  else
    (google-chrome $CHROME_FLAGS --user-data-dir="$S/chrome-headful" --no-first-run --no-default-browser-check --new-window "http://127.0.0.1:8766/$N.html#${N}_chrome" > /dev/null 2>&1 & echo $! > "$S/chrome.pid")
  fi
  for i in $(seq 1 ${CHROME_WAIT:-40}); do [ -f "$S/results/${N}_chrome.json" ] && break; sleep 0.5; done
  kill $(cat "$S/chrome.pid") 2>/dev/null
fi
timeout 90 "$LP" fetch $LP_EXTRA --log-level ${LP_LOG:-fatal} --wait-ms ${LP_WAIT:-10000} --wait-script "document.title === 'done'" "http://127.0.0.1:8766/$N.html#${N}_lp" > "$S/lp_run.log" 2>&1
kill $(cat "$S/collect.pid")
python3 -I - "$S/results/${N}_chrome.json" "$S/results/${N}_lp.json" <<'PY'
import json, sys, os
a = json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
b = json.load(open(sys.argv[2])) if os.path.exists(sys.argv[2]) else {}
for k in sorted(set(a) | set(b), key=lambda k: list(a).index(k) if k in a else 999):
    x, y = a.get(k), b.get(k)
    print(('  same ' if x == y else '!!DIFF ') + k)
    if x != y:
        print('     chrome:', json.dumps(x)[:700]); print('     lp:    ', json.dumps(y)[:700])
PY
