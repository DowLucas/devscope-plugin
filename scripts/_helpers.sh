#!/usr/bin/env bash
# Cross-platform helpers for DevScope plugin scripts
# Sourced by other scripts — not executed directly

# Load config: env var > config file > default.
#
# The config file is always consulted, and only fills in values the environment
# has not already set. Previously this whole block was skipped whenever
# DEVSCOPE_URL was set (so exporting a URL silently discarded the configured
# API key and privacy mode), and the assignments overwrote the environment
# rather than deferring to it (so `DEVSCOPE_PRIVACY=private` in the environment
# was ignored whenever the config file named a mode — a silent privacy
# downgrade, the opposite of the documented precedence).
_DS_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/devscope/config"
if [ -f "$_DS_CONFIG" ]; then
  while IFS='=' read -r key value; do
    key=$(echo "$key" | tr -d ' ')
    value=$(echo "$value" | sed 's/^"//;s/"$//' | sed "s/^'//;s/'$//")
    case "$key" in
      DEVSCOPE_URL)     DEVSCOPE_URL="${DEVSCOPE_URL:-$value}" ;;
      DEVSCOPE_API_KEY) DEVSCOPE_API_KEY="${DEVSCOPE_API_KEY:-$value}" ;;
      DEVSCOPE_PRIVACY) DEVSCOPE_PRIVACY="${DEVSCOPE_PRIVACY:-$value}" ;;
      DEVSCOPE_HINTS)   DEVSCOPE_HINTS="${DEVSCOPE_HINTS:-$value}" ;;
      DEVSCOPE_PREFLIGHT) DEVSCOPE_PREFLIGHT="${DEVSCOPE_PREFLIGHT:-$value}" ;;
      DEVSCOPE_ERROR_RECALL) DEVSCOPE_ERROR_RECALL="${DEVSCOPE_ERROR_RECALL:-$value}" ;;
      DEVSCOPE_HINT_AFTER_PR) DEVSCOPE_HINT_AFTER_PR="${DEVSCOPE_HINT_AFTER_PR:-$value}" ;;
    esac
  done < <(grep -v '^#' "$_DS_CONFIG" | grep -v '^$')
fi
DEVSCOPE_URL="${DEVSCOPE_URL:-http://localhost:6767}"

# SHA256 hash — works on Linux, macOS, and BSDs
_ds_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    echo -n "$1" | sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    echo -n "$1" | shasum -a 256 | cut -d' ' -f1
  else
    echo -n "$1" | openssl dgst -sha256 -r | cut -d' ' -f1
  fi
}

# Normalize an email for identity derivation (lowercase + trim whitespace).
# Must match backend's `computeDeveloperId` in
# devscope/packages/backend/src/services/developerLink.ts which does
# `email.toLowerCase().trim()` before SHA256. Plugin and backend MUST agree on
# this normalization or the same human ends up with split developer rows.
# Call this on any email before passing it to `_ds_sha256` for identity hashes
# (developerId and any session-/project-hash that mixes email into the input).
_ds_normalize_email() {
  # tr lowercases; awk strips leading/trailing whitespace (POSIX-portable trim).
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | awk '{ gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print }'
}

# Nanosecond timestamp — Linux uses GNU date, macOS falls back to python3/perl/seconds
_ds_now_ns() {
  local ns
  ns=$(date +%s%N 2>/dev/null)
  # macOS date prints literal "%sN" or similar when %N is unsupported
  if [ "${ns##*[!0-9]*}" != "$ns" ] || [ -z "$ns" ]; then
    ns=$(python3 -c 'import time; print(int(time.time() * 1e9))' 2>/dev/null) || \
    ns=$(perl -MTime::HiRes=time -e 'printf "%d\n", time*1e9' 2>/dev/null) || \
    ns="$(date +%s)000000000"
  fi
  echo "$ns"
}

# ISO 8601 timestamp with milliseconds
_ds_timestamp() {
  local ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ 2>/dev/null)
  # macOS BSD date doesn't support %N — verify milliseconds are digits
  if ! echo "$ts" | grep -qE '\.[0-9]{3}Z$'; then
    ts=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  fi
  echo "$ts"
}

# Compute project hash for session-scoped state files
# Usage: PROJECT_HASH=$(_ds_project_hash "$CWD")
_ds_project_hash() {
  local cwd="$1"
  local email
  email=$(git -C "$cwd" config user.email 2>/dev/null || echo "${USER}@local")
  # Normalize so a mixed-case `git user.email` doesn't fork the local
  # session-state file from the developerId derivation in send-event.sh.
  email=$(_ds_normalize_email "$email")
  _ds_sha256 "${email}:${cwd}:${PPID}"
}

# Subagent intents. SubagentStart carries only agent_type and agent_id, so the
# PreToolUse of the Agent tool queues what the subagent was asked to do and
# agent-start.sh takes the oldest fresh intent of its type. Private mode keeps
# the model but never the description.
_ds_agent_intent_file() {
  echo "${HOME}/.cache/devscope/intents/$(printf '%s' "$1" | tr -cd 'a-zA-Z0-9_-').jsonl"
}

# Usage: _ds_record_agent_intent "$HOOK_INPUT_JSON"
_ds_record_agent_intent() {
  local session file
  session=$(printf '%s' "$1" | jq -r '.session_id // ""' 2>/dev/null) || return 0
  [ -n "$session" ] || return 0
  file=$(_ds_agent_intent_file "$session")
  mkdir -p -m 0700 "$(dirname "$file")"
  printf '%s' "$1" | jq -c --arg privacy "$DEVSCOPE_PRIVACY" --argjson now "$(date +%s)" '
    .tool_input // {} | {
      agentType: (.subagent_type // "general-purpose"),
      description: (if $privacy == "private" then null else (.description // null) end),
      model: (.model // null),
      ts: $now
    }' >> "$file" 2>/dev/null || true
}

# Prints the oldest intent of the type queued in the last 10 minutes and drops
# it (and any older ones) from the queue. Prints nothing when there is none.
# Usage: INTENT=$(_ds_take_agent_intent "$SESSION_ID" "$AGENT_TYPE")
_ds_take_agent_intent() {
  local file
  file=$(_ds_agent_intent_file "$1")
  [ -f "$file" ] || return 0
  (
    command -v flock >/dev/null 2>&1 && flock -w 2 9
    picked=$(jq -cs --arg t "$2" --argjson now "$(date +%s)" '
      map(select(.ts >= $now - 600))
      | (map(.agentType == $t) | index(true)) as $i
      | if $i == null then {take: null, rest: .}
        else {take: .[$i], rest: (.[:$i] + .[$i + 1:])} end' "$file" 2>/dev/null) || exit 0
    printf '%s' "$picked" | jq -c '.rest[]' > "$file"
    [ -s "$file" ] || rm -f "$file"
    printf '%s' "$picked" | jq -c '.take // empty | del(.ts)'
  ) 9>"${file}.lock"
}

# Cross-platform reverse file (tac on Linux, tail -r on macOS)
_ds_tac() {
  if command -v tac >/dev/null 2>&1; then
    tac "$@"
  else
    tail -r "$@"
  fi
}

# Usage of the LAST API call in the transcript (not a running total): the
# context size at the end of the turn plus that call's output. Sent as
# `tokenUsage` for servers older than 0.23.0's and as per-turn input to the
# server's estimator; real totals come from _ds_usage_snapshot.
# Returns JSON: {inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens}
# Uses python3/jq to properly parse multi-line JSON entries from the transcript.
_ds_extract_token_usage() {
  local transcript_path="$1"
  if [ -z "$transcript_path" ] || [ ! -f "$transcript_path" ]; then
    echo '{}'
    return
  fi
  # Transcript entries may span multiple lines (code blocks contain literal newlines),
  # so grep-based extraction breaks. Use python3 for correct JSON parsing; fall back
  # to jq streaming for environments without python3.
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    lines = f.readlines()
for line in reversed(lines):
    line = line.strip()
    if not line:
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    u = (obj.get('message') or {}).get('usage')
    if u:
        json.dump({
            'inputTokens': u.get('input_tokens', 0),
            'outputTokens': u.get('output_tokens', 0),
            'cacheCreationTokens': u.get('cache_creation_input_tokens', 0),
            'cacheReadTokens': u.get('cache_read_input_tokens', 0)
        }, sys.stdout)
        sys.exit(0)
print('{}')
" "$transcript_path" 2>/dev/null || echo '{}'
  else
    # Fallback: jq slurp with raw-input to handle multi-line entries
    jq -R -s -c '
      [split("\n") | .[] | select(length > 0) |
       try fromjson catch empty |
       select(.message.usage)] | last //  {} |
      if .message.usage then {
        inputTokens: (.message.usage.input_tokens // 0),
        outputTokens: (.message.usage.output_tokens // 0),
        cacheCreationTokens: (.message.usage.cache_creation_input_tokens // 0),
        cacheReadTokens: (.message.usage.cache_read_input_tokens // 0)
      } else {} end
    ' "$transcript_path" 2>/dev/null || echo '{}'
  fi
}

# Exact cumulative usage for the transcript and its subagent transcripts,
# summed over every API call per model (scripts/token_usage.py). Prints a
# usageSnapshot object, or {} without python3 or usage. Incremental: only
# lines appended since the previous call are read.
_ds_usage_snapshot() {
  local transcript_path="$1"
  if [ -z "$transcript_path" ] || [ ! -f "$transcript_path" ] || ! command -v python3 >/dev/null 2>&1; then
    echo '{}'
    return
  fi
  python3 "$(dirname "${BASH_SOURCE[0]}")/token_usage.py" snapshot "$transcript_path" 2>/dev/null || echo '{}'
}

# --- API query helpers for plugin commands ---
# These are used by command scripts (e.g. /devscope:ask, /devscope:status)

# GET request to DevScope API. Returns JSON body followed by HTTP status on last line.
# Usage: RAW=$(_ds_api_get "/api/insights?limit=5")
#        HTTP_STATUS=$(echo "$RAW" | tail -1)
#        BODY=$(echo "$RAW" | sed '$d')
_ds_api_get() {
  local path="$1"
  local curl_args=(-s -X GET "${DEVSCOPE_URL}${path}" -H "Content-Type: application/json" --max-time 15 -w '\n%{http_code}')
  local curl_config=""
  if [ -n "${DEVSCOPE_API_KEY:-}" ]; then
    curl_config="header = \"x-api-key: ${DEVSCOPE_API_KEY}\""
  fi
  echo "$curl_config" | curl --config - "${curl_args[@]}" 2>/dev/null
}

# POST request to DevScope API. Returns JSON body followed by HTTP status on last line.
# Usage: RAW=$(_ds_api_post "/api/ai/chat" '{"question":"hello"}')
#        HTTP_STATUS=$(echo "$RAW" | tail -1)
#        BODY=$(echo "$RAW" | sed '$d')
_ds_api_post() {
  local path="$1"
  local body="$2"
  local curl_args=(-s -X POST "${DEVSCOPE_URL}${path}" -H "Content-Type: application/json" -H "x-requested-with: devscope-cli" -d "$body" --max-time 30 -w '\n%{http_code}')
  local curl_config=""
  if [ -n "${DEVSCOPE_API_KEY:-}" ]; then
    curl_config="header = \"x-api-key: ${DEVSCOPE_API_KEY}\""
  fi
  echo "$curl_config" | curl --config - "${curl_args[@]}" 2>/dev/null
}

# Quick health check. Returns 0 if server is reachable, 1 otherwise.
# Prints the health JSON on success, "UNREACHABLE" on failure.
_ds_health_check() {
  local result
  result=$(curl -sf --max-time 5 "${DEVSCOPE_URL}/api/health" 2>&1)
  local exit_code=$?
  if [ $exit_code -eq 0 ] && [ -n "$result" ]; then
    echo "$result"
    return 0
  else
    echo "UNREACHABLE"
    return 1
  fi
}

# Privacy mode: "private", "standard" (default), or "open"
DEVSCOPE_PRIVACY="${DEVSCOPE_PRIVACY:-standard}"

# Proactive nudge layer: "off" | "soft" (default) | "hard"
#   off  — never inject anything back into the session
#   soft — surface anti-pattern nudges via PostToolUse stderr (Claude sees them)
#   hard — also enable PreToolUse hard-block on identical-call retry loops
DEVSCOPE_NUDGE_MODE="${DEVSCOPE_NUDGE_MODE:-soft}"

# "You've asked this before" recall on UserPromptSubmit (prompt-recall.sh): "on" (default) | "off"
DEVSCOPE_PREFLIGHT="${DEVSCOPE_PREFLIGHT:-on}"

# "This error came up before" recall on PostToolUseFailure (error-recall.sh): "on" (default) | "off"
DEVSCOPE_ERROR_RECALL="${DEVSCOPE_ERROR_RECALL:-on}"

# Rejected API key (HTTP 401). Without this, a wrong or deleted key failed on
# every background call -- several POSTs per tool call, for as long as Claude
# Code ran -- and nobody saw it: async hooks' stderr is never shown. A server
# behind a brute-force guard reads that stream as key guessing and bans the IP,
# which also locks the user out of the dashboard.
#
# A 401 now writes a marker (_ds_auth_rejected) that pauses the background
# senders (send-event.sh, drain-queue.sh, _ds_api) for DEVSCOPE_AUTH_BACKOFF_SEC
# (default 600 s); after that one call probes again. auth-notice.sh tells the
# user. The marker is tied to the URL + a hash of the key (never the key), so a
# new key from /devscope:setup or another server lifts the pause at once, and
# any 2xx clears it. User commands (_ds_api_get/_ds_api_post) are never
# paused: they report the 401 themselves.
_ds_auth_file() { echo "${XDG_CACHE_HOME:-$HOME/.cache}/devscope/auth-rejected"; }
_ds_auth_id() { _ds_sha256 "${DEVSCOPE_URL}|${DEVSCOPE_API_KEY:-}" | cut -c1-16; }
_ds_auth_field() { sed -n "s/^$1=//p" "$(_ds_auth_file)" 2>/dev/null | head -1; }

# True (0) while background calls should be skipped. A marker for another key
# or server is stale and removed.
_ds_auth_paused() {
  local f at
  f=$(_ds_auth_file)
  [ -f "$f" ] || return 1
  if [ "$(_ds_auth_field id)" != "$(_ds_auth_id)" ]; then
    rm -f "$f" 2>/dev/null
    return 1
  fi
  at=$(_ds_auth_field at)
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - at )) -lt "${DEVSCOPE_AUTH_BACKOFF_SEC:-600}" ]
}

# Record a 401. Keeps when the rejection started and whether the user was told,
# as long as it is the same key; written atomically (hooks run in parallel).
_ds_auth_rejected() {
  local f first="" notified=0 now
  f=$(_ds_auth_file)
  now=$(date +%s)
  mkdir -p -m 0700 "$(dirname "$f")" 2>/dev/null || return 0
  if [ -f "$f" ] && [ "$(_ds_auth_field id)" = "$(_ds_auth_id)" ]; then
    first=$(_ds_auth_field first)
    notified=$(_ds_auth_field notified)
  fi
  ( umask 077
    printf 'id=%s\nat=%s\nfirst=%s\nnotified=%s\nurl=%s\n' \
      "$(_ds_auth_id)" "$now" "${first:-$now}" "${notified:-0}" "$DEVSCOPE_URL" > "$f.$$" \
      && mv -f "$f.$$" "$f" ) 2>/dev/null || rm -f "$f.$$" 2>/dev/null
  return 0
}

# A 2xx: the key works, so any rejection is over.
_ds_auth_accepted() {
  local f
  f=$(_ds_auth_file)
  [ -f "$f" ] && rm -f "$f" 2>/dev/null
  return 0
}

# Call the DevScope API from a synchronous hook and print the response body.
# The API key goes through curl's config on stdin (kept off the process
# list), the CSRF header is always set, and a short timeout keeps the hook
# from stalling the session. Non-2xx responses fail, and nothing is sent while
# a rejected key is paused (see _ds_auth_paused).
_ds_api() {  # method path [json-body] [max-seconds]
  _ds_auth_paused && return 1
  local cfg="" out code args=(-s -X "$1" "${DEVSCOPE_URL}$2" -H "x-requested-with: devscope-cli" --max-time "${4:-2}" -w '\n%{http_code}')
  [ -n "${DEVSCOPE_API_KEY:-}" ] && cfg="header = \"x-api-key: ${DEVSCOPE_API_KEY}\""
  [ -n "${3:-}" ] && args+=(-H "Content-Type: application/json" -d "$3")
  out=$(printf '%s' "$cfg" | curl --config - "${args[@]}" 2>/dev/null) || return 1
  code=${out##*$'\n'}
  out=${out%$'\n'*}
  case "$code" in
    2*) _ds_auth_accepted; printf '%s' "$out" ;;
    401) _ds_auth_rejected; return 1 ;;
    *) return 1 ;;
  esac
}

# Next-step hints: "on"/"user" (default, shown to the user only) | "claude"
# (also told to Claude, which offers the step but never runs it unasked) | "off"
DEVSCOPE_HINTS="${DEVSCOPE_HINTS:-on}"
case "$DEVSCOPE_HINTS" in
  on|user|claude|off) ;;
  *) DEVSCOPE_HINTS="on" ;;
esac
# Command suggested after a PR is opened. Must look like /name; anything else
# falls back to the default so arbitrary text can't be injected into the hint.
DEVSCOPE_HINT_AFTER_PR="${DEVSCOPE_HINT_AFTER_PR:-/code-review}"
case "$DEVSCOPE_HINT_AFTER_PR" in
  /*) printf '%s' "$DEVSCOPE_HINT_AFTER_PR" | grep -Eq '^/[A-Za-z0-9:_-]{1,60}$' || DEVSCOPE_HINT_AFTER_PR="/code-review" ;;
  *) DEVSCOPE_HINT_AFTER_PR="/code-review" ;;
esac

# Compute a stable hash of (tool_name, raw_tool_input_json). Used by the
# proactive layer so PreToolUse and PostToolUse agree on identity.
_ds_tool_input_hash() {
  local tool_name="$1"
  local raw_input="$2"
  _ds_sha256 "${tool_name}|${raw_input}"
}

# Backwards-compat: map old values to new names silently
case "$DEVSCOPE_PRIVACY" in
  redacted) DEVSCOPE_PRIVACY="private" ;;
  full)     DEVSCOPE_PRIVACY="open" ;;
esac

# Repo-relative path. Returns the path relative to the git repo root that
# contains $cwd, or empty if the target is outside the repo (or repo
# resolution fails). Pure read-only — `git rev-parse --show-toplevel` is fast
# and side-effect-free, so we recompute per call rather than maintain a
# session cache. DEV-74.
_ds_repo_relative() {
  local target="$1"
  local cwd="$2"
  [ -z "$target" ] || [ -z "$cwd" ] && return 0
  local repo_root
  repo_root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || return 0
  [ -z "$repo_root" ] && return 0
  case "$target" in
    "$repo_root") printf '%s' "." ;;
    "$repo_root"/*) printf '%s' "${target#$repo_root/}" ;;
    *) ;;  # outside repo — caller buckets via [ext-redacted:…]
  esac
}

# Read the per-session org salt that `session.start` cached locally
# (see send-event.sh). Empty if no cache yet (e.g. first event before
# session.start completes, or the backend doesn't expose a salt).
_ds_load_salt() {
  local cwd="$1"
  [ -z "$cwd" ] && return 0
  local _ph _f
  _ph=$(_ds_project_hash "$cwd")
  _f="${HOME}/.cache/devscope/${_ph}.salt"
  [ -f "$_f" ] || return 0
  awk -F= '$1=="SALT"{print $2; exit}' "$_f" 2>/dev/null
}

# Read the salt_version stamped by `session.start`. Empty if no cache yet.
_ds_load_salt_version() {
  local cwd="$1"
  [ -z "$cwd" ] && return 0
  local _ph _f
  _ph=$(_ds_project_hash "$cwd")
  _f="${HOME}/.cache/devscope/${_ph}.salt"
  [ -f "$_f" ] || return 0
  awk -F= '$1=="SALT_VERSION"{print $2; exit}' "$_f" 2>/dev/null
}

# Hash a path-like value for `private` mode. In-repo paths are normalized to
# repo-relative and emitted as `[redacted:<16-hex>]`; out-of-repo paths use
# the absolute path with the `[ext-redacted:<16-hex>]` prefix so they bucket
# separately from in-repo hashes (per DEV-72 spike).
# Hash input is `salt || normalized_path` — the org salt unlocks
# cross-developer clustering at the same org while preventing rainbow-table
# reversal (DEV-72 no-reverse-map rule).
_ds_hash_path() {
  local target="$1"
  local cwd="$2"
  local salt rel hash
  salt=$(_ds_load_salt "$cwd")
  rel=$(_ds_repo_relative "$target" "$cwd")
  if [ -n "$rel" ]; then
    hash=$(_ds_sha256 "${salt}${rel}")
    printf '[redacted:%s]' "${hash:0:16}"
  else
    hash=$(_ds_sha256 "${salt}${target}")
    printf '[ext-redacted:%s]' "${hash:0:16}"
  fi
}

# Hash a Grep/Glob pattern (regex/glob — not a path, so no repo-relative
# normalization). Always emits `[redacted:…]`.
_ds_hash_pattern() {
  local pattern="$1"
  local cwd="$2"
  local salt hash
  salt=$(_ds_load_salt "$cwd")
  hash=$(_ds_sha256 "${salt}${pattern}")
  printf '[redacted:%s]' "${hash:0:16}"
}

# Sanitize tool input for privacy — extract only safe metadata keys.
# In `private` mode (DEV-74), path-like fields are hashed at emit using
# org-salted, repo-relative normalization:
#   - Read|Write|Edit `file_path` → `[redacted:<16-hex>]` (in-repo) or
#     `[ext-redacted:<16-hex>]` (out-of-repo).
#   - Grep|Glob `path` → same as above; `pattern` → `[redacted:<16-hex>]`.
# Hash input is `salt || normalized_path` where the salt is per-org, fetched
# from the `session.start` response and cached locally. See the
# no-reverse-map rule on DEV-72.
# `standard`/`open` modes are unchanged. Bash/Skill/default arms unchanged.
_ds_sanitize_tool_input() {
  local tool_name="$1"
  local tool_input="$2"
  local cwd="${3:-${PWD:-}}"

  case "$tool_name" in
    Read|Write|Edit)
      if [ "$DEVSCOPE_PRIVACY" = "private" ]; then
        local _fp _hashed
        _fp=$(echo "$tool_input" | jq -r '.file_path // empty' 2>/dev/null)
        if [ -n "$_fp" ]; then
          _hashed=$(_ds_hash_path "$_fp" "$cwd")
          jq -nc --arg v "$_hashed" '{file_path: $v}'
        else
          echo '{"file_path":null}'
        fi
      else
        echo "$tool_input" | jq -c '{file_path: .file_path} // {}' 2>/dev/null || echo '{}'
      fi
      ;;
    Grep|Glob)
      if [ "$DEVSCOPE_PRIVACY" = "private" ]; then
        local _pat _path _vp _va
        _pat=$(echo "$tool_input" | jq -r '.pattern // empty' 2>/dev/null)
        _path=$(echo "$tool_input" | jq -r '.path // empty' 2>/dev/null)
        _vp=""
        _va=""
        [ -n "$_pat" ] && _vp=$(_ds_hash_pattern "$_pat" "$cwd")
        [ -n "$_path" ] && _va=$(_ds_hash_path "$_path" "$cwd")
        jq -nc --arg p "$_vp" --arg a "$_va" \
          '{pattern: (if $p == "" then null else $p end),
            path:    (if $a == "" then null else $a end)}'
      else
        echo "$tool_input" | jq -c '{pattern: .pattern, path: .path} // {}' 2>/dev/null || echo '{}'
      fi
      ;;
    Skill)
      echo "$tool_input" | jq -c '{skill: .skill} // {}' 2>/dev/null || echo '{}'
      ;;
    Bash)
      echo '{"redacted": true}'
      ;;
    *)
      echo '{"redacted": true}'
      ;;
  esac
}

# Sanitize tool result for standard privacy mode.
# Mirrors _ds_sanitize_tool_input: keeps safe metadata, redacts content.
_ds_sanitize_tool_result() {
  local tool_name="$1"
  local tool_result="$2"

  case "$tool_name" in
    Read|Grep|Glob)
      # File contents / search results — redact in standard mode
      echo '{"redacted": true}'
      ;;
    Bash)
      # Command output — redact in standard mode
      echo '{"redacted": true}'
      ;;
    Write|Edit)
      # Write/Edit results are typically short confirmations — safe to keep
      echo "$tool_result" | jq -R -s '(fromjson? // .) | tostring | .[:500]' 2>/dev/null || echo '{"redacted": true}'
      ;;
    *)
      echo '{"redacted": true}'
      ;;
  esac
}

# Extract a privacy-safe subcommand from raw tool input.
# Always uses the RAW tool_input (not sanitized) because the first word
# of a bash command and file extensions are not sensitive.
_ds_extract_subcommand() {
  local tool_name="$1"
  local raw_tool_input="$2"

  case "$tool_name" in
    Bash)
      # First word of command, strip path prefix, lowercase
      echo "$raw_tool_input" | jq -r '.command // "" | split(" ") | .[0] | split("/") | .[-1]' 2>/dev/null | tr '[:upper:]' '[:lower:]'
      ;;
    Read|Write|Edit)
      # File extension only (no path leaked)
      echo "$raw_tool_input" | jq -r '.file_path // "" | split(".") | last // ""' 2>/dev/null
      ;;
    Grep)
      echo "grep"
      ;;
    Glob)
      echo "glob"
      ;;
    Skill)
      echo "$raw_tool_input" | jq -r '.skill // ""' 2>/dev/null
      ;;
    Agent)
      echo "$raw_tool_input" | jq -r '.subagent_type // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]'
      ;;
    *)
      echo ""
      ;;
  esac
}

# A command's signature for timing ("bun run build", "docker compose up",
# "git push"), so durations can be compared by what ran without sending the
# command. Only programs that take subcommands (MULTI below) keep words after
# the program, up to two, a third only after a group word; every other program
# is the program alone (`cat <file>` is "cat"), since its words are operands.
# Words stop at the first flag, path, number or `=`. Before splitting the chain,
# quoted text and heredoc bodies are removed, so nothing quoted can become a
# program or a word. The main segment is the first one that is not set-up
# (`cd x && bun test` is "bun test"); env assignments and wrappers (sudo, env,
# time, timeout, nice, nohup) are skipped with their options. Private mode keeps
# the program only, the same as toolSubcommand. The server re-checks the same
# rules (cleanSignature in the backend's commandQueries.ts): change both.
# Usage: _ds_command_signature "$RAW_TOOL_INPUT_JSON"
_ds_command_signature() {
  local max_words=3
  [ "${DEVSCOPE_PRIVACY:-standard}" = "private" ] && max_words=1
  # Only bounded passes (reduce over the words): this runs on every Bash call.
  printf '%s' "$1" | jq -r --argjson max "$max_words" '
    def words: [splits("[ \t]+")] | map(select(length > 0));
    # Everything after the line that starts a heredoc is its body.
    def no_heredoc:
      if test("<<") then
        split("\n") as $l | ($l | map(test("<<")) | index(true)) as $i | $l[:$i + 1] | join("\n")
      else . end;
    # Quoted spans become a lone \u0001 token: never a program, never a word.
    def no_quotes:
      gsub("\"(\\\\.|[^\"\\\\])*\""; " \u0001 ") | gsub("\u0027[^\u0027]*\u0027"; " \u0001 ");
    # Drop leading VAR=val and wrappers with their options (and option values).
    def unwrap:
      reduce .[] as $t ({prefix: true, wrap: false, skip: false, timeout: false, out: []};
        if .prefix | not then .out += [$t]
        elif .skip then .skip = false
        elif ($t | test("^[A-Za-z_][A-Za-z0-9_]*=")) then .
        elif ($t | IN("sudo", "env", "time", "nice", "nohup", "command", "exec", "builtin", "timeout"))
          then .wrap = true | .timeout = ($t == "timeout")
        elif .wrap and ($t | startswith("-")) then
          (if ($t | IN("-u", "-g", "-n", "-s", "-k", "-C", "-D", "-h", "-p", "-r", "-t", "-U", "-S",
                       "--user", "--group", "--signal", "--kill-after", "--adjustment", "--chdir"))
           then .skip = true else . end)
        elif .timeout and ($t | test("^[0-9]")) then .timeout = false
        else .prefix = false | .out = [$t] end)
      | .out;
    def setup: IN("cd", "pushd", "popd", "export", "source", ".", "set", "unset", "shopt",
                   "true", ":", "echo", "printf", "trap", "local", "declare", "mkdir");
    def prog: split("/") | last | ascii_downcase | gsub("[^a-z0-9._+-]"; "");
    def plain: test("^[a-z][a-z0-9_:-]{0,23}$");
    # Programs whose next word names what they do (a subcommand, script, target
    # or tool), so it is kept.
    def multi: IN("git", "gh", "glab", "docker", "podman", "kubectl", "helm", "terraform", "tofu",
                  "npm", "pnpm", "yarn", "bun", "bunx", "npx", "deno", "cargo", "rustup",
                  "go", "uv", "uvx", "pip", "pip3", "poetry", "pdm", "hatch", "conda",
                  "brew", "apt", "apt-get", "dnf", "systemctl", "journalctl", "make", "just", "task",
                  "claude", "gcloud", "aws", "az", "fly", "flyctl", "vercel", "wrangler", "supabase",
                  "firebase", "dotnet", "mvn", "gradle", "gradlew", "mix", "rails", "bundle", "rake",
                  "composer", "swift", "xcodebuild", "zig", "nix");
    # A third word is kept only after a word that names a group of commands
    # ("npm run test:unit", "docker compose up", "gh pr view"); otherwise it is
    # usually an argument ("git checkout <branch>", "docker logs <container>").
    def group: IN("run", "run-script", "compose", "exec", "x", "workspace", "workspaces",
                  "pr", "issue", "repo", "release", "workflow", "api", "auth",
                  "container", "image", "volume", "network", "system", "buildx", "builder",
                  "stash", "worktree", "submodule", "remote", "bisect", "lfs",
                  "plugin", "plugins", "marketplace", "mcp", "config", "cache", "db", "migrate");
    (.command // "" | tostring | .[:2000] | no_heredoc | no_quotes)
    | [splits("&&|\\|\\||;|\\||\n")]
    | map(gsub("^[\\s({]+"; "") | gsub("[\\s)}]+$"; "") | words | unwrap | select(length > 0))
    | (map(select((.[0] | prog | setup) | not)) | first) // first // []
    | if length == 0 or (.[0] | prog) == "" then ""
      else
        (.[0] | prog) as $p
        | ([$p]
           + (if ($p | multi) then
                .[1:] | reduce .[] as $w ({out: [], stop: false};
                  if .stop or ($w | plain | not) then .stop = true else .out += [$w] end)
                | .out
              else [] end))
        | if length > 2 and (.[1] | group | not) then .[:2] else . end
        | .[:$max] | join(" ")
      end
  ' 2>/dev/null || true
}

# Report background Bash commands that settled since the last call, as
# `command.background_complete` events ({commands: [...]}, up to 200 each, see
# bg_commands.py). Runs only for sessions tool-complete.sh marked as having
# backgrounded a command, so other sessions never read their transcript for
# this. `final` (SessionEnd) drops the marker; the offset stays (a Stop still
# running must not rescan from the start) until the sweep below. Needs
# SCRIPT_DIR (hook scripts set it) and python3; does nothing without them.
# Usage: _ds_report_bg_commands "$INPUT" [final]
_ds_report_bg_commands() {
  local input="$1" final="${2:-}" sid transcript dir found count batch f base
  sid=$(printf '%s' "$input" | jq -r '.session_id // ""' 2>/dev/null | tr -cd 'a-zA-Z0-9_-')
  transcript=$(printf '%s' "$input" | jq -r '.transcript_path // ""' 2>/dev/null)
  dir="${XDG_CACHE_HOME:-$HOME/.cache}/devscope/bg"
  [ -n "$sid" ] && [ -f "$dir/$sid.active" ] && [ -n "$transcript" ] || return 0
  command -v python3 >/dev/null 2>&1 && [ -n "${SCRIPT_DIR:-}" ] || return 0
  # A full batch means more may follow (the scan stops at 200); at most 5 rounds.
  for batch in 1 2 3 4 5; do
    found=$(python3 "$SCRIPT_DIR/bg_commands.py" scan "$transcript" 2>/dev/null || echo '[]')
    count=$(printf '%s' "$found" | jq 'length' 2>/dev/null || echo 0)
    [ "${count:-0}" -gt 0 ] 2>/dev/null || break
    printf '%s' "$input" | "$SCRIPT_DIR/send-event.sh" "command.background_complete" \
      "$(jq -nc --argjson c "$found" '{commands: $c}')" >/dev/null 2>&1 || true
    [ "$count" -ge 200 ] || break
  done
  [ "$final" = "final" ] && rm -f "$dir/$sid.active" 2>/dev/null
  # Sweep: markers after 7 days, offsets (and locks) after 7 days once their
  # session's marker is gone.
  find "$dir" -type f -name '*.active' -mtime +7 -delete 2>/dev/null || true
  find "$dir" -type f \( -name '*.offset' -o -name '*.offset.lock' \) -mtime +7 2>/dev/null \
    | while IFS= read -r f; do
        base="${f%.lock}"; base="${base%.offset}"
        [ -e "$base.active" ] || rm -f "$f" 2>/dev/null
      done
  return 0
}
