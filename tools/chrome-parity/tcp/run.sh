#!/bin/sh
# Capture first, so the first SYN is in the file.
tcpdump -i eth0 -s 0 -U -w /out/cap.pcap 'tcp portrange 80-9000' 2>/out/tcpdump.log &
until grep -q 'listening on' /out/tcpdump.log 2>/dev/null; do sleep 0.05; done
exec node /server.mjs
