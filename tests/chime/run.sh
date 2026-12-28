#!/usr/bin/env bash
# Tests for chimes (/devscope:chime, scripts/voice/) driven through the real
# hook scripts against a stub DevScope server. A fake paplay on PATH logs what
# would be played.
#
#   bash tests/chime/run.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S="$ROOT/scripts"
TMP=$(mktemp -d)
export HOME="$TMP" XDG_CONFIG_HOME="$TMP/config"
unset DEVSCOPE_PRIVACY CLAUDE_PID
# shellcheck disable=SC1091
. "$ROOT/tests/lib/stub.sh"
LOCK="$TMP/locked"; export DS_VOICE_LOCKED_FILE="$LOCK" DEVSCOPE_NO_DRAIN=1
export DS_VOICE_CLAUDE_PID=$$   # this shell stands in for the Claude Code window
CONF="$XDG_CONFIG_HOME/devscope/voice.json"
VOICE="$HOME/.cache/devscope/voice"
PLAYED="$TMP/played"
mkdir -p "$TMP/bin"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$PLAYED" > "$TMP/bin/paplay"; chmod +x "$TMP/bin/paplay"
export PATH="$TMP/bin:$PATH"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1: $2"; }
is() {  # name got want
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', want '$3'"; fi
}
cli() { "$S/voice/cli.sh" chime "$@"; }
hook() {  # script session extra-json
  jq -n --arg s "$2" "{session_id: \$s, cwd: \"/work/cloud\"} + $3" | "$S/$1" >/dev/null 2>&1
}
# Chimes start detached: wait until nothing from scripts/ runs any more (a
# child not yet turned into speak.sh still has its parent's command line).
settle() {
  for _ in $(seq 1 200); do pgrep -f "$S/" >/dev/null || return 0; sleep 0.05; done
  echo "(still running after 10 s) "
}
fresh() { settle; rm -rf "$VOICE/chimed"; : > "$PLAYED"; }
# What played since `fresh`, by name.
chimed() { settle; sed 's|.*/||; s|\.[a-z]*$||' "$PLAYED" | tr '\n' ' ' | sed 's/ $//'; }

PERM='{hook_event_name: "PermissionRequest", tool_name: "Bash", tool_input: {command: "bun run migrate"}}'
PERM_NOTE='{hook_event_name: "Notification", notification_type: "permission_prompt", message: "Claude needs your permission"}'
DONE_BASH='{hook_event_name: "PostToolUse", tool_name: "Bash", tool_input: {command: "bun run migrate"}, tool_response: {}}'
DONE_OTHER='{hook_event_name: "PostToolUse", tool_name: "Bash", tool_input: {command: "bun test"}, tool_response: {}}'
DONE_READ='{hook_event_name: "PostToolUse", tool_name: "Read", tool_input: {file_path: "/x/a.ts"}, tool_response: {}}'
ASK='tool_name: "AskUserQuestion", tool_input: {questions: [{question: "Which layout?"}]}'
STOP='{hook_event_name: "Stop", last_assistant_message: "All done."}'
FAILED='{hook_event_name: "StopFailure", error: "rate_limit"}'

# 1. Opt-in.
fresh
hook permission-request.sh a1 "$PERM"; hook response-stop.sh a1 "$STOP"
is "off by default: silent" "$(chimed)" ""
[ ! -e "$VOICE/chimed/a1" ] && ok "off by default: nothing recorded" || bad "off state" "$(ls "$VOICE/chimed")"

# 2. Per window, over the default for new ones.
sleep 300 & OTHER=$!   # stands in for a second Claude Code window
[[ "$(cli)" == "Chimes in this session: on."* ]] && ok "chime alone turns this session on" || bad "toggle on" "$(cat "$VOICE/chime/$$")"
fresh; hook response-stop.sh b1 "$STOP"
is "this session chimes" "$(chimed)" "resolve"
fresh; DS_VOICE_CLAUDE_PID=$OTHER hook response-stop.sh b2 "$STOP"
is "another session does not" "$(chimed)" ""
cli default on >/dev/null
fresh; DS_VOICE_CLAUDE_PID=$OTHER hook response-stop.sh b2 "$STOP"
is "default on: another session chimes" "$(chimed)" "resolve"
cli >/dev/null
fresh; hook response-stop.sh b1 "$STOP"
is "chime again turns this session off, over the default" "$(chimed)" ""
[[ "$(cli list)" == "Chimes: off in this session (set here); new sessions: on"* ]] && ok "list shows this session and the default" || bad "list" "$(cli list)"
DS_VOICE_CLAUDE_PID=none "$S/voice/cli.sh" chime on >/dev/null && bad "no session" "accepted" || ok "chime needs to know the session"
kill "$OTHER"; wait "$OTHER" 2>/dev/null || true
: > "$VOICE/chime/$OTHER"; cli on >/dev/null
[ ! -e "$VOICE/chime/$OTHER" ] && ok "closed sessions are forgotten" || bad "prune" "$(ls "$VOICE/chime")"
[ ! -e "$VOICE/auto/$$" ] && [ "$(jq -r '.speak_replies // "unset"' "$CONF")" = unset ] && ok "auto voice is left alone" || bad "auto untouched" "$(cat "$CONF")"

# 3. A different sound for each kind of event, at once and with the announcer off.
fresh; hook permission-request.sh c1 "$PERM"; is "permission prompt: double" "$(chimed)" "double"
[ -z "$(ls "$VOICE/pending" 2>/dev/null)" ] && ok "the announcer stays off" || bad "announcer" "$(ls "$VOICE/pending")"
fresh; hook elicitation.sh c2 '{hook_event_name: "Elicitation", mcp_server_name: "db", message: "Which db?"}'; is "elicitation: rise" "$(chimed)" "rise"
fresh; hook response-failed.sh c3 "$FAILED"; is "failed turn: fall" "$(chimed)" "fall"
fresh; hook tool-use.sh c4 '{hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: "echo \"AskUserQuestion\""}}'
hook agent-stop.sh c4 '{hook_event_name: "SubagentStop", agent_id: "x"}'
is "other events: silent" "$(chimed)" ""
fresh; DEVSCOPE_PRIVACY=private hook permission-request.sh c5 "$PERM"; is "private sessions chime too (nothing is sent)" "$(chimed)" "double"

# 4. One prompt, one chime, however many hooks report it.
fresh
hook tool-use.sh d1 "{hook_event_name: \"PreToolUse\", $ASK}"
hook permission-request.sh d1 "{hook_event_name: \"PermissionRequest\", $ASK}"
hook tool-complete.sh d1 "$DONE_READ"   # a parallel tool is not the answer
hook notification.sh d1 "$PERM_NOTE"
is "a question reported three times chimes once" "$(chimed)" "rise"
hook tool-complete.sh d1 "{hook_event_name: \"PostToolUse\", $ASK, tool_response: {}}"
hook tool-use.sh d1 "{hook_event_name: \"PreToolUse\", $ASK}"
is "the next question chimes again" "$(chimed)" "rise rise"
fresh; hooks=()
for i in 1 2 3 4 5 6; do
  hook tool-use.sh "race$i" "{hook_event_name: \"PreToolUse\", $ASK}" & hooks+=($!)
  hook permission-request.sh "race$i" "{hook_event_name: \"PermissionRequest\", $ASK}" & hooks+=($!)
done
wait "${hooks[@]}"
is "both hooks at the same moment: still once" "$(chimed)" "rise rise rise rise rise rise"
fresh
hook permission-request.sh d2 "$PERM"; hook permission-request.sh d2 "$PERM"; hook notification.sh d2 "$PERM_NOTE"
is "parallel permission prompts share a chime" "$(chimed)" "double"
echo "$(( $(date +%s) - 60 )) permission Bash" > "$VOICE/chimed/d2"
hook permission-request.sh d2 "$PERM"
is "a later prompt chimes though the first command still runs" "$(chimed)" "double double"
hook tool-complete.sh d2 "$DONE_OTHER"; hook notification.sh d2 "$PERM_NOTE"
is "another Bash command finishing is not the answer" "$(chimed)" "double double"
hook tool-complete.sh d2 "$DONE_BASH"; hook notification.sh d2 "$PERM_NOTE"
is "a prompt only the notification reports chimes" "$(chimed)" "double double double"
hook prompt-submit.sh d2 '{hook_event_name: "UserPromptSubmit", prompt: "go on"}'
[ ! -e "$VOICE/chimed/d2" ] && ok "a new prompt settles it" || bad "settle" "$(cat "$VOICE/chimed/d2")"

# The same for claims that replace an old one. Waits for its own pids, in this
# shell: a bare `wait` in $( ) looped forever in CI on a job of the parent shell.
fresh; mkdir -p "$VOICE/chimed"; : > "$TMP/won"
for i in 1 2 3 4 5 6 7 8; do
  echo "$(( $(date +%s) - 60 )) permission Bash:1" > "$VOICE/chimed/old$i"
  claims=()
  for _ in 1 2 3 4 5; do
    ( . "$S/_helpers.sh"; . "$S/voice/lib.sh"; _ds_voice_chime_claim "old$i" permission Bash:2 0 && echo "$i" >> "$TMP/won" ) & claims+=($!)
  done
  wait "${claims[@]}" || true
done
is "prompts at the same moment after an old one: one claim each" "$(tr '\n' ' ' < "$TMP/won")" "1 2 3 4 5 6 7 8 "
[ -z "$(find "$VOICE/chimed" -name '*.lock')" ] && ok "no lock is left behind" || bad "lock" "$(ls "$VOICE/chimed")"
mkdir "$VOICE/chimed/old1.lock"; touch -d '5 minutes ago' "$VOICE/chimed/old1.lock"
echo "1 permission Bash:1" > "$VOICE/chimed/old1"
( . "$S/_helpers.sh"; . "$S/voice/lib.sh"; _ds_voice_chime_claim old1 permission Bash:2 0 || _ds_voice_chime_claim old1 permission Bash:2 0 ) \
  && ok "a lock left by a killed hook clears itself" || bad "stale lock" "$(ls "$VOICE/chimed")"

# 5. The event itself still reaches the server, whatever the chime state.
reset_hits; fresh
hook permission-request.sh e1 "$PERM"; hook tool-complete.sh e2 "$DONE_BASH"; hook tool-complete.sh e1 "$DONE_BASH"
is "events are sent as before" "$(events_of permission.request | wc -l | tr -d ' ')/$(events_of tool.complete | wc -l | tr -d ' ')" "1/2"

# 6. Mute and screen lock silence chimes; nothing is caught up on.
"$S/voice/cli.sh" mute 10m >/dev/null; fresh
hook permission-request.sh f1 "$PERM"
[[ "$(cli test)" == Muted* ]] && ok "muted: test not played" || bad "test muted" "$(cli test)"
"$S/voice/speak.sh" chime "$S/voice/chimes/ping.wav"
is "muted: silent, also when already started" "$(chimed)" ""
"$S/voice/cli.sh" unmute >/dev/null
touch "$LOCK"; fresh; hook response-stop.sh f2 "$STOP"; is "screen locked: silent" "$(chimed)" ""
cli test ping >/dev/null; is "screen locked: test and previews are silent too" "$(chimed)" ""
"$S/voice/cli.sh" when-locked play >/dev/null; hook response-stop.sh f2 "$STOP"; is "when-locked play: chimes" "$(chimed)" "resolve"
"$S/voice/cli.sh" when-locked quiet >/dev/null; rm -f "$LOCK"

# 7. Choosing sounds.
fresh; out=$(cli question marimba)
is "setting a sound plays it" "$(chimed)" "marimba"
is "and says so" "$out" "Chime for question: marimba."
fresh; hook elicitation.sh g1 '{hook_event_name: "Elicitation"}'; is "the chosen sound is used" "$(chimed)" "marimba"
cli finished off >/dev/null; fresh; hook response-stop.sh g2 "$STOP"; hook permission-request.sh g2 "$PERM"
is "one type off, the others stay" "$(chimed)" "double"
cp "$S/voice/chimes/ping.wav" "$TMP/my sound.wav"
(cd "$TMP" && cli finished my sound.wav >/dev/null)
is "own file, relative and with a space: full path stored" "$(jq -r .chime.finished "$CONF")" "$TMP/my sound.wav"
fresh; hook response-stop.sh g3 "$STOP"; is "own file is played" "$(chimed)" "my sound"
fresh; cli test "$TMP/my sound.wav" >/dev/null; is "test takes a path with a space" "$(chimed)" "my sound"
rm "$TMP/my sound.wav"; fresh; hook response-stop.sh g3 "$STOP"; is "own file gone: the default" "$(chimed)" "resolve"
grep -q "chime finished: cannot play" "$VOICE/voice.log" && ok "and logged" || bad "log" "$(cat "$VOICE/voice.log" 2>/dev/null)"
cli finished default >/dev/null; is "default forgets the choice" "$(jq -c .chime.finished "$CONF")" null
before=$(cat "$CONF")
for s in nope ../bell "$TMP" "$TMP/none.wav"; do cli failed "$s" >/dev/null && bad "sound '$s'" "accepted"; done
cli loud >/dev/null && bad "unknown subcommand" "accepted"
is "unknown sounds and subcommands are refused" "$(cat "$CONF")" "$before"
fresh; out=$(cli test)
is "test plays every type in turn" "$(chimed)" "double marimba resolve fall"
is "and names them" "$out" "Playing: permission (double), question (marimba), finished (resolve), failed (fall)."

# 8. Volume, separate from speech.
cli volume 0,5 >/dev/null; fresh; hook response-stop.sh h1 "$STOP"; chimed >/dev/null
grep -q -- "--volume=32768 .*resolve.wav" "$PLAYED" && ok "chime volume reaches the player" || bad "volume" "$(cat "$PLAYED")"
for v in 0 4 loud; do cli volume "$v" >/dev/null && bad "volume $v" "accepted"; done
is "volume out of range is refused" "$(jq -r .chime.volume "$CONF")" 0.5

# 9. A chime does not wait for speech to finish.
sleep 300 & SPEAKER=$!
mkdir -p "$VOICE/queue"; : > "$VOICE/queue/1-$SPEAKER"
fresh; hook response-stop.sh i1 "$STOP"; is "plays while something is being spoken" "$(chimed)" "resolve"
kill "$SPEAKER"; wait "$SPEAKER" 2>/dev/null || true

# 10. Players.
only() {  # player command... : with that player alone on PATH
  local bin="$TMP/only-$1" t
  mkdir -p "$bin"
  for t in awk cat date dirname basename grep head jq tr; do [ -e "$bin/$t" ] || ln -s "$(command -v "$t")" "$bin/$t"; done
  [ "$1" = none ] || { printf '#!/bin/sh\n' > "$bin/$1"; chmod +x "$bin/$1"; }
  shift
  ( PATH="$bin"; . "$S/_helpers.sh"; . "$S/voice/lib.sh"; "$@" )
}
printf 'FORM....AIFF' > "$TMP/x.aiff"
only aplay _ds_voice_chime_file "$TMP/x.aiff" >/dev/null && bad "aplay" "would play an AIFF file as noise" || ok "aplay is never given anything but WAV"
is "aplay plays ours" "$(only aplay _ds_voice_chime_file ping)" "$S/voice/chimes/ping.wav"
is "afplay takes other formats" "$(only afplay _ds_voice_chime_file "$TMP/x.aiff")" "$TMP/x.aiff"
only none _ds_voice_player >/dev/null && bad "no player" "found one" || ok "no player is noticed"

# 11. The WAV files are what make_chimes.py writes (within rounding), short and valid.
if out=$(python3 "$S/voice/make_chimes.py" "$TMP/made" && python3 - "$S/voice/chimes" "$TMP/made" <<'PY'
import array, os, sys, wave
have, made = sys.argv[1:]
assert sorted(os.listdir(have)) == sorted(os.listdir(made)), "different sounds"
for name in os.listdir(have):
    a, b = (wave.open(os.path.join(d, name)) for d in (have, made))
    assert a.getparams() == b.getparams(), name
    assert 0.2 < a.getnframes() / a.getframerate() <= 1.6, name + ": length"
    x, y = (array.array("h", w.readframes(w.getnframes())) for w in (a, b))
    assert max(abs(p - q) for p, q in zip(x, y)) <= 2, name + ": differs from make_chimes.py"
PY
) 2>&1; then ok "the sounds match their generator"; else bad "sounds" "$out"; fi

echo "---"; echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
