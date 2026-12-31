#!/bin/bash
# usage: all.sh lp|chrome [SCENARIO...]: capture the scenarios, then decode.
#
# Every container is up before the first browser starts and stays up until the
# last one ends: a container coming or going changes the host's interfaces,
# and Chrome drops all its sockets when they change.
T=$(cd "$(dirname "$0")" && pwd); B=$1; shift
declare -A S=(
  [h2]="https://tcp.test/ 2" [h1tls]="https://tcp.test:444/ 2" [h1]="http://tcp.test/ 2"
  [ws]="http://tcp.test/ws 3" [wss]="https://tcp.test:444/ws 3" [srvclose]="https://tcp.test:445/one 5"
  [late]="https://tcp.test/late 1" [idle]="https://tcp.test/one 75"
  [cookie]="https://tcp.test/cookie 1" [poll]="https://tcp.test/poll 1" [dl]="https://tcp.test/dl 1"
  [late2]="https://tcp.test/late2 1" [table]="https://tcp.test:446/bodies 5" [table4k]="https://tcp.test:447/bodies 1"
  [bodies]="https://tcp.test:444/bodies 1" [idle5m]="https://tcp.test/one 330" [idle5mh1]="https://tcp.test:444/one 330"
  [ws2]="http://tcp.test/ws2 3" [wss2]="https://tcp.test:444/ws2 3" [abort]="https://tcp.test/abort 1"
  [ws3]="http://tcp.test/ws3 1" [wss3]="https://tcp.test:444/ws3 1"
  [ws3z]="http://tcp.test/ws3?deflate 1" [wss3z]="https://tcp.test:444/ws3?deflate 1"
  [prio]="https://tcp.test/prio 1" [prio2]="https://tcp.test/prio2 1"
  [ws4]="http://tcp.test/ws4 1"
  [late5m]="https://tcp.test/late5m 325" [late5mh1]="https://tcp.test:444/late5m 325"
  [late75h1]="https://tcp.test:444/late75 78" [cachemode]="https://tcp.test:444/cachemode 1"
  [nav]="https://tcp.test/nav 1" [navh1]="https://tcp.test:444/nav 1"
)
[ $# = 0 ] && set -- idle poll late h2 h1tls h1 ws wss srvclose cookie dl nav navh1
mkdir -p "$T/work"
[ -f "$T/work/resolve.so" ] || cc -shared -fPIC -o "$T/work/resolve.so" "$T/resolve.c"
for n in "$@"; do
  mkdir -p "$T/work/$n.$B"; C=lp-tcpcap-$n-$B
  docker rm -f "$C" >/dev/null 2>&1
  docker run -d --rm --name "$C" -v "$T/work/$n.$B:/out" lp-tcpcap >/dev/null &
done
wait
for n in "$@"; do docker exec "lp-tcpcap-$n-$B" sh -c 'rm -f /out/trace.txt; until nc -z 127.0.0.1 447; do sleep 0.05; done'; done
# Four at a time: a Chrome is about 400 MB.
printf '%s\n' "$@" | while read -r n; do echo "$n ${S[$n]}"; done |
  $([ "$B" = chrome ] && echo "$T/headed.sh") xargs -P "${JOBS:-4}" -L 1 "$T/capture.sh" "$B"
for n in "$@"; do
  C=lp-tcpcap-$n-$B
  docker exec "$C" sh -c 'kill $(pidof tcpdump); sleep 0.2; chmod a+rw /out/*'
  docker stop -t 0 "$C" >/dev/null &
done
wait
docker run --rm --network none -v "$T/work:/w" lp-tcpcap sh /flow.sh $(printf "/w/%s.$B " "$@")
