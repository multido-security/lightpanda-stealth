#!/bin/bash
# usage: capture.sh chrome|lp NAME URL [HOLD_S], for a container all.sh started.
#
# One browser, one URL, one capture: work/NAME.<browser>/{cap.pcap,keys.log}.
# TRACE=1 also straces the client's socket calls into trace.txt (TRACE_CALLS
# picks others, as for strace -e trace=).
# LP=<binary> picks the Lightpanda build (default: the debug one), LP_ARGS adds
# options (--http-debug for libcurl's log).
T=$(cd "$(dirname "$0")" && pwd)
B=$1 N=$2 URL=$3 HOLD=${4:-1}
LP=${LP:-$T/../../../zig-out/debug/bin/lightpanda}
OUT=$T/work/$N.$B C=lp-tcpcap-$N-$B
IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$C")
if [ "$B" = chrome ]; then
  timeout 400 python3 "$T/chrome.py" "$IP" "$URL" "$HOLD" ${TRACE:+"$OUT/trace.txt"} > "$OUT/client.log" 2>&1
else
  R="env LD_PRELOAD=$T/work/resolve.so TCP_IP=$IP"
  [ -n "$TRACE" ] && R="strace -f -qq -tt -yy -e trace=${TRACE_CALLS:-socket,connect,setsockopt,bind,shutdown} -o $OUT/trace.txt -E LD_PRELOAD=$T/work/resolve.so -E TCP_IP=$IP"
  # The page, then HOLD more seconds with it open.
  timeout 400 $R "$LP" fetch --insecure-disable-tls-host-verification --log-level warn $LP_ARGS \
    --wait-ms $((HOLD * 1000 + 30000)) \
    --wait-script "(document.title === 'done' || document.title === 'one') && ((globalThis.__t ??= Date.now()), Date.now() - __t >= $HOLD * 1000)" \
    "$URL" > "$OUT/client.log" 2>&1
fi
sleep 0.3
echo "$N.$B: $(stat -c %s "$OUT/cap.pcap") bytes; $(head -c 300 "$OUT/client.log")"
