#!/usr/bin/env bash
# Tell the user that DevScope rejected their API key (HTTP 401).
#
# The background senders pause on a 401 and leave a marker (_ds_auth_rejected
# in _helpers.sh); their own stderr is never shown, so without this the user
# had no idea nothing was arriving. Registered synchronously (timeout 5) on:
#   SessionStart      -- every session while the key is rejected
#   UserPromptSubmit  -- once per rejection, so a key that goes bad mid-session
#                        is reported at the next prompt, not the next session
# Prints only a systemMessage (shown to the user, not to Claude). It reads a
# local file and never calls the network, so it costs nothing when all is well.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/_helpers.sh" 2>/dev/null || exit 0

INPUT=$(cat 2>/dev/null || true)
F=$(_ds_auth_file)
[ -f "$F" ] || exit 0
# A marker for another key or server: the user already changed it.
if [ "$(_ds_auth_field id)" != "$(_ds_auth_id)" ]; then
  rm -f "$F" 2>/dev/null
  exit 0
fi

HOOK=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // ""' 2>/dev/null || true)
NOTIFIED=$(_ds_auth_field notified)
[ "$HOOK" = "UserPromptSubmit" ] && [ "$NOTIFIED" = "1" ] && exit 0

# Remember that the user was told (atomic rewrite; other fields unchanged).
( umask 077
  sed 's/^notified=.*/notified=1/' "$F" > "$F.$$" 2>/dev/null && mv -f "$F.$$" "$F" ) 2>/dev/null \
  || rm -f "$F.$$" 2>/dev/null

FIRST=$(_ds_auth_field first)
SINCE=""
case "$FIRST" in
  ''|*[!0-9]*) ;;
  *) SINCE=$(date -d "@$FIRST" '+%Y-%m-%d %H:%M' 2>/dev/null || date -r "$FIRST" '+%Y-%m-%d %H:%M' 2>/dev/null || true) ;;
esac
MINUTES=$(( ${DEVSCOPE_AUTH_BACKOFF_SEC:-600} / 60 ))
[ "$MINUTES" -ge 1 ] || MINUTES=1

if [ -z "${DEVSCOPE_API_KEY:-}" ]; then
  WHAT="needs an API key, and none is set"
else
  WHAT="rejected your API key (HTTP 401)"
fi
MSG="DevScope: ${DEVSCOPE_URL} ${WHAT}${SINCE:+ since $SINCE}. Nothing is being recorded: sending is paused and tried again every ${MINUTES} min, and events are kept for up to 24 h. Create a new key in the DevScope dashboard and run /devscope:setup."

jq -n --arg m "$MSG" '{systemMessage: $m}'
exit 0
