#!/usr/bin/env bash
# Background runner and log viewer behind `make stream|receive|logs|kill`.
#
#   run.sh start <side> <script.py> [args...]   start detached, print help
#   run.sh kill                                 stop streamer and receiver
#   run.sh logs                                 tmux grid of every log
#
# Everything lives in logs/ (see pipelogs.py for the layout).
set -euo pipefail
cd "$(dirname "$0")"

LOGS=logs
SESSION=wr-logs
SIDES=(streamer receiver)

# PID from logs/<side>.pid if that process is still alive, else nothing.
running_pid() {
	local pid
	pid=$(cat "$LOGS/$1.pid" 2>/dev/null) || return 1
	kill -0 "$pid" 2>/dev/null && echo "$pid"
}

start() {
	local side=$1; shift
	mkdir -p "$LOGS"
	if pid=$(running_pid "$side"); then
		echo "The $side is already running (pid $pid). Use 'make kill' first." >&2
		exit 1
	fi
	rm -f "$LOGS/$side.pid"

	# setsid: own session, so closing this terminal (SIGHUP) doesn't stop it.
	# -u: unbuffered, so the log is live.
	setsid uv run python -u "$@" >"$LOGS/$side.log" 2>&1 </dev/null &
	local launcher=$!

	# The Python process writes its PID file once it's up. If the launcher
	# dies first, startup failed: show why.
	for _ in $(seq 100); do
		pid=$(running_pid "$side") && break
		if ! kill -0 "$launcher" 2>/dev/null; then
			echo "The $side failed to start. Last lines of $LOGS/$side.log:" >&2
			tail -n 20 "$LOGS/$side.log" >&2
			exit 1
		fi
		sleep 0.1
	done
	[[ -n ${pid:-} ]] || { echo "The $side hasn't started after 10 s; check $LOGS/$side.log." >&2; exit 1; }

	cat <<-EOF
	The $side is running in the background (pid $pid).

	  make logs   watch every log in a tmux grid (Ctrl-b d to leave it)
	  make kill   stop the streamer and receiver

	Logs are in $LOGS/: $side.log for the $side, $side/<stream>.log per stream.
	EOF
}

kill_all() {
	local any=0 pid
	for side in "${SIDES[@]}"; do
		pid=$(running_pid "$side") || { rm -f "$LOGS/$side.pid"; continue; }
		any=1
		echo "Stopping the $side (pid $pid)..."
		kill -TERM "$pid"
		# Cleanup stops each pipeline (up to 5 s) and the MediaMTX container.
		for _ in $(seq 300); do
			kill -0 "$pid" 2>/dev/null || break
			sleep 0.1
		done
		if kill -0 "$pid" 2>/dev/null; then
			echo "The $side didn't exit in 30 s; killing it. Leftover gst-launch-1.0" \
				"processes or MediaMTX containers may need stopping by hand." >&2
			kill -KILL "$pid"
		fi
		rm -f "$LOGS/$side.pid"
	done
	((any)) && echo "Stopped." || echo "Nothing is running."
}

# Main logs first, then per-stream ones.
log_files() {
	compgen -G "$LOGS/*.log" || true
	compgen -G "$LOGS/*/*.log" || true
}

add_pane() {
	local file=$1 pane
	local title=${file#"$LOGS"/}
	pane=$(tmux split-window -d -P -F '#{pane_id}' -t "$SESSION:0" "tail -n +1 -F '$file'") || return 1
	tmux select-pane -t "$pane" -T "${title%.log}"
	tmux select-layout -t "$SESSION:0" tiled >/dev/null
}

# Runs in the background for as long as the session exists, giving each new
# log (a camera that connects later, or the other side starting) a pane.
watch_logs() {
	declare -A shown=()
	local file
	for file in "$@"; do shown[$file]=1; done
	while tmux has-session -t "$SESSION" 2>/dev/null; do
		while read -r file; do
			# Not marked shown if tmux had no room for it: retried next pass.
			[[ -n $file && -z ${shown[$file]:-} ]] && add_pane "$file" && shown[$file]=1
		done < <(log_files)
		sleep 1
	done
}

logs() {
	if ! tmux has-session -t "$SESSION" 2>/dev/null; then
		mapfile -t files < <(log_files)
		if ((${#files[@]} == 0)); then
			echo "No logs yet: start something with 'make stream' or 'make receive'." >&2
			exit 1
		fi
		local first=${files[0]}
		tmux new-session -d -s "$SESSION" -x "$(tput cols)" -y "$(tput lines)" \
			"tail -n +1 -F '$first'"
		local title=${first#"$LOGS"/}
		tmux select-pane -t "$SESSION:0.0" -T "${title%.log}"
		tmux set-option -w -t "$SESSION:0" pane-border-status top
		tmux set-option -w -t "$SESSION:0" pane-border-format ' #{pane_title} '
		for file in "${files[@]:1}"; do add_pane "$file" || true; done
		setsid "$0" _watch "${files[@]}" >/dev/null 2>&1 </dev/null &
	fi
	if [[ -n ${TMUX:-} ]]; then
		tmux switch-client -t "$SESSION"
	else
		tmux attach-session -t "$SESSION"
	fi
}

case ${1:-} in
	start) shift; start "$@" ;;
	kill) kill_all ;;
	logs) logs ;;
	_watch) shift; watch_logs "$@" ;;
	*) echo "usage: $0 start <side> <script.py> [args...] | kill | logs" >&2; exit 2 ;;
esac
