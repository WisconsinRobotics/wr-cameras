# wr-cameras

Quick proof of concept for streaming using GStreamer & RTSP.

If you are on VSCode, you may need to add the following to your `settings.json`:
```json
"terminal.integrated.env.linux": {
	"GTK_PATH": null,
	"GIO_MODULE_DIR": null
}
```

## Running

`make stream` (on the Pi) and `make receive IP=...` (on the laptop) start in
the background and give the terminal back. Then:

- `make logs` opens a tmux grid with one pane per log: the main process plus
  one per stream, with new panes appearing as cameras connect. `Ctrl-b d`
  leaves it; `make logs` again re-attaches.
- `make kill` stops the streamer and receiver (and MediaMTX with it).

Everything goes to `logs/` (gitignored): `streamer.log`, `streamer/<camera>.log`,
and the same for the receiver. Per-stream logs restart empty on each run but
keep earlier crashes within a run, so a pipeline's error stays above its
restart marker.

## Networking: why UDP

The cameras have to stream over limited, lossy links (radio, weak WiFi), so the
RTSP transport is **UDP on purpose**, on both the streamer (`rtspclientsink
protocols=udp`) and the receiver (`rtspsrc protocols=udp`). Don't switch to TCP:
over a lossy link TCP retransmits and stalls, so latency grows without bound and
the video freezes. UDP keeps the latency low and accepts some lost packets.

Because packets do get lost, the pipeline is tuned so that loss stays visible
only briefly:

- **Encoder (`streamer.py`).** `x264enc intra-refresh=true key-int-max=15`
  refreshes the picture as a rolling stripe instead of sending whole keyframes.
  A lost packet smears the image for at most 15 frames (0.5 s at 30 fps), and
  there are no periodic keyframe bursts to overflow the link.
  `vbv-buf-capacity=200` caps bitrate spikes. `slice-max-size=1200` cuts each
  frame into slices that fit in one RTP packet, so a lost packet costs one
  slice instead of the rest of the frame. Lower `bitrate` if the link is
  tighter than about 1.5 Mbit/s per camera.
  On the Orange Pi the streamer uses the hardware encoder (`mpph264enc`) if
  it passes a quick test at startup, and falls back to x264 otherwise. The
  hardware encoder has no intra refresh, so it sends a full keyframe every 15
  frames instead: recovery time is the same, but the bitrate is burstier.
- **Receiver (`receiver.py`).** `latency=50` gives the jitter buffer 50 ms, so
  packets that arrive late or out of order still get used instead of being
  dropped. `udp-buffer-size` absorbs bursts. Linux caps the buffer at
  `net.core.rmem_max` (about 208 KB by default); to raise the cap, run:
  `sudo sysctl -w net.core.rmem_max=2097152`.
Short horizontal smears that clear on their own are packet loss. Smears that
never clear point to a different problem.
