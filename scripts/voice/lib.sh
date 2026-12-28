# shellcheck shell=bash
# Voice: the announcer, which speaks when a Claude Code session has been
# waiting on the user past a grace delay; auto voice, a spoken summary of every
# finished turn; chimes, a short sound the moment a session wants the user or
# finishes; and long speech for /devscope:voice explain. Sourced (after
# _helpers.sh) by send-event.sh, which arms and clears on every hook event, by
# timer.sh, which waits and announces, by speak.sh, which speaks replies and
# explanations and plays chimes, and by cli.sh (/devscope:voice,
# /devscope:chime). Opt-in: the announcer stays silent until voice.json says
# enabled, auto voice until speak_replies, chimes until chime.default.
#
# State under ~/.cache/devscope/voice/:
#   pending/<session>.json  one marker per blocked session. Later activity from
#                           that session deletes it, which is how answering in
#                           time keeps the announcer silent.
#   replies/<session>.json  the latest finished turn to summarize, per session.
#   prompted/<session>      the developer started the current turn (a prompt);
#                           a turn that ends without one was started by a
#                           background event, which auto voice may skip.
#   last/<session>          the reply summary last spoken for the session, so
#                           the server can tell whether a new one says anything new.
#   say/<id>.json           an explanation waiting to be spoken.
#   labels/<session>        the session's spoken name from the server ("api-service,
#                           rate limiter fix"), kept so a session keeps one name.
#   spoke/<claude-pid>      this turn already spoke an explanation, so its
#                           reply is not summarized on top of it.
#   auto/<claude-pid>       "on" or "off": auto voice for that Claude Code
#                           window (/devscope:voice auto), over the default.
#   chime/<claude-pid>      the same for chimes (/devscope:chime).
#   chimed/<session>        the prompt this session last chimed for, "<epoch>
#                           <type> <call>", so one prompt chimes once although
#                           several hooks report it. Answering removes it.
#   speakers/<pid>          running speak.sh processes, for /devscope:voice stop.
#   progress.json           what the speaking speak.sh is doing, for the
#                           devscope-live mod's progress bar; `sessionId` says
#                           whose speech it is, so only that window shows the bar.
#   sessions/<claude-pid>   the Claude Code session id of that window, written on
#                           each prompt, so /devscope:voice explain knows it.
#   speak.lock              serializes speech across all sessions.
#   queue/<ns>-<pid>        one ticket per process waiting to speak; the oldest
#                           live ticket speaks next, so speech is first come,
#                           first served.
#   voice.log               errors and announcements.

DS_VOICE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DS_VOICE_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/devscope/voice.json"
DS_VOICE_DIR="${HOME}/.cache/devscope/voice"
DS_VOICE_PENDING="$DS_VOICE_DIR/pending"
DS_VOICE_LOG="$DS_VOICE_DIR/voice.log"
DS_VOICE_PROGRESS="$DS_VOICE_DIR/progress.json"
DS_VOICE_DATA="${XDG_DATA_HOME:-$HOME/.local/share}/devscope/piper"
DS_VOICE_DEFAULT_MODEL="$DS_VOICE_DATA/en_US-lessac-medium.onnx"
# A marker this old belongs to a session that most likely died without
# SessionEnd (closed terminal): drop it rather than keep reminding.
DS_VOICE_STALE_SEC=1800
# This many announcements falling due within DS_VOICE_BATCH_WINDOW seconds of
# each other are read as one sentence (sessions rarely block the same second).
DS_VOICE_BATCH_MIN=3
DS_VOICE_BATCH_WINDOW=15
DS_VOICE_REMINDER_INTERVAL=300
DS_VOICE_MAX_REMINDERS=3
# Floor for reminder_interval, so a 0 cannot loop speech back to back.
DS_VOICE_MIN_REMINDER_INTERVAL=5
# How long a text may wait its turn to be spoken before it is dropped as stale.
# Several sessions finishing together each speak in full, in order.
DS_VOICE_QUEUE_MAX_WAIT="${DS_VOICE_QUEUE_MAX_WAIT:-900}"
# Longest single sleep in timer.sh, so off/unmute/re-arm are noticed promptly.
DS_VOICE_MAX_SLEEP=30
# While the screen is locked, a due announcement is checked again this often,
# so it is spoken soon after the person unlocks.
DS_VOICE_LOCK_POLL="${DS_VOICE_LOCK_POLL:-5}"
# A speech engine or player that hangs longer than this is killed.
DS_VOICE_SPEAK_TIMEOUT=30
# Server voice (Kokoro): default for voice.json `voice`.
DS_VOICE_SERVER_VOICE=am_michael
# Speech rate for every engine, 1 = the voice's natural pace. voice.json
# `speed` holds a number; /devscope:voice speed takes one (0.5-2) or a preset.
DS_VOICE_SPEED_SLOW=1.0
DS_VOICE_SPEED_NORMAL=1.2
DS_VOICE_SPEED_FAST=1.5
DS_VOICE_SERVER_TIMEOUT=20
# A failed server-voice request is tried again after this many seconds when the
# failure is passing: a rate limit (429, or 401 from backends before the fix
# that reported their key limiter that way), the backend restarting (502/503/
# 504) or no response. Otherwise the local fallback voice, a different voice,
# would speak.
DS_VOICE_SERVER_RETRY_DELAY="${DS_VOICE_SERVER_RETRY_DELAY:-1.5}"
# Gemini takes ~3 s warm for a summary; this runs in the background timer, so
# waiting longer costs the user nothing and avoids falling back to the template.
DS_VOICE_SUMMARY_TIMEOUT=10
# Long speech is voiced in pieces: /api/ai/voice-audio takes at most 440
# characters. The first piece is short so speech starts quickly; the next one
# is fetched while the current one plays.
DS_VOICE_CHUNK_FIRST=200
DS_VOICE_CHUNK_MAX=400
# What one voice-audio request takes: text up to this length is never split.
DS_VOICE_ONE_REQUEST=440
# Longest text spoken at once (~5 minutes at 1.2x); the rest is cut.
DS_VOICE_LONG_MAX=5000
# How much of Claude's reply is sent for a summary (the server takes 4000).
DS_VOICE_REPLY_HEAD=2800
DS_VOICE_REPLY_TAIL=1100
# Permission prompts of one session this close together (parallel tool calls)
# share one chime.
DS_VOICE_CHIME_REPEAT=3
# A chime is a short sound: a longer file of the user's own is cut here.
DS_VOICE_CHIME_TIMEOUT=10

# State and log can hold summaries of the user's work: keep them owner-only.
_ds_voice_mkdirs() {
  ( umask 077; mkdir -p "$DS_VOICE_PENDING" "$DS_VOICE_DIR/replies" "$DS_VOICE_DIR/say" \
      "$DS_VOICE_DIR/spoke" "$DS_VOICE_DIR/speakers" "$DS_VOICE_DIR/auto" "$DS_VOICE_DIR/labels" "$DS_VOICE_DIR/queue" \
      "$DS_VOICE_DIR/sessions" "$DS_VOICE_DIR/prompted" "$DS_VOICE_DIR/last" \
      "$DS_VOICE_DIR/chime" "$DS_VOICE_DIR/chimed" ) 2>/dev/null
}

# --- Session labels ---
# Every spoken text starts with the session's name, project plus what it is
# working on, so several sessions can be told apart by ear. The server builds it
# from the session's title or branch and returns it; it is kept per session and
# sent back, so the name does not change when the title does. Private sessions
# and server failures use the project plus the local branch instead.

_ds_voice_label_file() { printf '%s/labels/%s' "$DS_VOICE_DIR" "$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_-')"; }

# The label the server gave this session, if any.
_ds_voice_label() {  # session-id
  [ -n "$1" ] || return 0
  cat "$(_ds_voice_label_file "$1")" 2>/dev/null || true
}

# Keep the first label the server returns for a session. Labels of sessions
# idle for two days are dropped on the way.
_ds_voice_keep_label() {  # session-id label
  local f
  [ -n "$1" ] && [ -n "$2" ] || return 0
  f=$(_ds_voice_label_file "$1")
  [ -s "$f" ] && return 0
  _ds_voice_mkdirs
  find "$DS_VOICE_DIR/labels" -type f -mtime +2 -delete 2>/dev/null || true
  ( umask 077; printf '%s' "$2" > "$f" ) 2>/dev/null || true
}

# A branch as spoken words, as the server says it: "feat/oauth-login" ->
# "oauth login". Empty for main and other branches that say nothing.
_ds_voice_branch_words() {  # branch
  local last="${1##*/}"
  case "$(printf '%s' "$last" | tr '[:upper:]' '[:lower:]')" in
    ""|main|master|develop|dev|trunk|head|staging|production) return 0 ;;
  esac
  printf '%s' "$last" | tr -s '_.-' '   ' | awk '{ n = NF > 5 ? 5 : NF; for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? " " : ""), $i }'
}

# The current branch of a directory, read locally and never sent anywhere.
_ds_voice_branch() {  # dir
  [ -n "$1" ] || return 0
  git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null || true
}

# The name to speak for a job file: the server's label, else project plus
# the local branch, else the project.
_ds_voice_name() {  # job-file
  local sid project branch words label
  read -r sid < <(jq -r '.dsSessionId // .sessionId // ""' "$1" 2>/dev/null) || true
  label=$(_ds_voice_label "$sid")
  if [ -n "$label" ]; then printf '%s' "$label"; return 0; fi
  project=$(jq -r '.project' "$1" 2>/dev/null)
  branch=$(jq -r '.branch // ""' "$1" 2>/dev/null)
  words=$(_ds_voice_branch_words "$branch")
  printf '%s%s' "$project" "${words:+, $words}"
}

# A session in a "N sessions need you" list: "oauth login in web", as a list
# of labels would run their commas together.
_ds_voice_batch_name() {  # job-file
  local name
  name=$(_ds_voice_name "$1")
  case "$name" in
    *", "*) printf '%s in %s' "${name#*, }" "${name%%, *}" ;;
    *) printf '%s' "$name" ;;
  esac
}

# Ask the server for the text, keep the label it returns, print the text.
# Returns 2 when the server answered that a reply is not worth saying.
_ds_voice_summary() {  # json-body session-id
  local raw text label
  raw=$(_ds_api POST /api/ai/voice-summary "$1" "$DS_VOICE_SUMMARY_TIMEOUT") || return 0
  text=$(printf '%s' "$raw" | jq -r '.text // empty' 2>/dev/null)
  label=$(printf '%s' "$raw" | jq -r '.label // empty' 2>/dev/null)
  if [ -z "$text" ] && [ "$(printf '%s' "$raw" | jq -r '.skip // false' 2>/dev/null)" = true ]; then
    _ds_voice_keep_label "$2" "$label"
    return 2
  fi
  [ -n "$text" ] && _ds_voice_keep_label "$2" "$label"
  printf '%s' "$text"
}

# A session id as a file name.
_ds_voice_safe() { printf '%s' "$1" | tr -cd 'A-Za-z0-9_-'; }

# The reply summary last spoken for a Claude Code session, and remembering one.
_ds_voice_last_said() { [ -n "$1" ] && head -c 1000 "$DS_VOICE_DIR/last/$(_ds_voice_safe "$1")" 2>/dev/null; return 0; }
_ds_voice_remember_said() {  # session-id text
  [ -n "$1" ] || return 0
  _ds_voice_mkdirs
  ( umask 077; printf '%s' "$2" > "$DS_VOICE_DIR/last/$(_ds_voice_safe "$1")" ) 2>/dev/null || true
  find "$DS_VOICE_DIR/last" "$DS_VOICE_DIR/prompted" -type f -mtime +2 -delete 2>/dev/null || true
}

_ds_voice_log() {
  _ds_voice_mkdirs
  ( umask 077; printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$DS_VOICE_LOG" ) 2>/dev/null
}

# --- Settings (voice.json) ---

# Print a setting by jq path, or the default when unset. `false` is a value.
_ds_voice_conf() {
  local v
  v=$(jq -r "($1) as \$v | if \$v == null then empty else \$v end" "$DS_VOICE_CONFIG" 2>/dev/null)
  printf '%s' "${v:-$2}"
}

_ds_voice_int() {
  local v
  v=$(_ds_voice_conf "$1" "$2")
  case "$v" in ''|*[!0-9]*) v="$2" ;; esac
  printf '%s' "$v"
}

# A number from voice.json: its default when unset or not a number, kept within min..max.
_ds_voice_num() {  # key default min max
  _ds_voice_conf "$1" "$2" | awk -v d="$2" -v lo="$3" -v hi="$4" '
    { v = $0 + 0; if ($0 !~ /^[0-9]*\.?[0-9]+$/) v = d; if (v < lo) v = lo; if (v > hi) v = hi; print v }'
}

_ds_voice_enabled() {
  [ -f "$DS_VOICE_CONFIG" ] && [ "$(_ds_voice_conf .enabled false)" = "true" ]
}

# Auto voice and chimes are per Claude Code window (its claude process, so the
# setting survives /clear): /devscope:voice auto writes auto/<pid>,
# /devscope:chime writes chime/<pid>. Windows without one follow the default,
# voice.json `speak_replies` (auto-default) or `chime.default` (chime default).
_ds_voice_window_default_on() {  # auto|chime
  local key=.speak_replies
  [ "$1" = chime ] && key=.chime.default
  [ -f "$DS_VOICE_CONFIG" ] && [ "$(_ds_voice_conf "$key" false)" = "true" ]
}

_ds_voice_window_file() {  # auto|chime
  local pid
  pid=$(_ds_voice_claude_pid)
  [ -n "$pid" ] && printf '%s/%s/%s' "$DS_VOICE_DIR" "$1" "$pid"
}

# This window's own setting: on, off, or nothing (follows the default).
_ds_voice_window_setting() {  # auto|chime
  local f
  f=$(_ds_voice_window_file "$1")
  [ -n "$f" ] && [ -f "$f" ] && head -c 3 "$f" | tr -cd 'onf'
}

# Whether auto voice or chimes are on for the calling window.
_ds_voice_window_on() {  # auto|chime
  case "$(_ds_voice_window_setting "$1")" in
    on) return 0 ;;
    off) return 1 ;;
  esac
  _ds_voice_window_default_on "$1"
}

# Forget the setting of windows that have closed.
_ds_voice_window_prune() {  # auto|chime
  local f
  for f in "$DS_VOICE_DIR/$1/"*; do
    [ -f "$f" ] || continue
    kill -0 "$(basename "$f")" 2>/dev/null || rm -f "$f"
  done
}

# How detailed spoken output is, per mode (explain, auto): short | normal | long.
# voice.json `verbosity: {explain, auto}`; anything else reads as normal.
_ds_voice_verbosity() {  # explain|auto
  local v
  v=$(_ds_voice_conf ".verbosity.$1" normal)
  case "$v" in short|normal|long) printf '%s' "$v" ;; *) printf normal ;; esac
}

# --- Screen lock: speak only to someone at the computer ---

# Whether this machine's screen is locked (or, on macOS, its screensaver runs).
# Not locked when it cannot tell: no display session (SSH, a server), or a
# Linux locker that does not set logind's LockedHint (a bare i3lock).
_ds_voice_screen_locked() {
  # Test hook: locked while this file exists.
  if [ -n "${DS_VOICE_LOCKED_FILE:-}" ]; then [ -e "$DS_VOICE_LOCKED_FILE" ]; return; fi
  case "$(uname -s)" in
    Darwin)
      ioreg -n Root -d1 2>/dev/null | grep -q '"CGSSessionScreenIsLocked"=Yes' && return 0
      pgrep -x ScreenSaverEngine >/dev/null 2>&1 ;;
    Linux)
      command -v loginctl >/dev/null 2>&1 || return 1
      local session
      # The user's graphical session first: that is where the speakers are,
      # even when Claude Code itself runs in an SSH session.
      session=$(loginctl show-user "${USER:-$(id -un)}" -p Display --value 2>/dev/null)
      [ -n "$session" ] || session="${XDG_SESSION_ID:-}"
      [ -n "$session" ] || return 1
      [ "$(loginctl show-session "$session" -p LockedHint --value 2>/dev/null)" = yes ] ;;
    *) return 1 ;;
  esac
}

# Whether speech may play now: not while the screen is locked, unless
# voice.json says `when_locked: play`.
_ds_voice_can_play() {
  [ "$(_ds_voice_conf .when_locked quiet)" = play ] && return 0
  ! _ds_voice_screen_locked
}

_ds_voice_muted() {
  [ "$(_ds_voice_int .mute_until 0)" -gt "$(date +%s)" ]
}

# A preset name or a number from 0.5 to 2 (`1.35`, `.8`, `1,35`) -> the rate.
# Anything else, or out of range, fails.
_ds_voice_speed_preset() {
  case "$1" in
    slow) printf '%s' "$DS_VOICE_SPEED_SLOW" ;;
    normal) printf '%s' "$DS_VOICE_SPEED_NORMAL" ;;
    fast) printf '%s' "$DS_VOICE_SPEED_FAST" ;;
    *)
      printf '%s' "${1%x}" | tr ',' '.' | awk '
        $0 ~ /^[0-9]*\.?[0-9]+$/ && $0 + 0 >= 0.5 && $0 + 0 <= 2 { printf "%g", $0 + 0; found = 1 }
        END { exit !found }' ;;
  esac
}

# The speech rate, clamped to what the server voice accepts (0.5-2).
_ds_voice_speed() { _ds_voice_num .speed "$DS_VOICE_SPEED_NORMAL" 0.5 2; }

# How loud this computer plays DevScope's speech (voice.json `playback_volume`,
# 1 = as received, up to 3): louder speech without turning up every other sound.
_ds_voice_playback_volume() { _ds_voice_num .playback_volume 1 0.5 3; }

# The preset a rate matches, or "custom".
_ds_voice_speed_name() {
  case "$(_ds_voice_speed)" in
    "$DS_VOICE_SPEED_SLOW"|1) echo slow ;;
    "$DS_VOICE_SPEED_NORMAL") echo normal ;;
    "$DS_VOICE_SPEED_FAST") echo fast ;;
    *) echo custom ;;
  esac
}

# How the current speed reads: "normal (1.2x)", or "1.35x" for one set as a number.
_ds_voice_speed_text() {
  local name
  name=$(_ds_voice_speed_name)
  if [ "$name" = custom ]; then printf '%sx' "$(_ds_voice_speed)"; else printf '%s (%sx)' "$name" "$(_ds_voice_speed)"; fi
}

# Grace delay before the first announcement, per trigger type.
_ds_voice_delay() {
  local d
  case "$1" in
    failed) d=10 ;;
    finished) d=120 ;;
    *) d=30 ;;
  esac
  _ds_voice_int ".delays.$1" "$d"
}

# Apply a jq update to voice.json, creating it if needed.
_ds_voice_set() {
  local cur tmp
  mkdir -p "$(dirname "$DS_VOICE_CONFIG")"
  cur=$(cat "$DS_VOICE_CONFIG" 2>/dev/null || echo '{}')
  tmp="$DS_VOICE_CONFIG.tmp.$$"
  printf '%s' "$cur" | jq "$@" > "$tmp" && mv "$tmp" "$DS_VOICE_CONFIG"
}

# --- Markers ---

_ds_voice_marker() {
  printf '%s/%s.json' "$DS_VOICE_PENDING" "$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_-')"
}

# Arm or clear from one hook event. Arguments: DevScope event type, raw hook input.
_ds_voice_on_event() {
  _ds_voice_on_chime_event "$1" "$2"
  [ "$1" = prompt.submit ] && _ds_voice_note_session "$2"
  _ds_voice_on_reply_event "$1" "$2"
  _ds_voice_enabled || return 0
  local et="$1" input="$2" sid tool m
  sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] || return 0
  tool=$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)
  m=$(_ds_voice_marker "$sid")
  case "$et" in
    permission.request)
      if [ "$tool" = "AskUserQuestion" ]; then
        _ds_voice_arm "$sid" question "$input"
      else
        _ds_voice_arm "$sid" permission "$input"
      fi ;;
    tool.start)
      [ "$tool" = "AskUserQuestion" ] && _ds_voice_arm "$sid" question "$input" ;;
    elicitation.request) _ds_voice_arm "$sid" question "$input" ;;
    response.failed) _ds_voice_arm "$sid" failed "$input" ;;
    notification)
      # Claude Code also notifies about prompts the hooks above usually cover
      # already; these only fill in when no marker exists. idle_prompt means
      # Claude waits for a new prompt, so an earlier permission or question was
      # settled (a rejected tool may leave no other trace).
      case "$(printf '%s' "$input" | jq -r '.notification_type // empty' 2>/dev/null)" in
        permission_prompt) [ -f "$m" ] || _ds_voice_arm "$sid" permission "$input" ;;
        elicitation_dialog) [ -f "$m" ] || _ds_voice_arm "$sid" question "$input" ;;
        idle_prompt)
          case "$(jq -r '.type' "$m" 2>/dev/null)" in
            permission|question) _ds_voice_clear "$sid" ;;
          esac ;;
      esac ;;
    response.complete)
      _ds_voice_clear "$sid"
      [ "$(_ds_voice_conf .announce_finished false)" = "true" ] && _ds_voice_arm "$sid" finished "$input" ;;
    tool.complete|tool.fail) _ds_voice_clear "$sid" "$tool" ;;
    prompt.submit|prompt.expansion|elicitation.response|permission.denied|session.end)
      _ds_voice_clear "$sid" ;;
  esac
  return 0
}

# --- Chimes (/devscope:chime) ---

# What a chime can be for, and the sound each has until the user picks another.
DS_VOICE_CHIME_TYPES="permission question finished failed"
_ds_voice_chime_default() {  # type
  case "$1" in
    permission) printf double ;;
    question) printf rise ;;
    finished) printf resolve ;;
    failed) printf fall ;;
  esac
}

# The sound set for a type: a name, a path, or "off".
_ds_voice_chime_sound() { _ds_voice_conf ".chime.$1" "$(_ds_voice_chime_default "$1")"; }

_ds_voice_chime_volume() { _ds_voice_num .chime.volume 1 0.1 3; }

# The file for a sound: one of ours (chimes/), a macOS system sound by name, or
# the path of any sound file. Fails when there is none this computer can play.
_ds_voice_chime_file() {  # sound
  local f="" d
  case "$1" in
    ""|off) return 1 ;;
    /*) f="$1" ;;
    */*) return 1 ;;
    *) for d in "$DS_VOICE_LIB_DIR/chimes/$1.wav" "/System/Library/Sounds/$1.aiff"; do
         [ -f "$d" ] && { f="$d"; break; }
       done ;;
  esac
  [ -n "$f" ] && [ -f "$f" ] && [ -r "$f" ] || return 1
  # aplay plays anything that is not a WAV file as raw samples: loud noise.
  [ "$(_ds_voice_player)" != aplay ] || [ "$(head -c 4 "$f" 2>/dev/null)" = RIFF ] || return 1
  printf '%s' "$f"
}

# Play a type's chime now, detached. Silent like speech: while muted and, unless
# `when_locked: play`, while the screen is locked (nothing is caught up on).
_ds_voice_chime() {  # type
  local sound file
  sound=$(_ds_voice_chime_sound "$1")
  [ "$sound" != off ] || return 0
  _ds_voice_muted && return 0
  _ds_voice_can_play || return 0
  if ! file=$(_ds_voice_chime_file "$sound"); then
    _ds_voice_log "chime $1: cannot play '$sound', using the default"
    file=$(_ds_voice_chime_file "$(_ds_voice_chime_default "$1")") || return 0
  fi
  _ds_voice_spawn "$DS_VOICE_LIB_DIR/speak.sh" chime "$file"
}

# Which tool call a hook is about, to tell the end of one Bash command from
# another's still waiting prompt. PermissionRequest has no tool_use_id, so it is
# the tool and a checksum of its input; a question is known by its tool alone,
# since its input comes back with the answers added.
_ds_voice_chime_call() {  # tool hook-input
  case "$1" in
    ""|AskUserQuestion) printf '%s' "$1" ;;
    *) printf '%s:%s' "$1" "$(printf '%s' "$2" | jq -cS '.tool_input // {}' 2>/dev/null | cksum | cut -d' ' -f1)" ;;
  esac
}

# Claim a prompt's chime. Fails when it already had one: Claude Code reports a
# question through two hooks and a notification, a permission prompt through a
# hook and a notification some seconds later.
_ds_voice_chime_claim() {  # session-id type call from-notification(0|1)
  local f now at type rc=1
  f="$DS_VOICE_DIR/chimed/$(_ds_voice_safe "$1")"
  now=$(date +%s)
  _ds_voice_mkdirs
  # Left by sessions that died without SessionEnd.
  find "$DS_VOICE_DIR/chimed" -type f -mtime +1 -delete 2>/dev/null || true
  # noclobber: of two hooks running at once, one creates the file.
  ( umask 077; set -C; printf '%s %s %s\n' "$now" "$2" "$3" > "$f" ) 2>/dev/null && return 0
  [ "$4" = 0 ] || return 1
  # Replacing an earlier claim: one hook at a time. Whoever finds the lock taken
  # came at the same moment as the one that holds it, and shares its chime.
  if ! mkdir "$f.lock" 2>/dev/null; then
    # Left by a hook that was killed in between.
    [ -z "$(find "$f.lock" -maxdepth 0 -mmin +1 2>/dev/null)" ] || rmdir "$f.lock" 2>/dev/null
    return 1
  fi
  at="" type=""
  read -r at type _ 2>/dev/null < "$f"
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  if [ "$type" != "$2" ] || { [ "$type" != question ] && [ $((now - at)) -ge "$DS_VOICE_CHIME_REPEAT" ]; }; then
    ( umask 077; printf '%s %s %s\n' "$now" "$2" "$3" > "$f" ) 2>/dev/null && rc=0
  fi
  rmdir "$f.lock" 2>/dev/null
  return "$rc"
}

# Chime from one hook event, at once: the announcer's grace delay is for speech.
# Runs on every event, so whatever cannot chime returns before any process starts.
_ds_voice_on_chime_event() {  # event-type hook-input
  local et="$1" input="$2" type="" note=0 sid tool f="" claimed=""
  case "$et" in
    permission.request|notification) ;;
    tool.start) case "$input" in *'"AskUserQuestion"'*) type=question ;; *) return 0 ;; esac ;;
    elicitation.request) type=question ;;
    response.complete) type=finished ;;
    response.failed) type=failed ;;
    tool.complete|tool.fail|prompt.submit|prompt.expansion|elicitation.response|permission.denied|session.end)
      # Only settles what chimed before; usually nothing has.
      for f in "$DS_VOICE_DIR/chimed/"*; do break; done
      [ -e "$f" ] || return 0 ;;
    *) return 0 ;;
  esac
  sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] || return 0
  f="$DS_VOICE_DIR/chimed/$(_ds_voice_safe "$sid")"
  tool=$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)
  case "$et" in
    permission.request) [ "$tool" = AskUserQuestion ] && type=question || type=permission ;;
    tool.start) [ "$tool" = AskUserQuestion ] || return 0 ;;
    notification)
      note=1
      case "$(printf '%s' "$input" | jq -r '.notification_type // empty' 2>/dev/null)" in
        permission_prompt) type=permission ;;
        elicitation_dialog) type=question ;;
        idle_prompt) rm -f "$f"; return 0 ;;
        *) return 0 ;;
      esac ;;
    tool.complete|tool.fail)
      # Another call finishing in parallel does not answer the prompt.
      read -r _ _ claimed 2>/dev/null < "$f"
      [ -n "$claimed" ] && [ "$claimed" != "$(_ds_voice_chime_call "$tool" "$input")" ] || rm -f "$f"
      return 0 ;;
    response.complete|response.failed) rm -f "$f" ;;
    elicitation.request) ;;
    *) rm -f "$f"; return 0 ;;
  esac
  _ds_voice_window_on chime || return 0
  case "$type" in
    permission|question) _ds_voice_chime_claim "$sid" "$type" "$(_ds_voice_chime_call "$tool" "$input")" "$note" || return 0 ;;
  esac
  _ds_voice_chime "$type"
}

# --- Auto voice (/devscope:voice auto on): reply summaries ---

# Independent of the announcer: on every finished turn, queue Claude's reply
# for speak.sh to summarize and speak. A turn that already spoke an explanation
# (/devscope:voice explain) is not summarized on top of it.
_ds_voice_on_reply_event() {  # event-type hook-input
  _ds_voice_window_on auto || return 0
  local et="$1" input="$2" sid pid eid job tmp cwd privacy="${DEVSCOPE_PRIVACY:-standard}" last="" background=true
  case "$et" in
    prompt.submit|response.complete) ;;
    *) return 0 ;;
  esac
  sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
  if [ "$et" = prompt.submit ]; then
    # A turn interrupted after it spoke never reached Stop: forget it.
    pid=$(_ds_voice_claude_pid)
    [ -n "$pid" ] && rm -f "$DS_VOICE_DIR/spoke/$pid"
    # The developer started this turn; one that ends without a prompt came
    # from a background event (a monitor, a task notification).
    if [ -n "$sid" ]; then
      _ds_voice_mkdirs
      : > "$DS_VOICE_DIR/prompted/$(_ds_voice_safe "$sid")" 2>/dev/null
    fi
    return 0
  fi
  [ -n "$sid" ] || return 0
  if [ -f "$DS_VOICE_DIR/prompted/$(_ds_voice_safe "$sid")" ]; then
    background=false
    rm -f "$DS_VOICE_DIR/prompted/$(_ds_voice_safe "$sid")"
  fi
  pid=$(_ds_voice_claude_pid)
  if [ -n "$pid" ] && [ -f "$DS_VOICE_DIR/spoke/$pid" ]; then
    rm -f "$DS_VOICE_DIR/spoke/$pid"
    return 0
  fi
  _ds_voice_muted && return 0
  [ "$(_ds_voice_conf .engine auto)" = "off" ] && return 0
  # Nobody at the computer: a summary of this reply would be stale by the
  # time anyone hears it, and it is on screen anyway.
  _ds_voice_can_play || return 0
  # Private sessions keep the reply on this machine and get the template.
  [ "$privacy" = "private" ] || last=$(printf '%s' "$input" | jq -r \
    --argjson h "$DS_VOICE_REPLY_HEAD" --argjson t "$DS_VOICE_REPLY_TAIL" '
      .last_assistant_message // "" | if length > ($h + $t) then .[:$h] + " ... " + .[-$t:] else . end' 2>/dev/null)
  eid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || echo "r-$(_ds_now_ns)")
  _ds_voice_mkdirs
  job="$DS_VOICE_DIR/replies/$(_ds_voice_safe "$sid").json"
  tmp="$job.tmp.$$"
  cwd=$(printf '%s' "$input" | jq -r '.cwd // ""' 2>/dev/null)
  jq -n --arg eid "$eid" --arg sid "$sid" --arg dsid "${DS_VOICE_SESSION:-$sid}" --arg privacy "$privacy" --arg last "$last" \
    --arg project "$(basename "${cwd:-session}")" --arg branch "$(_ds_voice_branch "$cwd")" --argjson bg "$background" \
    '{eventId: $eid, sessionId: $sid, dsSessionId: $dsid, project: $project, branch: $branch, lastMessage: $last,
      privacy: $privacy, background: $bg}' \
    > "$tmp" && mv "$tmp" "$job" || { rm -f "$tmp"; return 0; }
  _ds_voice_spawn "$DS_VOICE_LIB_DIR/speak.sh" reply "$sid" "$eid"
}

# The text for a queued reply: an AI summary, or the template when the session
# is private, the reply was empty or the server fails. Fails when the server
# judged the reply not worth saying (background noise, nothing new): then
# nothing is spoken. voice.json `auto_skip: false` asks for every reply.
_ds_voice_reply_text() {  # job-file
  local body text="" privacy sid csid may_skip=true rc
  read -r privacy < <(jq -r '.privacy' "$1" 2>/dev/null) || return 1
  sid=$(jq -r '.dsSessionId // .sessionId // ""' "$1" 2>/dev/null)
  csid=$(jq -r '.sessionId // ""' "$1" 2>/dev/null)
  [ "$(_ds_voice_conf .auto_skip true)" = false ] && may_skip=false
  if [ "$privacy" != "private" ] && [ -n "${DEVSCOPE_API_KEY:-}" ]; then
    body=$(jq -c --arg length "$(_ds_voice_verbosity auto)" --arg label "$(_ds_voice_label "$sid")" \
      --argjson skip "$may_skip" --arg previous "$(_ds_voice_last_said "$csid")" \
      '{trigger: "reply", project: .project, last_message: .lastMessage, length: $length,
        session_id: (.dsSessionId // .sessionId), label: $label}
       + (if $skip then {may_skip: true, background: (.background // false), previous: $previous} else {} end)
       | with_entries(select(.value != "" and .value != null))' "$1" 2>/dev/null)
    if printf '%s' "$body" | jq -e '.last_message' >/dev/null 2>&1; then
      text=$(_ds_voice_summary "$body" "$sid"); rc=$?
      if [ "$rc" = 2 ]; then
        _ds_voice_log "skip reply ($(jq -r 'if .background then "background" else "prompted" end' "$1" 2>/dev/null)): nothing worth saying"
        return 1
      fi
    fi
  fi
  [ -n "$text" ] || text=$(_ds_voice_template finished "$(_ds_voice_name "$1")")
  printf '%s' "$text"
}

# Delete a session's marker. With a tool name, only a marker for that tool (or
# one without a tool) is cleared, so another tool finishing in parallel does not
# count as answering a permission prompt.
_ds_voice_clear() {
  local m mt
  m=$(_ds_voice_marker "$1")
  [ -f "$m" ] || return 0
  if [ -n "${2:-}" ]; then
    mt=$(jq -r '.tool // ""' "$m" 2>/dev/null)
    [ -z "$mt" ] || [ "$mt" = "$2" ] || return 0
  fi
  rm -f "$m"
}

# What the summary may say about the block, within the privacy mode. Standard
# mode sends no more than its events already do; private mode sends nothing.
_ds_voice_detail() {  # type tool hook-input
  local type="$1" tool="$2" input="$3" sub
  case "${DEVSCOPE_PRIVACY:-standard}" in
    private) return 0 ;;
    open)
      printf '%s' "$input" | jq -r --arg t "$type" '
        if $t == "failed" then (.error // "" | tostring)
        elif .tool_input then
          (.tool_input | .questions[0].question // .description // .command // .file_path // .url // tostring)
        else (.message // "") end | .[:300]' 2>/dev/null
      return 0 ;;
  esac
  case "$type" in
    failed) printf '%s' "$input" | jq -r '.error // "" | tostring | .[:300]' 2>/dev/null ;;
    permission)
      if [ -n "$tool" ]; then
        sub=$(_ds_extract_subcommand "$tool" "$(printf '%s' "$input" | jq -c '.tool_input // {}' 2>/dev/null)")
        case "$tool" in
          Bash) [ -n "$sub" ] && printf 'runs the %s command' "$sub" ;;
          Read|Write|Edit) [ -n "$sub" ] && printf 'a .%s file' "$sub" ;;
        esac
      else
        _ds_voice_notification_message "$input"
      fi ;;
    question) _ds_voice_notification_message "$input" ;;
  esac
  return 0
}

# A Notification's message, which standard-mode events already send. Elicitation
# and AskUserQuestion text is sent only in open mode, so it is not used here.
_ds_voice_notification_message() {
  printf '%s' "$1" | jq -r 'if .hook_event_name == "Notification" then .message // "" | .[:100] else "" end' 2>/dev/null
}

# PID of the Claude Code process this hook runs under, or nothing.
_ds_voice_claude_pid() {
  local p=$$ i=0
  # Test hook: a PID, or "none" to skip the lookup.
  if [ -n "${DS_VOICE_CLAUDE_PID:-}" ]; then
    case "$DS_VOICE_CLAUDE_PID" in *[!0-9]*) ;; *) printf '%s' "$DS_VOICE_CLAUDE_PID" ;; esac
    return
  fi
  # Claude Code tells its commands and hooks its own PID.
  case "${CLAUDE_PID:-}" in
    ''|*[!0-9]*) ;;
    *) if kill -0 "$CLAUDE_PID" 2>/dev/null; then printf '%s' "$CLAUDE_PID"; return; fi ;;
  esac
  while [ "$p" -gt 1 ] && [ "$i" -lt 12 ]; do
    case "$(ps -o comm= -p "$p" 2>/dev/null)" in
      claude|*/claude) printf '%s' "$p"; return ;;
      node|*/node) ps -o args= -p "$p" 2>/dev/null | grep -q claude && { printf '%s' "$p"; return; } ;;
    esac
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    [ -n "$p" ] || return 0
    i=$((i + 1))
  done
}

# The start of a Bash command as it appears in the argv of the shell Claude
# Code runs it in (`... eval '<command>'`): up to the first quote, which the
# eval escapes, and at most 60 characters.
# What a permission prompt wants to do, as words after "wants to": Claude's own
# description of a Bash command ("run the test suite"), else the program
# ("run git push"), a file name for edits, a host for fetches. Kept in the local
# marker for the fallback sentence. That sentence may still be voiced by the
# server (voice-audio), so standard mode says no more than its events send: the
# first word of the command, a file's extension. Private sessions never use the
# server voice and open mode sends the description anyway, so both get it all.
_ds_voice_action() {  # hook-input [privacy]
  if [ "${2:-standard}" = "standard" ]; then
    local tool sub
    tool=$(printf '%s' "$1" | jq -r '.tool_name // ""' 2>/dev/null)
    sub=$(_ds_extract_subcommand "$tool" "$(printf '%s' "$1" | jq -c '.tool_input // {}' 2>/dev/null)")
    case "$sub" in *[!a-z0-9._+-]*) sub="" ;; esac
    case "$tool" in
      "") ;;
      Bash) printf 'run %s' "${sub:-a command}" ;;
      Edit|MultiEdit|NotebookEdit) printf 'edit a %s' "${sub:+$sub }file" ;;
      Write) printf 'write a %s' "${sub:+$sub }file" ;;
      Read) printf 'read a %s' "${sub:+$sub }file" ;;
      WebFetch) printf 'open a web page' ;;
      WebSearch) printf 'search the web' ;;
      mcp__*) printf 'use %s' "$(printf '%s' "$tool" | awk -F'__' '{print $2}' | sed 's/^claude_ai_//; s/[_-]/ /g')" ;;
      *) printf 'use %s' "$tool" ;;
    esac
    return 0
  fi
  printf '%s' "$1" | jq -r '
    def clean: gsub("[`*\"_#<>]"; "") | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ") | rtrimstr(".");
    def base: split("/") | map(select(. != "")) | last // "";
    def lowerfirst: if test("^[A-Z][a-z]") then (.[:1] | ascii_downcase) + .[1:] else . end;
    def program:
      [ split("\n")[0] | splits("&&|\\|\\||;|\\|") | ltrimstr(" ") | select(length > 0) | select(test("^cd( |$)") | not) ][0] // ""
      | split(" ") | map(select(length > 0))
      | until((.[0] // "") | test("^([A-Za-z_][A-Za-z0-9_]*=|sudo$|env$|time$|nohup$|exec$|command$)") | not; .[1:])
      | if length == 0 then ""
        else (.[0] | base | ascii_downcase) as $p
        | if ($p | test("^(git|docker|bun|npm|pnpm|yarn|cargo|go|kubectl|systemctl|gh|make|uv|pip|terraform)$"))
             and ((.[1] // "") | test("^[a-z][a-z-]*$"))
          then "\($p) \(.[1])" else $p end
        end
      | select(test("^[a-z0-9][a-z0-9._+-]*( [a-z-]+)?$"));
    .tool_name as $t | (.tool_input // {}) as $in
    | if $t == "Bash" then
        (($in.description // "" | clean | lowerfirst | select(test("^[A-Za-z]")) | .[:100]) //
         ($in.command // "" | program | "run \(.)") // "run a command")
      elif $t == "Edit" or $t == "MultiEdit" or $t == "NotebookEdit" then
        ($in.file_path // $in.notebook_path // "" | base | clean | select(length > 0) | "edit \(.)") // "edit a file"
      elif $t == "Write" then ($in.file_path // "" | base | clean | select(length > 0) | "write \(.)") // "write a file"
      elif $t == "Read" then ($in.file_path // "" | base | clean | select(length > 0) | "read \(.)") // "read a file"
      elif $t == "WebFetch" then
        ($in.url // "" | capture("^[a-z]+://(?<h>[^/:?#]+)").h | ltrimstr("www.") | "open a page on \(.)") // "open a web page"
      elif $t == "WebSearch" then "search the web"
      elif ($t // "") | startswith("mcp__") then ($t | split("__")[1] | sub("^claude_ai_"; "") | gsub("[_-]"; " ") | "use \(.)")
      elif ($t // "") != "" then "use \($t)"
      else "" end' 2>/dev/null
}

_ds_voice_command_needle() {
  printf '%s' "$1" | jq -r '.tool_input.command // "" | split("\n")[0] | split("\u0027")[0] | .[:60]' 2>/dev/null
}

# Claude Code has no hook for "the user approved": a running tool only shows up
# at PostToolUse, after it finishes. A Bash command is visible sooner, as a
# child process of the session's claude process, so an approved long-running
# command is detected here instead of being announced as still waiting.
_ds_voice_tool_started() {  # marker-file
  local pid needle
  pid=$(jq -r '.claudePid // ""' "$1" 2>/dev/null)
  needle=$(jq -r '.match // ""' "$1" 2>/dev/null)
  [ -n "$pid" ] && [ "${#needle}" -ge 3 ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  ps -Ao ppid=,args= 2>/dev/null | awk -v p="$pid" -v n="$needle" '$1 == p && index($0, n) { f = 1 } END { exit !f }'
}

_ds_voice_arm() {  # session-id type hook-input
  local sid="$1" type="$2" input="$3" m tool cwd last eid tmp pid="" match="" action
  m=$(_ds_voice_marker "$sid")
  tool=$(printf '%s' "$input" | jq -r '.tool_name // ""' 2>/dev/null)
  # The same block reported twice (hook plus notification) keeps its timer.
  if [ -f "$m" ] && [ "$(jq -r '.type + "|" + .tool' "$m" 2>/dev/null)" = "$type|$tool" ]; then
    return 0
  fi
  cwd=$(printf '%s' "$input" | jq -r '.cwd // ""' 2>/dev/null)
  last=""
  [ "${DEVSCOPE_PRIVACY:-standard}" = "open" ] && \
    last=$(printf '%s' "$input" | jq -r '.last_assistant_message // "" | .[:1500]' 2>/dev/null)
  # Local only (never sent): what the fallback sentence says the session wants to do.
  action=""
  [ "$type" = "permission" ] && action=$(_ds_voice_action "$input" "${DEVSCOPE_PRIVACY:-standard}")
  # Local only (never sent): lets the timer see an approved command running.
  if [ "$type" = "permission" ] && [ "$tool" = "Bash" ]; then
    pid=$(_ds_voice_claude_pid)
    match=$(_ds_voice_command_needle "$input")
  fi
  eid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || echo "v-$(_ds_now_ns)")
  _ds_voice_mkdirs
  tmp="$m.tmp.$$"
  jq -n \
    --arg eid "$eid" --arg sid "$sid" --arg dsid "${DS_VOICE_SESSION:-$sid}" --arg type "$type" --arg tool "$tool" \
    --arg project "$(basename "${cwd:-session}")" --arg branch "$(_ds_voice_branch "$cwd")" \
    --arg detail "$(_ds_voice_detail "$type" "$tool" "$input")" \
    --arg last "$last" --arg privacy "${DEVSCOPE_PRIVACY:-standard}" \
    --arg pid "$pid" --arg match "$match" --arg action "$action" \
    --argjson now "$(date +%s)" \
    '{eventId: $eid, sessionId: $sid, dsSessionId: $dsid, type: $type, tool: $tool, project: $project, branch: $branch,
      detail: $detail, lastMessage: $last, privacy: $privacy, armedAt: $now, spoken: 0,
      claudePid: $pid, match: $match, action: $action}' \
    > "$tmp" && mv "$tmp" "$m" || { rm -f "$tmp"; return 0; }
  _ds_voice_spawn "$DS_VOICE_LIB_DIR/timer.sh" "$sid" "$eid"
}

# Remember which session this Claude Code window runs, for speech started from a
# command (/devscope:voice explain), which is told no session id. Only when it
# is cheap (Claude Code gave its PID) or voice is set up, so a plugin user who
# never uses voice pays no process lookups.
_ds_voice_note_session() {  # hook-input
  local sid pid f
  [ -n "${CLAUDE_PID:-}" ] || [ -f "$DS_VOICE_CONFIG" ] || return 0
  sid=$(printf '%s' "$1" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] || return 0
  pid=$(_ds_voice_claude_pid)
  [ -n "$pid" ] || return 0
  _ds_voice_mkdirs
  f="$DS_VOICE_DIR/sessions/$pid"
  [ "$(cat "$f" 2>/dev/null)" = "$sid" ] && return 0
  find "$DS_VOICE_DIR/sessions" -type f -mtime +2 -delete 2>/dev/null || true
  ( umask 077; printf '%s' "$sid" > "$f" ) 2>/dev/null || true
}

# The session id of the Claude Code window this command runs in, if known.
_ds_voice_this_session() {
  local pid
  pid=$(_ds_voice_claude_pid)
  [ -n "$pid" ] && cat "$DS_VOICE_DIR/sessions/$pid" 2>/dev/null
  return 0
}

# Start a process that outlives the hook (Claude Code may reap the hook's group).
_ds_voice_spawn() {
  if command -v setsid >/dev/null 2>&1; then
    ( setsid "$@" </dev/null >/dev/null 2>&1 & )
  elif command -v perl >/dev/null 2>&1; then  # macOS: no setsid(1), perl ships with it
    ( perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$@" </dev/null >/dev/null 2>&1 & )
  else
    ( nohup "$@" </dev/null >/dev/null 2>&1 & )
  fi
}

# Print when a marker's next announcement is due (epoch seconds). Fails when
# the marker is gone, stale (removed here) or out of reminders.
_ds_voice_due() {  # marker-file now
  local f="$1" now="$2" armed type spoken since interval
  read -r armed type spoken < <(jq -r '"\(.armedAt) \(.type) \(.spoken)"' "$f" 2>/dev/null) || return 1
  [ -n "$spoken" ] || return 1
  # A mute silences everything: what was waiting when it ran out is dropped,
  # not caught up on. (Unmuting early sets mute_until to 0 and keeps it.)
  since=$(_ds_voice_int .mute_until 0)
  if [ "$since" -gt "$armed" ] && [ "$now" -ge "$since" ]; then
    rm -f "$f"
    return 1
  fi
  if [ $((now - armed)) -ge "$DS_VOICE_STALE_SEC" ]; then
    rm -f "$f"
    return 1
  fi
  [ "$spoken" -le "$(_ds_voice_int .max_reminders "$DS_VOICE_MAX_REMINDERS")" ] || return 1
  interval=$(_ds_voice_int .reminder_interval "$DS_VOICE_REMINDER_INTERVAL")
  [ "$interval" -ge "$DS_VOICE_MIN_REMINDER_INTERVAL" ] || interval=$DS_VOICE_MIN_REMINDER_INTERVAL
  echo $((armed + $(_ds_voice_delay "$type") + spoken * interval))
}

# --- Announcing ---

# The local sentence, for private sessions or when the server cannot write one.
# A reminder says how long the session has waited, so it does not sound like a repeat.
_ds_voice_template() {  # type name [action] [seconds waited; empty for the first announcement]
  # A name with a topic ("api-service, oauth login") is said first, on its own.
  local who="$2" action="${3:-}" mins=""
  [ -n "${4:-}" ] && mins=$(_ds_voice_minutes "$4")
  case "$2" in *", "*) printf '%s. ' "$2"; who="It" ;; esac
  if [ -z "$mins" ]; then
    case "$1" in
      permission) if [ -n "$action" ]; then printf '%s wants to %s.' "$who" "$action"
                  else printf '%s needs your OK.' "$who"; fi ;;
      question) printf '%s has a question for you.' "$who" ;;
      failed) printf '%s stopped with an error.' "$who" ;;
      *) printf '%s is done and waiting for you.' "$who" ;;
    esac
  else
    case "$1" in
      permission) if [ -n "$action" ]; then printf '%s has been waiting %s to %s.' "$who" "$mins" "$action"
                  else printf '%s has been waiting %s for your OK.' "$who" "$mins"; fi ;;
      question) printf '%s has been waiting %s for your answer.' "$who" "$mins" ;;
      failed) printf '%s stopped with an error %s ago.' "$who" "$mins" ;;
      *) printf '%s has been done for %s.' "$who" "$mins" ;;
    esac
  fi
}

# "a minute", "two minutes", "15 minutes": seconds rounded to whole minutes.
_ds_voice_minutes() {  # seconds
  local m=$((($1 + 30) / 60))
  [ "$m" -ge 1 ] || m=1
  [ "$m" -eq 1 ] && { printf 'a minute'; return; }
  printf '%s minutes' "$(_ds_voice_count_word "$m")"
}

# The sentence for one marker: an AI summary unless the session is private or
# the backend is unreachable, then the local template.
_ds_voice_text() {
  local f="$1" type tool privacy spoken body text="" sid waited
  read -r type privacy spoken < <(jq -r '"\(.type) \(.privacy) \(.spoken)"' "$f" 2>/dev/null) || return 1
  tool=$(jq -r '.tool' "$f" 2>/dev/null)
  sid=$(jq -r '.dsSessionId // .sessionId // ""' "$f" 2>/dev/null)
  if [ "$privacy" != "private" ] && [ -n "${DEVSCOPE_API_KEY:-}" ]; then
    body=$(jq -c --arg label "$(_ds_voice_label "$sid")" \
      '{trigger: .type, project: .project, tool: .tool, detail: .detail, last_message: .lastMessage,
        session_id: (.dsSessionId // .sessionId), label: $label}
       | with_entries(select(.value != "" and .value != null))' "$f" 2>/dev/null)
    text=$(_ds_voice_summary "$body" "$sid")
  fi
  if [ "$spoken" -gt 0 ] 2>/dev/null; then
    waited=$(( $(date +%s) - $(jq -r '.armedAt // 0' "$f" 2>/dev/null) ))
    if [ -n "$text" ]; then text="Still waiting, $(_ds_voice_minutes "$waited") now. $text"
    else text=$(_ds_voice_template "$type" "$(_ds_voice_name "$f")" "$(jq -r '.action // ""' "$f" 2>/dev/null)" "$waited"); fi
    [ "$spoken" -ge "$(_ds_voice_int .max_reminders "$DS_VOICE_MAX_REMINDERS")" ] && text="Last reminder. $text"
  else
    [ -n "$text" ] || text=$(_ds_voice_template "$type" "$(_ds_voice_name "$f")" "$(jq -r '.action // ""' "$f" 2>/dev/null)")
  fi
  printf '%s' "$text"
}

_ds_voice_count_word() {
  local words=(zero one two three four five six seven eight nine)
  [ "$1" -lt 10 ] && printf '%s' "${words[$1]}" || printf '%s' "$1"
}

# Count one more announcement, unless the session re-armed or moved on meanwhile.
_ds_voice_bump() {  # marker-file event-id
  local tmp="$1.tmp.$$"
  [ "$(jq -r '.eventId' "$1" 2>/dev/null)" = "$2" ] || return 0
  jq '.spoken += 1' "$1" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  # Answered while jq ran: moving now would bring the marker back.
  if [ "$(jq -r '.eventId' "$1" 2>/dev/null)" = "$2" ]; then mv "$tmp" "$1"; else rm -f "$tmp"; fi
}

# Speak every marker that is due. Runs under the speak lock, so whichever timer
# gets there first announces for all sessions and the rest find nothing left.
# Markers due within the batch window count too when that makes a batch.
_ds_voice_announce_due() {
  local now f due eid text names n i privacy
  local -a files=() eids=() soon=() soon_eids=()
  _ds_voice_muted && return 0
  now=$(date +%s)
  for f in "$DS_VOICE_PENDING"/*.json; do
    [ -f "$f" ] || continue
    due=$(_ds_voice_due "$f" "$now") || continue
    [ "$due" -le $((now + DS_VOICE_BATCH_WINDOW)) ] || continue
    if _ds_voice_tool_started "$f"; then
      rm -f "$f"
      continue
    fi
    eid=$(jq -r '.eventId' "$f" 2>/dev/null)
    if [ "$now" -ge "$due" ]; then
      files+=("$f"); eids+=("$eid")
    else
      soon+=("$f"); soon_eids+=("$eid")
    fi
  done
  n=${#files[@]}
  [ "$n" -gt 0 ] || return 0

  if [ $((n + ${#soon[@]})) -ge "$DS_VOICE_BATCH_MIN" ]; then
    for i in "${!soon[@]}"; do files+=("${soon[$i]}"); eids+=("${soon_eids[$i]}"); done
    n=${#files[@]}
    names=$(for f in "${files[@]}"; do _ds_voice_batch_name "$f"; echo; done | awk '
      { a[NR] = $0 } END { for (i = 1; i <= NR; i++) printf "%s%s", (i == 1 ? "" : (i == NR ? " and " : ", ")), a[i] }')
    text="$(_ds_voice_count_word "$n") sessions need you: $names."
    # It names every project, so it is private if any of them is.
    privacy=standard
    for f in "${files[@]}"; do
      [ "$(jq -r '.privacy' "$f" 2>/dev/null)" = "private" ] && privacy=private
    done
    _ds_voice_log "speak: $text"
    local -a specs=()
    for i in "${!files[@]}"; do specs+=("${files[$i]}:${eids[$i]}"); done
    _ds_voice_speak_announcement "$text" "$privacy" "${specs[@]}"
    for i in "${!files[@]}"; do _ds_voice_bump "${files[$i]}" "${eids[$i]}"; done
    return 0
  fi

  for i in "${!files[@]}"; do
    f="${files[$i]}"
    text=$(_ds_voice_text "$f") || continue
    # Summarizing takes a moment; skip a session that was answered meanwhile.
    [ "$(jq -r '.eventId' "$f" 2>/dev/null)" = "${eids[$i]}" ] || continue
    _ds_voice_log "speak: $text"
    _ds_voice_speak_announcement "$text" "$(jq -r '.privacy' "$f" 2>/dev/null)" "$f:${eids[$i]}"
    _ds_voice_bump "$f" "${eids[$i]}"
  done
}

# True while any of these blocks still waits: its marker has the same eventId
# and, when asked, its approved Bash command is not yet seen running.
_ds_voice_any_waiting() {  # check-running marker:event-id...
  local check="$1" spec f
  shift
  for spec in "$@"; do
    f="${spec%:*}"
    [ "$(jq -r '.eventId' "$f" 2>/dev/null)" = "${spec##*:}" ] || continue
    [ "$check" = 1 ] && _ds_voice_tool_started "$f" && continue
    return 0
  done
  return 1
}

# Speak an announcement, cut short once every block it is about was answered
# (marker cleared or re-armed by a later event, or the approved command is
# running), so a prompt you already settled is not read out to the end. The
# speech runs in its own process group (set -m), and every process in its tree
# is signalled too, since `timeout` (around the player) makes a group of its
# own. It gets its own TMPDIR (ann/<pid>, pruned once that pid is gone), so a
# cut or a killed timer leaves no audio file behind.
_ds_voice_speak_announcement() {  # text privacy marker:event-id...
  local text="$1" privacy="$2" pid tmpd d pids n=0 why
  shift 2
  for d in "$DS_VOICE_DIR/ann/"*; do
    [ -d "$d" ] && ! kill -0 "${d##*/}" 2>/dev/null && rm -rf "$d"
  done
  tmpd="$DS_VOICE_DIR/ann/$$"
  mkdir -p "$tmpd" 2>/dev/null || { _ds_voice_speak "$text" "$privacy"; return 0; }
  set -m
  ( TMPDIR="$tmpd"; _ds_voice_speak "$text" "$privacy" ) &
  pid=$!
  set +m
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
    n=$((n + 1))
    # The process check (ps) once a second, the marker check every time.
    if _ds_voice_muted; then why=muted
    else _ds_voice_any_waiting "$(( n % 5 == 0 ))" "$@" && continue; why=answered; fi
    # Listed before the group goes, while the tree still hangs together.
    pids=$(_ds_voice_tree "$pid")
    kill -TERM -- "-$pid" 2>/dev/null
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null
    _ds_voice_log "$why: announcement cut short"
    break
  done
  wait "$pid" 2>/dev/null
  rm -rf "$tmpd"
  return 0
}

# Run a command while holding the global speak lock.
# Run a command when it is this process's turn to speak. Every speaker takes a
# ticket; the oldest ticket whose process is alive goes next, and the lock
# keeps two speakers from ever overlapping. Nothing waits on a fixed timeout:
# a turn is skipped only when it waited DS_VOICE_QUEUE_MAX_WAIT (stale) or its
# holder died, so sessions finishing at the same time are all heard, in order.
_ds_voice_with_lock() {
  local q="$DS_VOICE_DIR/queue" lock="$DS_VOICE_DIR/speak.lock" ticket start
  _ds_voice_mkdirs
  ticket="$q/$(_ds_now_ns)-$$"
  ( umask 077; : > "$ticket" ) 2>/dev/null || return 0
  start=$(date +%s)
  while [ -e "$ticket" ]; do
    if [ "$(_ds_voice_queue_head)" = "$ticket" ]; then
      # DS_VOICE_NO_FLOCK (tests): take the macOS path on Linux too.
      if [ -z "${DS_VOICE_NO_FLOCK:-}" ] && command -v flock >/dev/null 2>&1; then
        # The ticket goes once the turn is over, so the next one waits for it.
        ( flock -w 5 9 || exit 0; "$@"; rm -f "$ticket" ) 9>"$lock"
      elif _ds_voice_mkdir_lock "$lock.d"; then
        "$@"; rm -f "$ticket"
        rm -rf "$lock.d"
      fi
    fi
    [ -e "$ticket" ] || break
    if [ $(( $(date +%s) - start )) -ge "$DS_VOICE_QUEUE_MAX_WAIT" ]; then
      _ds_voice_log "waited ${DS_VOICE_QUEUE_MAX_WAIT}s to speak: dropped as stale"
      rm -f "$ticket"
      break
    fi
    sleep 0.2
  done
  return 0
}

# The oldest ticket whose process is still alive. Tickets of processes that
# died (killed, crashed, closed laptop) are removed, so they never block.
_ds_voice_queue_head() {
  local t pid
  for t in $(ls "$DS_VOICE_DIR/queue" 2>/dev/null | sort); do
    pid=${t##*-}
    if kill -0 "$pid" 2>/dev/null; then
      printf '%s/queue/%s' "$DS_VOICE_DIR" "$t"
      return 0
    fi
    rm -f "$DS_VOICE_DIR/queue/$t"
  done
}

# macOS has no flock: mkdir is atomic. The holder writes its pid inside, and
# the lock is taken over only when that process is gone, never because speech
# ran long (an age rule let a waiter talk over a long explanation).
_ds_voice_mkdir_lock() {  # lock-dir
  local holder
  if mkdir "$1" 2>/dev/null; then
    printf '%s' "$$" > "$1/pid"
    return 0
  fi
  holder=$(cat "$1/pid" 2>/dev/null)
  if { [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; } || \
     { [ -z "$holder" ] && [ -n "$(find "$1" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
    # Rename before removing: only one waiter can win the rename.
    mv "$1" "$1.stale.$$" 2>/dev/null && rm -rf "$1.stale.$$"
  fi
  return 1
}

# --- Speech engines ---

# Voiced by the DevScope server (/api/ai/voice-audio, Kokoro on the homelab),
# so no local model is needed. Only for text the server already produced or
# may see: never for `private` sessions. Fails when the server has no voice.
_ds_voice_server() {  # text privacy
  local wav rc=1
  wav="$(mktemp "${TMPDIR:-/tmp}/ds-voice.XXXXXX")" || return 1
  if _ds_voice_server_fetch "$1" "${2:-standard}" "$wav"; then
    _ds_voice_play "$wav"; rc=$?
  fi
  rm -f "$wav"
  return "$rc"
}

# Fetch the server voice for a text (at most 440 characters) into a WAV file,
# trying a passing failure again up to `attempts` times in all (default 2).
_ds_voice_server_fetch() {  # text privacy out-file [attempts] [pad-ms]
  local body code cfg="" attempt=1 attempts="${4:-2}" pad="${5:-}" rc
  [ "${2:-standard}" != "private" ] && [ -n "${DEVSCOPE_API_KEY:-}" ] || return 1
  # volume is only sent when set, so the server's default applies otherwise.
  # `model` picks the server's voice by name (/devscope:voice model); unset, the
  # server's default. `voice` is a Kokoro voice name, ignored by other voices.
  body=$(jq -nc --arg t "$1" --arg v "$(_ds_voice_conf .voice "$DS_VOICE_SERVER_VOICE")" \
    --arg model "$(_ds_voice_conf .model "")" \
    --argjson s "$(_ds_voice_speed)" \
    --arg vol "$(_ds_voice_conf .volume "")" --arg pad "$pad" \
    '{text: $t, voice: $v, speed: $s} + (if $vol == "" then {} else {volume: ($vol | tonumber)} end)
     + (if $model == "" then {} else {model: $model} end)
     + (if $pad == "" then {} else {pad_ms: ($pad | tonumber)} end)' 2>/dev/null) || return 1
  cfg="header = \"x-api-key: ${DEVSCOPE_API_KEY}\""
  while :; do
    code=$(printf '%s' "$cfg" | curl --config - -s -o "$3" -w '%{http_code} %{content_type}' \
      -X POST "${DEVSCOPE_URL}/api/ai/voice-audio" -H "x-requested-with: devscope-cli" \
      -H "Content-Type: application/json" -d "$body" --max-time "$DS_VOICE_SERVER_TIMEOUT" 2>/dev/null)
    rc=$?
    # The status arrives with the headers: a download cut short (curl timed out
    # mid-body) still says 200 and would play with its ending missing.
    case "$code" in
      "200 audio/"*) [ "$rc" -eq 0 ] && return 0; code="000 partial (curl $rc)" ;;
    esac
    case "${code%% *}" in
      401|429|502|503|504|000|'') ;;
      *) break ;;
    esac
    [ "$attempt" -lt "$attempts" ] || break
    attempt=$((attempt + 1))
    sleep "$DS_VOICE_SERVER_RETRY_DELAY"
  done
  _ds_voice_log "server voice unavailable (${code:-no response}) $(head -c 160 "$3" 2>/dev/null | tr -d '\n')"
  return 1
}

_ds_voice_piper_bin() {
  if command -v piper >/dev/null 2>&1; then
    command -v piper
  elif [ -x "$DS_VOICE_DATA/piper/piper" ]; then
    printf '%s' "$DS_VOICE_DATA/piper/piper"
  else
    return 1
  fi
}

# Run a speech engine or player, killed if it hangs (it holds the speak lock).
_ds_voice_run() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$DS_VOICE_SPEAK_TIMEOUT" "$@"
  elif command -v perl >/dev/null 2>&1; then  # macOS
    perl -e 'alarm shift; exec @ARGV' "$DS_VOICE_SPEAK_TIMEOUT" "$@"
  else
    "$@"
  fi
}

# The audio player this computer has, or nothing.
_ds_voice_player() {
  local p
  for p in paplay pw-play aplay afplay; do
    command -v "$p" >/dev/null 2>&1 && { printf '%s' "$p"; return 0; }
  done
  return 1
}

# Plays at the playback volume unless given one; aplay has no volume option.
_ds_voice_play() {  # file [volume]
  local p vol="${2:-}"
  p=$(_ds_voice_player) || return 1
  [ -n "$vol" ] || vol=$(_ds_voice_playback_volume)
  case "$p" in
    paplay) _ds_voice_run paplay --volume="$(awk -v v="$vol" 'BEGIN { printf "%d", v * 65536 }')" "$1" ;;
    pw-play) _ds_voice_run pw-play --volume "$vol" "$1" ;;
    afplay) _ds_voice_run afplay -v "$vol" "$1" ;;
    *) _ds_voice_run "$p" "$1" ;;
  esac >/dev/null 2>&1
}

_ds_voice_piper() {
  local bin model wav rc
  bin=$(_ds_voice_piper_bin) || return 1
  model=$(_ds_voice_conf .piper_model "$DS_VOICE_DEFAULT_MODEL")
  [ -f "$model" ] || return 1
  wav="$(mktemp "${TMPDIR:-/tmp}/ds-voice.XXXXXX")" || return 1
  # Piper stretches time: a length scale of 1/speed.
  printf '%s\n' "$1" | _ds_voice_run "$bin" --model "$model" --output_file "$wav" \
    --length_scale "$(awk -v s="$(_ds_voice_speed)" 'BEGIN { printf "%.2f", 1 / s }')" >/dev/null 2>&1 && _ds_voice_play "$wav"
  rc=$?
  rm -f "$wav"
  return "$rc"
}

_ds_voice_system() {
  local s wpm rate
  s=$(_ds_voice_speed)
  # say and espeak take words per minute (about 175 is natural); spd-say -100..100.
  wpm=$(awk -v s="$s" 'BEGIN { printf "%d", 175 * s }')
  rate=$(awk -v s="$s" 'BEGIN { r = (s - 1) * 100; if (r > 100) r = 100; if (r < -100) r = -100; printf "%d", r }')
  if command -v say >/dev/null 2>&1; then _ds_voice_run say -r "$wpm" "$1"
  elif command -v spd-say >/dev/null 2>&1; then _ds_voice_run spd-say -w -r "$rate" "$1"
  elif command -v espeak-ng >/dev/null 2>&1; then _ds_voice_run espeak-ng -s "$wpm" "$1"
  elif command -v espeak >/dev/null 2>&1; then _ds_voice_run espeak -s "$wpm" "$1"
  else return 1
  fi >/dev/null 2>&1
}

# Which engine would speak right now: piper, system or none.
_ds_voice_engine() {
  local engine
  engine=$(_ds_voice_conf .engine auto)
  [ "$engine" = "off" ] && { echo none; return; }
  case "$engine" in
    auto|server) [ -n "${DEVSCOPE_API_KEY:-}" ] && { echo server; return; } ;;
  esac
  if [ "$engine" != "system" ] && _ds_voice_piper_bin >/dev/null && \
     [ -f "$(_ds_voice_conf .piper_model "$DS_VOICE_DEFAULT_MODEL")" ]; then
    echo piper; return
  fi
  if command -v say >/dev/null 2>&1 || command -v spd-say >/dev/null 2>&1 || \
     command -v espeak-ng >/dev/null 2>&1 || command -v espeak >/dev/null 2>&1; then
    echo system; return
  fi
  echo none
}

# Speak a sentence: the server voice (not for private sessions), else Piper
# when installed, else the OS voice; silent if none works.
_ds_voice_speak() {  # text [privacy]
  local engine text privacy="${2:-standard}"
  # Engines take the text as an argument: a leading "-" (a project folder
  # named "-o x", say) would be parsed as an option.
  text=$(printf '%s' "$1" | sed 's/^[^[:alnum:]]*//')
  [ -n "$text" ] || return 0
  set -- "$text"
  engine=$(_ds_voice_conf .engine auto)
  [ "$engine" = "off" ] && return 0
  if [ -n "${DS_VOICE_SPEAK_LOG:-}" ]; then  # test hook
    [ -n "${DS_VOICE_TIMELINE:-}" ] && printf 'start %s %s\n' "$(_ds_now_ns)" "$1" >> "$DS_VOICE_TIMELINE"
    [ -n "${DS_VOICE_TEST_SPEAK_SEC:-}" ] && sleep "$DS_VOICE_TEST_SPEAK_SEC"
    [ -n "${DS_VOICE_TIMELINE:-}" ] && printf 'end %s %s\n' "$(_ds_now_ns)" "$1" >> "$DS_VOICE_TIMELINE"
    printf '%s\n' "$1" >> "$DS_VOICE_SPEAK_LOG"
    [ -n "${DS_VOICE_PRIVACY_LOG:-}" ] && printf '%s\n' "$privacy" >> "$DS_VOICE_PRIVACY_LOG"
    return 0
  fi
  case "$engine" in
    auto|server) _ds_voice_server "$1" "$privacy" && return 0 ;;
  esac
  _ds_voice_speak_local "$1"
}

# Piper when installed (unless the engine is `system`), else the OS voice.
_ds_voice_speak_local() {  # text
  local text
  text=$(printf '%s' "$1" | sed 's/^[^[:alnum:]]*//')
  [ -n "$text" ] || return 0
  if [ "$(_ds_voice_conf .engine auto)" != "system" ] && _ds_voice_piper "$text"; then return 0; fi
  _ds_voice_system "$text" || _ds_voice_log "no speech engine available"
  return 0
}

# --- Long speech (explanations, reply summaries) ---

# Progress for the devscope-live mod's bar, written only under speak.sh (which
# sets DS_VOICE_PROGRESS_KIND) and only by the process holding the speak lock.
# `at` is when this phase or piece began (epoch ms), `pieceMs` how long the
# piece plays (0 when unknown), `pid` the speak.sh process group to stop.
_ds_voice_progress() {  # phase [piece pieces [piece-ms]]
  [ -n "${DS_VOICE_PROGRESS_KIND:-}" ] || return 0
  local tmp="$DS_VOICE_PROGRESS.tmp.$$"
  jq -n --arg kind "$DS_VOICE_PROGRESS_KIND" --arg project "${DS_VOICE_PROGRESS_PROJECT:-}" \
    --arg session "${DS_VOICE_PROGRESS_SESSION:-}" \
    --arg phase "$1" --argjson piece "${2:-0}" --argjson pieces "${3:-0}" --argjson ms "${4:-0}" \
    --argjson at "$(( $(_ds_now_ns) / 1000000 ))" --argjson pid "$$" \
    '{kind: $kind, project: $project, phase: $phase, piece: $piece, pieces: $pieces,
      pieceMs: $ms, at: $at, pid: $pid}
     + (if $session == "" then {} else {sessionId: $session} end)' > "$tmp" 2>/dev/null && mv "$tmp" "$DS_VOICE_PROGRESS" || rm -f "$tmp"
}

# Remove the progress file if this process wrote it.
_ds_voice_progress_done() {
  [ "$(jq -r '.pid' "$DS_VOICE_PROGRESS" 2>/dev/null)" = "$$" ] && rm -f "$DS_VOICE_PROGRESS"
  return 0
}

# How long a WAV file plays, in milliseconds (0 when the header is unreadable).
_ds_voice_wav_ms() {
  local rate size
  rate=$(od -An -t u4 -j 28 -N 4 "$1" 2>/dev/null | tr -d ' ')
  size=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
  case "$rate" in ''|*[!0-9]*) echo 0; return ;; esac
  case "$size" in ''|*[!0-9]*) echo 0; return ;; esac
  [ "$rate" -gt 0 ] && [ "$size" -gt 44 ] || { echo 0; return; }
  echo $(( (size - 44) * 1000 / rate ))
}

# Split a text into the pieces it is voiced in, one per line. Each piece is a
# separate recording, and the voice's intonation restarts at each one, so:
# text that fits one voice-audio request (DS_VOICE_ONE_REQUEST) stays whole;
# longer text is split only between sentences, packing whole sentences up to
# DS_VOICE_CHUNK_MAX (the first piece about DS_VOICE_CHUNK_FIRST, so speech
# starts quickly); a single sentence over the maximum is split at a comma,
# semicolon or colon, and at a word only as a last resort. The text is cut
# after DS_VOICE_LONG_MAX characters, at a piece boundary.
_ds_voice_chunks() {
  printf '%s\n' "$1" | tr '\n\r\t' '   ' | awk -v first="$DS_VOICE_CHUNK_FIRST" \
    -v max="$DS_VOICE_CHUNK_MAX" -v one="$DS_VOICE_ONE_REQUEST" -v cap="$DS_VOICE_LONG_MAX" '
    function flush_units(text,   i, k, parts, cur, word) {
      # A sentence longer than max: clauses first, then words.
      if (length(text) <= max) { units[++nu] = text; return }
      k = split(text, parts, " "); cur = ""
      for (i = 1; i <= k; i++) {
        word = substr(parts[i], 1, max)
        if (cur != "" && length(cur) + 1 + length(word) > max) { units[++nu] = cur; cur = "" }
        cur = (cur == "" ? word : cur " " word)
        if (length(cur) >= max / 2 && word ~ /[,;:]$/) { units[++nu] = cur; cur = "" }
      }
      if (cur != "") units[++nu] = cur
    }
    { for (i = 1; i <= NF; i++) w[++n] = $i }
    END {
      text = ""
      for (i = 1; i <= n; i++) text = (text == "" ? w[i] : text " " w[i])
      if (text == "") exit
      if (length(text) <= one) { print text; exit }
      # Sentences, each a unit (or several, when longer than max).
      sentence = ""
      for (i = 1; i <= n; i++) {
        sentence = (sentence == "" ? w[i] : sentence " " w[i])
        if (w[i] ~ /[.!?][")]*$/) { flush_units(sentence); sentence = "" }
      }
      if (sentence != "") flush_units(sentence)
      # Pack whole units into pieces; the first is kept short for a quick start.
      cur = ""; lim = first; total = 0
      for (i = 1; i <= nu && total < cap; i++) {
        if (cur != "" && (length(cur) + 1 + length(units[i]) > lim || (lim == first && length(cur) >= first / 2))) {
          print cur; total += length(cur); cur = ""; lim = max
        }
        if (total >= cap) break
        cur = (cur == "" ? units[i] : cur " " units[i])
      }
      if (cur != "" && total < cap) print cur
    }'
}

# A process and everything it started, one pid per line.
_ds_voice_tree() {  # pid
  local c
  printf '%s\n' "$1"
  for c in $(pgrep -P "$1" 2>/dev/null); do _ds_voice_tree "$c"; done
}

# End a process and everything it started (the speech engine under timeout).
_ds_voice_kill_tree() {  # pid
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do _ds_voice_kill_tree "$c"; done
  kill "$1" 2>/dev/null
  return 0
}

# Speak a long text as one utterance with a local voice. The screen lock is
# checked while it plays, since there is no next piece to stop at.
_ds_voice_speak_whole() {  # text privacy
  local ms pid timeout
  _ds_voice_can_play || { _ds_voice_log "screen locked: speech not started"; return 0; }
  # About 15 characters a second at 1x, a little slower than the voices talk:
  # the bar's length, and twice that (at least the usual limit) before a hung
  # engine is killed.
  ms=$(awk -v n="${#1}" -v s="$(_ds_voice_speed)" 'BEGIN { printf "%d", n * 1000 / (15 * s) }')
  timeout=$(( ms / 500 + 30 ))
  [ "$timeout" -ge "$DS_VOICE_SPEAK_TIMEOUT" ] || timeout=$DS_VOICE_SPEAK_TIMEOUT
  _ds_voice_progress speaking 0 1 "$ms"
  ( DS_VOICE_SPEAK_TIMEOUT=$timeout; _ds_voice_speak "$1" "$2" ) &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if ! _ds_voice_can_play; then
      _ds_voice_log "screen locked: speech stopped"
      _ds_voice_kill_tree "$pid"
      break
    fi
    sleep 1
  done
  wait "$pid" 2>/dev/null || true
  return 0
}

# Speak a long text piece by piece. With the server voice the next piece is
# fetched while the current one plays, so there is no gap; if the server fails
# partway, the rest is spoken with a local voice.
_ds_voice_speak_long() {  # text [privacy]
  local privacy="${2:-standard}" engine chunk dir next i=0 n
  local -a chunks=()
  while IFS= read -r chunk; do
    [ -n "$chunk" ] && chunks+=("$chunk")
  done < <(_ds_voice_chunks "$1")
  n=${#chunks[@]}
  [ "$n" -gt 0 ] || return 0
  engine=$(_ds_voice_conf .engine auto)
  [ "$engine" = "off" ] && return 0
  # `model local`: the computer's own voice takes any length, so the text (cut
  # as above) is spoken in one go, without the intonation restarting each piece.
  if [ "$engine" = "system" ]; then
    _ds_voice_speak_whole "${chunks[*]}" "$privacy"
    return 0
  fi
  if [ -n "${DS_VOICE_SPEAK_LOG:-}" ] || [ "$privacy" = "private" ] || [ -z "${DEVSCOPE_API_KEY:-}" ] || \
     { [ "$engine" != "auto" ] && [ "$engine" != "server" ]; }; then
    while [ "$i" -lt "$n" ]; do
      _ds_voice_can_play || { _ds_voice_log "screen locked: speech stopped"; break; }
      _ds_voice_progress speaking "$i" "$n"
      _ds_voice_speak "${chunks[$i]}" "$privacy"
      i=$((i + 1))
    done
    return 0
  fi
  _ds_voice_can_play || { _ds_voice_log "screen locked: speech not started"; return 0; }
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ds-voice.XXXXXX") || return 0
  _ds_voice_progress voicing 0 "$n"
  # Only the last piece ends with padding; the others run straight on.
  if ! _ds_voice_server_fetch "${chunks[0]}" "$privacy" "$dir/0.wav" 2 "$( [ "$n" -gt 1 ] && echo 0)"; then
    while [ "$i" -lt "$n" ]; do
      _ds_voice_can_play || { _ds_voice_log "screen locked: speech stopped"; break; }
      _ds_voice_progress speaking "$i" "$n"
      _ds_voice_speak_local "${chunks[$i]}"
      i=$((i + 1))
    done
    rm -rf "$dir"
    return 0
  fi
  while [ "$i" -lt "$n" ]; do
    next=""
    if [ $((i + 1)) -lt "$n" ]; then
      # Mid-speech, a switch to the local voice is jarring: try harder (this
      # runs while the current piece plays, so the wait is mostly hidden).
      _ds_voice_server_fetch "${chunks[$((i + 1))]}" "$privacy" "$dir/$((i + 1)).wav" 4 \
        "$( [ $((i + 2)) -lt "$n" ] && echo 0)" &
      next=$!
    fi
    if ! _ds_voice_can_play; then
      _ds_voice_log "screen locked: speech stopped"
      [ -z "$next" ] || wait "$next"
      break
    fi
    _ds_voice_progress speaking "$i" "$n" "$(_ds_voice_wav_ms "$dir/$i.wav")"
    _ds_voice_play "$dir/$i.wav"
    i=$((i + 1))
    if [ -n "$next" ] && ! wait "$next"; then
      while [ "$i" -lt "$n" ]; do
        _ds_voice_can_play || { _ds_voice_log "screen locked: speech stopped"; break; }
        _ds_voice_progress speaking "$i" "$n"
        _ds_voice_speak_local "${chunks[$i]}"
        i=$((i + 1))
      done
    fi
  done
  rm -rf "$dir"
  return 0
}
