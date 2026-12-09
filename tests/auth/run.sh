#!/usr/bin/env bash
# Rejected API key (HTTP 401): pause, keep events, tell the user, recover.
#
# A stub server accepts only the key "good-key" and logs every request. Checks:
#   1. A 401 pauses sending: of 4 events only the first reaches the server,
#      and all 4 are queued (not dropped).
#   2. _ds_api (sync recall hooks) sends nothing while paused.
#   3. The marker holds no key and is private (0600).
#   4. auth-notice.sh: SessionStart always tells the user; UserPromptSubmit
#      only once per rejection.
#   5. After the backoff one call probes again; a 401 from the drain keeps
#      the queue (it used to delete each event).
#   6. A new key lifts the pause at once; the 2xx clears the marker, the drain
#      delivers the queue, and the notice goes quiet.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRIPTS="$ROOT/scripts"

log() { printf '[auth-test] %s\n' "$*"; }
fail() { printf '[auth-test] FAIL: %s\n' "$*" >&2; exit 1; }

WORK="$(mktemp -d)"
HITS="$WORK/hits"   # one line per request: "<status> <path>"
: >"$HITS"
cleanup() {
  if [ -n "${SERVER_PID:-}" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
python3 - "$PORT" "$HITS" >"$WORK/server.log" 2>&1 <<'PY' &
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
PORT, HITS = int(sys.argv[1]), sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a, **k): pass
    def handle_any(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        if n: self.rfile.read(n)
        ok = self.headers.get("x-api-key") == "good-key"
        status = 200 if ok else 401
        with open(HITS, "a") as f: f.write(f"{status} {self.path}\n")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"ok":true}' if ok else b'{"error":"Invalid API key."}')
    do_POST = do_GET = handle_any
HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY
SERVER_PID=$!
for _ in $(seq 1 50); do
  curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break
  sleep 0.1
done
: >"$HITS"   # forget the readiness probe

TMP_REPO="$WORK/repo"
git init -q "$TMP_REPO"
git -C "$TMP_REPO" config user.email "auth@devscope.test"
git -C "$TMP_REPO" config user.name "Auth Test"
git -C "$TMP_REPO" commit --allow-empty -q -m init

export XDG_CACHE_HOME="$WORK/cache" XDG_CONFIG_HOME="$WORK/config"
export DEVSCOPE_URL="http://127.0.0.1:$PORT"
export DEVSCOPE_QUEUE_DIR="$WORK/queue"
export DEVSCOPE_PRIVACY="private"
export DEVSCOPE_NO_DRAIN=1
export DEVSCOPE_API_KEY="bad-key-0123456789"
MARKER="$XDG_CACHE_HOME/devscope/auth-rejected"

hits() { grep -c "^$1 " "$HITS" || true; }
queued() { find "$DEVSCOPE_QUEUE_DIR" -maxdepth 1 -name 'q_*.json' 2>/dev/null | wc -l | tr -d ' '; }
send() { jq -n --arg cwd "$TMP_REPO" '{session_id:"s1", cwd:$cwd}' \
  | "$SCRIPTS/send-event.sh" "test.event" "{\"i\":$1}" >/dev/null 2>>"$WORK/stderr"; }
notice() { jq -n --arg h "$1" '{hook_event_name:$h, session_id:"s1"}' | "$SCRIPTS/auth-notice.sh"; }
api() { bash -c '. "$1/_helpers.sh"; _ds_api POST /api/similar/preflight "{}" 2' _ "$SCRIPTS"; }

# --- 1. a 401 pauses sending, events are kept -----------------------------
for i in 1 2 3 4; do send "$i"; done
[ "$(hits 401)" = "1" ] || fail "expected 1 request to reach the server, got $(hits 401)"
[ "$(queued)" = "4" ] || fail "expected 4 queued events, got $(queued)"
[ -f "$MARKER" ] || fail "no marker after a 401"
grep -q 'API key rejected (HTTP 401)' "$WORK/stderr" || fail "no stderr line for the 401"
log "1 OK: one 401, then paused; 4 events queued"

# --- 2. _ds_api sends nothing while paused --------------------------------
if api >/dev/null; then fail "_ds_api succeeded while paused"; fi
[ "$(hits 401)" = "1" ] || fail "_ds_api reached the server while paused"
log "2 OK: _ds_api paused"

# --- 3. marker: no key, private -------------------------------------------
grep -q "$DEVSCOPE_API_KEY" "$MARKER" && fail "marker contains the API key"
perm=$(stat -c '%a' "$MARKER" 2>/dev/null || stat -f '%Lp' "$MARKER")
[ "$perm" = "600" ] || fail "marker mode is $perm, want 600"
log "3 OK: marker has no key, mode 600"

# --- 4. the user is told ----------------------------------------------------
out=$(notice UserPromptSubmit)
printf '%s' "$out" | jq -e '.systemMessage | test("rejected your API key") and test("/devscope:setup")' >/dev/null \
  || fail "UserPromptSubmit notice missing: $out"
printf '%s' "$out" | jq -e 'has("hookSpecificOutput") | not' >/dev/null || fail "notice must not reach Claude"
[ -z "$(notice UserPromptSubmit)" ] || fail "UserPromptSubmit repeated the notice"
[ -n "$(notice SessionStart)" ] || fail "SessionStart did not repeat the notice"
log "4 OK: notice once per prompt stream, every session start"

# --- 5. after the backoff: one probe; a 401 from the drain keeps the queue ---
DEVSCOPE_AUTH_BACKOFF_SEC=0 send 5
[ "$(hits 401)" = "2" ] || fail "expected a probe after the backoff, got $(hits 401) requests"
[ "$(queued)" = "5" ] || fail "probe event not queued ($(queued))"
DEVSCOPE_AUTH_BACKOFF_SEC=0 bash "$SCRIPTS/drain-queue.sh"
[ "$(queued)" = "5" ] || fail "drain deleted events on a 401 ($(queued) left)"
[ "$(hits 401)" = "3" ] || fail "drain should stop after one 401, server saw $(hits 401)"
log "5 OK: probe after backoff; drain keeps the queue on 401"

# --- 6. a new key: pause lifted, marker cleared, queue delivered ----------
export DEVSCOPE_API_KEY="good-key"
send 6
[ "$(hits 200)" = "1" ] || fail "new key did not send at once"
[ ! -f "$MARKER" ] || fail "marker not cleared by a 2xx"
[ -z "$(notice SessionStart)" ] || fail "notice still shown after recovery"
bash "$SCRIPTS/drain-queue.sh"
[ "$(queued)" = "0" ] || fail "queue not drained after recovery ($(queued) left)"
[ "$(hits 200)" = "6" ] || fail "expected 6 delivered (1 + 5 queued), got $(hits 200)"
api >/dev/null || fail "_ds_api failed with a good key"
log "6 OK: new key lifts the pause; 5 queued events delivered"

log "all auth tests passed"
