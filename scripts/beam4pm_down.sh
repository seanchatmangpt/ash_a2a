#!/bin/bash
# Stop beam4pm A2A agent: recorded PID first, then any remaining listener on the port.
set -euo pipefail
PORT="${1:-4211}"
PIDFILE="${TMPDIR:-/tmp}/beam4pm-a2a-$PORT.pid"
pids=""
if [ -f "$PIDFILE" ]; then
  pids=$(cat "$PIDFILE")
fi
listen_pids=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || true)
pids="$pids $listen_pids"
pids=$(echo $pids)
if [ -n "$pids" ]; then
  kill $pids 2>/dev/null || true
fi
rm -f "$PIDFILE"
echo "stopped: ${pids:-none}"
