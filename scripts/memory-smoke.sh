#!/usr/bin/env bash
# Fails when the app needs too much memory, or keeps the process of an agent that has nothing to do.
#
#   scripts/memory-smoke.sh            relaunches the packaged host app and checks it. Agents must not run this.
#   scripts/memory-smoke.sh --sandbox  checks the app that this worktree's `scripts/isolated-sandbox.sh run` started.
#                                      It starts and stops no app, and touches no other.
#
# An agent that waits for its own loop or background command keeps its process on purpose; run this without one.
set -euo pipefail
cd "$(dirname "$0")/.."

LINES="${RC2_MEMORY_SMOKE_LINES:-12000}"
# What Activity Monitor shows as Memory (the physical footprint).
MAX_MB="${RC2_MEMORY_SMOKE_MAX_MB:-500}"
# The app releases an idle agent after 2 minutes and looks every 30 s.
MAX_IDLE_SECONDS="${RC2_MEMORY_SMOKE_MAX_IDLE_SECONDS:-180}"
APP_NAME="RemoteCode"

if [[ "${1:-}" == "--sandbox" ]]; then
  export RC2_CHANNEL=debug
  RC2="$PWD/dist/RemoteCodeDebug.app/Contents/MacOS/rc2"
  APP_SUPPORT="$(scripts/isolated-sandbox.sh identity | sed -n 's/^app_support=//p')"
  EXECUTABLE="$(pwd -P)/dist/RemoteCodeDebug.app/Contents/MacOS/RemoteCode"
  PID="$(ps -axo pid=,command= | awk -v executable="$EXECUTABLE" -f scripts/exact-executable-pids.awk | head -n 1)"
  if [[ -z "$PID" ]]; then
    echo "app=FAIL the sandbox app is not running; start it with scripts/isolated-sandbox.sh run" >&2
    exit 1
  fi
else
  export RC2_CHANNEL="${RC2_CHANNEL:-stable}"
  RC2=".build/debug/rc2"
  APP_SUPPORT="$HOME/Library/Application Support/RemoteCode"
  PID=""
  # Host-app smoke: relaunches the packaged desktop app. Agents must not run this.
  ./scripts/run-app.sh --verify >/dev/null
fi
case "$RC2_CHANNEL" in
  stable) SOCKET_PATH="/tmp/RemoteCode.sock" ;;
  canary) SOCKET_PATH="/tmp/RemoteCodeCanary.sock"; APP_SUPPORT="${APP_SUPPORT}Canary" ;;
  debug) SOCKET_PATH="/tmp/RemoteCodeDebug.sock"; [[ -n "$PID" ]] || APP_SUPPORT="${APP_SUPPORT}Debug" ;;
  *) echo "unsupported RC2_CHANNEL=$RC2_CHANNEL" >&2; exit 1 ;;
esac
export SOCKET_PATH
for _ in {1..40}; do
  if PING_JSON="$("$RC2" --json ping 2>/dev/null)" && grep -q '"pong"' <<<"$PING_JSON"; then
    break
  fi
  sleep 0.25
done

# A new workspace opens with an Agent App tab, not a terminal; add the terminal explicitly.
WORKSPACE_JSON="$("$RC2" --json new-workspace --cwd /tmp --name MemorySmoke)"
WID="$(printf '%s' "$WORKSPACE_JSON" | python3 -c '
import json, sys
data=json.load(sys.stdin)
print(data["result"]["id"]["value"])
')"

cleanup() {
  local status=$?
  if [[ -n "${WID:-}" ]]; then
    python3 - "$WID" <<'PY' || echo "cleanup=WARN could not close workspace $WID" >&2
import json, os, socket, sys
req={"jsonrpc":"2.0","id":1,"method":"workspace.close","params":{"id":sys.argv[1]}}
s=socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(os.environ["SOCKET_PATH"])
s.sendall((json.dumps(req)+"\n").encode())
data=b""
while not data.endswith(b"\n"):
    chunk=s.recv(65536)
    if not chunk:
        break
    data += chunk
resp=json.loads(data)
if resp.get("error"):
    raise SystemExit(str(resp["error"]))
PY
  fi
  exit "$status"
}
trap cleanup EXIT

SURFACE_JSON="$("$RC2" --json new-surface --workspace "$WID" --type terminal)"
SID="$(printf '%s' "$SURFACE_JSON" | python3 -c '
import json, sys
data=json.load(sys.stdin)
print(data["result"]["id"]["value"])
')"

"$RC2" --json send-text --id "$SID" --text "python3 - <<'PY'
for i in range($LINES):
    print(f'RC2_MEMORY_SMOKE_{i:05d}_abcdefghijklmnopqrstuvwxyz')
PY
" >/dev/null

sleep 3

python3 - "$SID" <<'PY'
import json, socket, sys
sid=sys.argv[1]
req={"jsonrpc":"2.0","id":1,"method":"surface.read_history","params":{"id":sid,"max_bytes":65536}}
s=socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
import os
s.connect(os.environ["SOCKET_PATH"])
s.sendall((json.dumps(req)+"\n").encode())
data=b""
while not data.endswith(b"\n"):
    chunk=s.recv(131072)
    if not chunk:
        break
    data += chunk
resp=json.loads(data)
result=resp.get("result") or {}
text=result.get("text","")
if resp.get("error"):
    raise SystemExit(f"surface.read_history error: {resp['error']}")
if "RC2_MEMORY_SMOKE_" not in text:
    raise SystemExit("surface.read_history returned no terminal smoke text")
if not result.get("next_before_chunk_id"):
    raise SystemExit("surface.read_history returned no paging cursor")
print("history=PASS")
PY

[[ -n "$PID" ]] || PID="$(pgrep -x "$APP_NAME" | head -n 1)"
if [[ -z "$PID" ]]; then
  echo "app=FAIL missing process" >&2
  exit 1
fi
FOOTPRINT="$(footprint --pid "$PID" --noCategories -f bytes | awk '$1 == "phys_footprint:" { print $2 }')"
if [[ -z "$FOOTPRINT" ]]; then
  echo "memory=FAIL cannot read the footprint of pid $PID" >&2
  exit 1
fi
FOOTPRINT_MB=$((FOOTPRINT / 1000000))
if [[ "$FOOTPRINT" -gt $((MAX_MB * 1000000)) ]]; then
  echo "memory=FAIL footprint_mb=$FOOTPRINT_MB max=$MAX_MB" >&2
  exit 1
fi

python3 - "$PID" "$APP_SUPPORT" "$MAX_IDLE_SECONDS" <<'PY'
import datetime, re, sqlite3, subprocess, sys, urllib.parse

app, support, limit = sys.argv[1], sys.argv[2], int(sys.argv[3])
database = sqlite3.connect(f"file:{urllib.parse.quote(support)}/remotecode.sqlite?mode=ro", uri=True)
now = datetime.datetime.now(datetime.timezone.utc)
agents, idle = 0, []
# Every process that the app starts for a conversation names it in its environment.
for line in subprocess.run(["ps", "-axEww", "-o", "pid=,ppid=,command="], capture_output=True, text=True, errors="replace").stdout.splitlines():
    pid, parent, command = (line.split(None, 2) + ["", "", ""])[:3]
    thread = re.search(r" RC_REMOTE_CODE_SUBAGENT_THREAD_ID=([0-9A-Fa-f-]{36})", command)
    if parent != app or not thread or " RC_REMOTE_CODE_USER_TERMINAL=1" in command:
        continue
    agents += 1
    running, finished = database.execute(
        "SELECT SUM(status IN ('pending', 'running')), MAX(finished_at) FROM agent_runs WHERE thread_id = ? COLLATE NOCASE",
        (thread[1],),
    ).fetchone()
    if running or not finished:
        continue
    seconds = (now - datetime.datetime.fromisoformat(finished.replace("Z", "+00:00"))).total_seconds()
    if seconds > limit:
        idle.append(f"pid {pid} ({' '.join(command.split()[:2])}), {seconds:.0f} s after the last turn of {thread[1]}")
if idle:
    raise SystemExit("agents=FAIL idle for more than %d s: %s" % (limit, "; ".join(idle)))
print(f"agents=PASS processes={agents}")
PY

LOG_HITS="$(log show --style compact --last 5m --predicate "process == \"RemoteCode\" AND processID == $PID AND (eventMessage CONTAINS[c] \"OutOfMemory\" OR eventMessage CONTAINS[c] \"fatal\" OR eventMessage CONTAINS[c] \"crash\" OR eventMessage CONTAINS[c] \"error initializing surface\")" 2>/dev/null | grep -E 'OutOfMemory|fatal|crash|error initializing surface' | grep -v 'ghostty.crash_handlers_restored' || true)"
if [[ -n "$LOG_HITS" ]]; then
  printf '%s\n' "$LOG_HITS" >&2
  echo "logs=FAIL fatal memory/crash line found" >&2
  exit 1
fi

echo "app=PASS pid=$PID footprint_mb=$FOOTPRINT_MB max=$MAX_MB lines=$LINES"
