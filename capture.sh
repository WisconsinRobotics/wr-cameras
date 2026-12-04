#!/usr/bin/env bash
# Debug capture for lossy links: shows every stream like the receiver does and
# records the RTP packets exactly as the depayloader gets them (gaps included),
# so the session can be replayed later through any decoder setting.
#
#   ./capture.sh 10.42.0.246        # Ctrl-C to stop
#
# Output: logs/captures/<time>/<stream>.gdp, <stream>.log, stats.log
set -u
IP=${1:?usage: $0 <streamer ip>}
OUT="$(dirname "$0")/logs/captures/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
# VSCode's snap terminal points these at snap libraries that crash GStreamer.
unset GIO_MODULE_DIR GTK_PATH

streams=$(curl -s --max-time 5 "http://$IP:9997/v3/paths/list" |
	python3 -c 'import json,sys; print(" ".join(i["name"] for i in json.load(sys.stdin)["items"] if i["ready"]))')
[ -n "$streams" ] || { echo "No ready streams at $IP"; exit 1; }
echo "Capturing: $streams -> $OUT"

pids=()
for s in $streams; do
	gst-launch-1.0 -e rtspsrc "location=rtsp://$IP:8554/$s" protocols=udp latency=50 udp-buffer-size=2097152 \
		! tee name=t \
		t. ! queue ! gdppay ! filesink "location=$OUT/$s.gdp" \
		t. ! queue leaky=downstream max-size-buffers=50 ! rtph264depay ! h264parse ! decodebin \
		! videoconvert ! textoverlay "text=capture $s" valignment=top halignment=left \
		! videoconvert ! autovideosink sync=false \
		>"$OUT/$s.log" 2>&1 &
	pids+=($!)
done

# Loss as each reader (this script, and the receiver if running) reports it
# back over RTCP (reportedLost is cumulative, 24-bit signed), plus round-trip
# time, once a second.
(
	while :; do
		echo "== $(date +%T.%N | cut -c1-12) ping $(ping -c1 -W1 "$IP" | grep -o 'time=[0-9.]* ms' || echo timeout)"
		curl -s --max-time 1 "http://$IP:9997/v3/rtspsessions/list" | python3 -c '
import json, sys
for s in json.load(sys.stdin)["items"]:
    if s["state"] == "read":
        print(s["path"], s["remoteAddr"], "sent", s["outboundRTPPackets"], "reportedLost", s["outboundRTPPacketsReportedLost"])' 2>/dev/null
		sleep 1
	done
) >"$OUT/stats.log" &
stats=$!

# gst-launch -e turns SIGINT into end-of-stream, so the files are closed
# cleanly. The stats loop gets TERM: a script's background jobs ignore SIGINT.
trap 'kill -INT "${pids[@]}" 2>/dev/null; kill $stats 2>/dev/null' INT TERM
wait  # returns early when the trap fires...
wait  # ...so wait again for the pipelines to finish writing
echo "Saved to $OUT"
