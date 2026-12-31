#!/bin/sh
# usage: flow.sh DIR... (container paths): decoded packets, tab-separated.
for d in "$@"; do
  tshark -r "$d/cap.pcap" -o tls.keylog_file:"$d/keys.log" \
    -o tcp.relative_sequence_numbers:TRUE \
    -T fields -E separator=/t -E occurrence=a -E aggregator=, \
    -e frame.time_relative -e tcp.stream -e tcp.dstport -e tcp.srcport \
    -e tcp.flags.str -e tcp.window_size_value -e tcp.seq -e tcp.len -e tcp.options \
    -e ip.ttl -e ip.dsfield -e ip.flags \
    -e tls.record.opaque_type -e tls.record.content_type -e tls.record.length \
    -e http2.type -e http2.length -e http2.flags -e http2.streamid \
    -e http.request.method -e http.request.uri -e websocket.opcode -e websocket.payload_length \
    -e tls.alert_message.desc -e http2.window_update.window_size_increment \
    2>/dev/null > "$d/flow.tsv"
done
