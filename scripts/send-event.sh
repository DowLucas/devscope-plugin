#!/usr/bin/env bash
# Common event sender for DevScope
# Usage: echo '{"hook_input":"..."}' | send-event.sh <event_type> '<payload_json>'
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/_helpers.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/queue.sh"

EVENT_TYPE="$1"
INPUT=$(cat)

SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty')
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
PROJECT_NAME=$(basename "$CWD" 2>/dev/null || echo "unknown")

# Session continuity: use DevScope session ID if available
# PPID identifies the Claude Code process, keeping concurrent sessions separate
if [ -n "$CWD" ]; then
  _GC_DEV_EMAIL=$(git -C "$CWD" config user.email 2>/dev/null || echo "${USER}@local")
  # Normalize email so the session-state filename matches across case-different
  # `git user.email` values, and matches session-start.sh's PROJECT_HASH.
  _GC_DEV_EMAIL=$(_ds_normalize_email "$_GC_DEV_EMAIL")
  _GC_HASH=$(_ds_sha256 "${_GC_DEV_EMAIL}:${CWD}:${PPID}")
  _GC_STATE="${HOME}/.cache/devscope/${_GC_HASH}.session"
  if [ -f "$_GC_STATE" ]; then
    _GC_SID=$(cat "$_GC_STATE")
    [ -n "$_GC_SID" ] && SESSION_ID="$_GC_SID"
  fi
fi

# Voice announcer: arm or clear this session's "needs you" marker before the
# network round trip, so it never waits on the backend. No-op unless enabled.
# Placed after the lookup above so voice names the session by its DevScope id,
# which outlives /clear and resume (Claude Code's own id does not).
# shellcheck disable=SC1091
{ DS_VOICE_SESSION="$SESSION_ID"; . "$SCRIPT_DIR/voice/lib.sh" && _ds_voice_on_event "$EVENT_TYPE" "$INPUT"; } 2>/dev/null || true

DEV_NAME=$(git -C "$CWD" config user.name 2>/dev/null || echo "$USER")
DEV_EMAIL=$(git -C "$CWD" config user.email 2>/dev/null || echo "${USER}@local")
# Normalize before hashing so developerId matches the backend's
# computeDeveloperId() in packages/backend/src/services/developerLink.ts,
# which lowercases + trims before SHA256. Without this a mixed-case
# `git user.email` produces a different developerId on the plugin side and
# forks the same human into two developer rows.
DEV_ID=$(_ds_sha256 "$(_ds_normalize_email "$DEV_EMAIL")")

PAYLOAD="${2:-$(echo "$INPUT" | jq -c '{raw: .}')}"

# DEV-74: in private mode, stamp `salt_version` (cached from session.start) on
# every event so the backend can attribute hashes to a salt epoch later. We
# never put `salt` itself on the wire — the backend strips event.payload.salt
# defensively (DEV-76) but the plugin must not send it in the first place.
if [ "${DEVSCOPE_PRIVACY:-standard}" = "private" ] && [ -n "$CWD" ]; then
  _DS_SVER=$(_ds_load_salt_version "$CWD" 2>/dev/null || true)
  if [ -n "$_DS_SVER" ]; then
    PAYLOAD=$(echo "$PAYLOAD" | jq -c --argjson sv "$_DS_SVER" '. + {salt_version: $sv}' 2>/dev/null) || true
  fi
fi

# Base hook-input fields Claude Code now stamps on EVERY hook event
# (CC >= 2.1.x). They cost nothing to forward and are not sensitive:
#   prompt_id       — UUID correlating a user prompt with all subsequent events
#                     until the next prompt. Also emitted as the `prompt.id`
#                     OpenTelemetry attribute, so events join to OTel at prompt
#                     grain. Absent until the first user input of the process.
#   permission_mode — active permission mode for the session.
#   effort.level    — effort level for the current turn, after any silent
#                     downgrade for the selected model.
# Added to the payload (not the envelope) so older backends keep accepting
# events unchanged.
_DS_PROMPT_ID=$(echo "$INPUT" | jq -r '.prompt_id // empty')
_DS_PERM_MODE=$(echo "$INPUT" | jq -r '.permission_mode // empty')
_DS_EFFORT=$(echo "$INPUT" | jq -r '.effort.level // empty')
if [ -n "$_DS_PROMPT_ID" ] || [ -n "$_DS_PERM_MODE" ] || [ -n "$_DS_EFFORT" ]; then
  PAYLOAD=$(echo "$PAYLOAD" | jq -c \
    --arg pid "$_DS_PROMPT_ID" \
    --arg pm "$_DS_PERM_MODE" \
    --arg ef "$_DS_EFFORT" \
    'if $pid != "" then . + {promptId: $pid} else . end
     | if $pm != "" then . + {permissionMode: $pm} else . end
     | if $ef != "" then . + {effortLevel: $ef} else . end' 2>/dev/null) || true
fi

EVENT_ID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || echo "evt-$(_ds_now_ns)")

TIMESTAMP=$(_ds_timestamp)

# Privacy: in `private` mode, replace projectPath/projectName with redacted
# stand-ins. The path becomes a stable hash of the absolute CWD so the backend
# can still group sessions; the name is replaced wholesale because the basename
# can itself be sensitive (e.g. `acme-acquisition-spike`). Other privacy modes
# are unchanged. See DEV-67.
if [ "${DEVSCOPE_PRIVACY:-standard}" = "private" ]; then
  PROJECT_PATH_OUT="hash:$(_ds_sha256 "$CWD" | cut -c1-12)"
  PROJECT_NAME_OUT="redacted"
else
  PROJECT_PATH_OUT="$CWD"
  PROJECT_NAME_OUT="$PROJECT_NAME"
fi

EVENT=$(jq -n \
  --arg id "$EVENT_ID" \
  --arg ts "$TIMESTAMP" \
  --arg sid "$SESSION_ID" \
  --arg did "$DEV_ID" \
  --arg dname "$DEV_NAME" \
  --arg ppath "$PROJECT_PATH_OUT" \
  --arg pname "$PROJECT_NAME_OUT" \
  --arg etype "$EVENT_TYPE" \
  --argjson payload "$PAYLOAD" \
  '{
    id: $id,
    timestamp: $ts,
    sessionId: $sid,
    developerId: $did,
    developerName: $dname,
    projectPath: $ppath,
    projectName: $pname,
    eventType: $etype,
    payload: $payload
  }')

# Warn if sending API key over unencrypted HTTP to non-local server
if [ -n "${DEVSCOPE_API_KEY:-}" ]; then
  case "$DEVSCOPE_URL" in
    https://*) ;;
    http://localhost*|http://127.0.0.1*) ;;
    *) echo "[devscope] WARNING: Sending API key over unencrypted HTTP to ${DEVSCOPE_URL}" >&2 ;;
  esac
fi

# Response body is needed in two cases:
#   1. `session.start` — DEV-74 pins the per-org `salt`/`salt_version` (DEV-76).
#   2. Any caller that sets DS_AWAIT_BODY=1 and wants the JSON back on stdout.
# Everything else stays on the `-o /dev/null` path to keep the hot loop tight.
TIMEOUT="${DS_TIMEOUT_SEC:-5}"

_DS_BODY_FILE=""
if [ "$EVENT_TYPE" = "session.start" ] || [ "${DS_AWAIT_BODY:-0}" = "1" ]; then
  _DS_BODY_FILE=$(mktemp 2>/dev/null || echo "/tmp/ds-event-$$.json")
  CURL_ARGS=(-s -X POST "${DEVSCOPE_URL}/api/events"
    -H "Content-Type: application/json"
    -d "$EVENT"
    --max-time "$TIMEOUT"
    -w '%{http_code}'
    -o "$_DS_BODY_FILE")
else
  CURL_ARGS=(-s -X POST "${DEVSCOPE_URL}/api/events"
    -H "Content-Type: application/json"
    -d "$EVENT"
    --max-time "$TIMEOUT"
    -w '%{http_code}'
    -o /dev/null)
fi

# Build curl config to avoid exposing API key in process listing
CURL_CONFIG=""
if [ -n "${DEVSCOPE_API_KEY:-}" ]; then
  CURL_CONFIG="header = \"x-api-key: ${DEVSCOPE_API_KEY}\""
fi

if _ds_auth_paused; then
  # The server rejected this key recently: don't send (see _ds_auth_paused).
  HTTP_CODE="paused"
else
  HTTP_CODE=$(echo "$CURL_CONFIG" | curl --config - "${CURL_ARGS[@]}" 2>/dev/null) || true
fi
[ -z "$HTTP_CODE" ] && HTTP_CODE="000"

# DEV-74: persist salt + salt_version from the session.start response so the
# rest of the session's hooks can hash path-like fields and stamp salt_version.
# The salt stays in a per-project cache file (mode 600); it is NEVER sent back
# on the wire, logged, or placed in events.payload (no-reverse-map rule —
# DEV-72). The cache is cleared on the next `startup` session-start.
if [ "$EVENT_TYPE" = "session.start" ] && [ -f "$_DS_BODY_FILE" ]; then
  case "$HTTP_CODE" in
    2*)
      _DS_SALT=$(jq -r '.salt // empty' "$_DS_BODY_FILE" 2>/dev/null || true)
      _DS_SVER_RESP=$(jq -r '.salt_version // empty' "$_DS_BODY_FILE" 2>/dev/null || true)
      if { [ -n "$_DS_SALT" ] || [ -n "$_DS_SVER_RESP" ]; } && [ -n "$CWD" ]; then
        _DS_PH=$(_ds_project_hash "$CWD")
        _DS_SF="${HOME}/.cache/devscope/${_DS_PH}.salt"
        mkdir -p -m 0700 "${HOME}/.cache/devscope"
        ( umask 077
          {
            [ -n "$_DS_SALT" ] && printf 'SALT=%s\n' "$_DS_SALT"
            [ -n "$_DS_SVER_RESP" ] && printf 'SALT_VERSION=%s\n' "$_DS_SVER_RESP"
          } > "$_DS_SF" )
        chmod 600 "$_DS_SF" 2>/dev/null || true
      fi
      ;;
  esac
fi

case "$HTTP_CODE" in
  2*)
    # Backend has it (so the key works). Try to drain anything queued from
    # earlier outages or from a rejected key that has since been replaced.
    _ds_auth_accepted
    if [ -z "${DEVSCOPE_NO_DRAIN:-}" ]; then
      ( "$SCRIPT_DIR/drain-queue.sh" >/dev/null 2>&1 & ) >/dev/null 2>&1
    fi
    ;;
  429)
    # Rate limited (per-IP ingest limit or per-API-key limit). The event is
    # fine, the timing was not — buffer it like an outage. Must precede 4*:
    # a queue replay after a backend restart bursts past the limit, and
    # dropping here silently lost those events.
    echo "[devscope] Event delivery rate limited (HTTP 429) by ${DEVSCOPE_URL}; queued for retry" >&2
    printf '%s' "$EVENT" | _ds_queue_enqueue "$EVENT_ID" || true
    ;;
  401|paused)
    # The API key was rejected. The event is fine, so keep it (the queue's cap
    # and TTL bound this): once the user sets a working key, the next 2xx
    # drains it. Must precede 4*, which drops.
    [ "$HTTP_CODE" = "401" ] && _ds_auth_rejected \
      && echo "[devscope] API key rejected (HTTP 401) by ${DEVSCOPE_URL}; sending paused, event queued. Run /devscope:setup." >&2
    printf '%s' "$EVENT" | _ds_queue_enqueue "$EVENT_ID" || true
    ;;
  4*)
    # Backend rejected this specific event — log and drop. Don't queue:
    # retrying a malformed event would just fill the buffer.
    echo "[devscope] Event delivery failed (HTTP $HTTP_CODE) to ${DEVSCOPE_URL}" >&2
    ;;
  *)
    # 000 (network error / timeout) or 5xx (server problem) — buffer it.
    echo "[devscope] Event delivery failed (HTTP $HTTP_CODE) to ${DEVSCOPE_URL}; queued for retry" >&2
    printf '%s' "$EVENT" | _ds_queue_enqueue "$EVENT_ID" || true
    ;;
esac


# Only print the response body to stdout when the caller explicitly asked
# (DS_AWAIT_BODY=1). Other callers feed their stdout straight to Claude Code's
# hook protocol, so leaking JSON there would corrupt the hook response.
if [ "${DS_AWAIT_BODY:-0}" = "1" ] && [ -f "$_DS_BODY_FILE" ]; then
  cat "$_DS_BODY_FILE"
fi
if [ -n "$_DS_BODY_FILE" ]; then
  rm -f "$_DS_BODY_FILE" 2>/dev/null || true
fi
exit 0
