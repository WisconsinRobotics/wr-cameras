"""Log and PID files for the streamer and receiver, all under logs/.

    logs/<side>.log           main process output (written by run.sh)
    logs/<side>.pid           PID of the running process, for `make kill`
    logs/<side>/<stream>.log  one per GStreamer pipeline, for `make logs`
"""

import atexit
import os
import subprocess
import time
from pathlib import Path

LOG_ROOT = Path(__file__).with_name("logs")


def start_run(side) -> Path:
	"""Record our PID and give this run an empty logs/<side>/, so the grid
	doesn't show cameras from an earlier run that aren't connected now.

	Call this before registering other atexit cleanup: atexit runs in reverse,
	so the PID file goes last and `make kill` waits for the whole cleanup."""
	log_dir = LOG_ROOT / side
	log_dir.mkdir(parents=True, exist_ok=True)
	for old in log_dir.glob("*.log"):
		old.unlink()

	pid_file = LOG_ROOT / f"{side}.pid"
	pid = str(os.getpid())
	pid_file.write_text(pid)

	def remove_pid_file():
		# Only our own: don't delete the file of a newer run that replaced us.
		if pid_file.exists() and pid_file.read_text() == pid:
			pid_file.unlink()

	atexit.register(remove_pid_file)
	return log_dir


def launch(log_dir, name, args) -> subprocess.Popen:
	"""Run gst-launch-1.0 with `args`, appending its output to <name>.log.

	Appending (not truncating) keeps a crashed pipeline's output above the
	restart marker, which is usually the line you want."""
	path = Path(log_dir) / f"{name}.log"
	with path.open("a") as log:
		log.write(f"\n=== {time.strftime('%H:%M:%S')} launching {name} ===\n")
		log.flush()
		# gst-launch prints state changes with g_print (stdout), which is fully
		# buffered when not a terminal; stdbuf makes it line-buffered so the
		# log is live. The child keeps its own copy of the fd after we close ours.
		return subprocess.Popen(
			["stdbuf", "-oL", "gst-launch-1.0", *args],
			stdout=log, stderr=subprocess.STDOUT,
		)
