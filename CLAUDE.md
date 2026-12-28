# CLAUDE.md

This file provides guidance to Claude Code when working with code in this repository.

## What is This

The Claude Code plugin for [DevScope](https://github.com/DowLucas/devscope). It hooks into Claude Code lifecycle events and sends them to a DevScope server for real-time monitoring.

This is a **standalone plugin repo** (`DowLucas/devscope-plugin`) that acts as both the plugin source and its own marketplace. There is no copy in the main DevScope monorepo.

## Plugin Structure

```
.claude-plugin/
  plugin.json          # Plugin manifest (name, version, description)
  marketplace.json     # Marketplace manifest (makes this repo a marketplace)
hooks/
  hooks.json           # Hook event → script mappings
commands/
  setup.md             # /devscope:setup slash command definition
  voice.md             # /devscope:voice (explain/auto/speed/on/off/mute/stop/test/setup)
  mute.md              # /devscope:mute <30m|1h|1h30m|off|status>: silence all voice for a while
  chime.md             # /devscope:chime: a sound when a session needs you or finishes, one per kind
  backfill-usage.md    # /devscope:backfill-usage (exact usage for past sessions)
scripts/
  _helpers.sh          # Shared helpers (config loading, SHA256, timestamps)
  token_usage.py       # Exact per-model token totals from transcripts (Stop/SessionEnd, /devscope:backfill-usage)
  bg_commands.py       # When background Bash commands settled, from the transcript (Stop/SessionEnd)
  send-event.sh        # Core event sender (all hooks call this)
  session-start.sh     # SessionStart hook
  session-end.sh       # SessionEnd hook
  tool-use.sh          # PreToolUse hook
  tool-complete.sh     # PostToolUse / PostToolUseFailure hook
  prompt-submit.sh     # UserPromptSubmit hook
  response-stop.sh     # Stop hook
  agent-start.sh       # SubagentStart hook
  agent-stop.sh        # SubagentStop hook
  notification.sh      # Notification hook
  pre-compact.sh       # PreCompact hook
  task-completed.sh    # TaskCompleted hook
  permission-request.sh # PermissionRequest hook
  config-change.sh     # ConfigChange hook
  tool-batch.sh        # PostToolBatch hook
  prompt-expansion.sh  # UserPromptExpansion hook
  response-failed.sh   # StopFailure hook
  model-switch.sh      # PostModelSwitch hook
  model-first-use.sh   # SessionStart + PostModelSwitch (sync): first use of a model, asks Claude to offer a CLAUDE.md/memory review
  auth-notice.sh       # SessionStart + UserPromptSubmit (sync): tells the user the API key was rejected (401)
  permission-denied.sh # PermissionDenied hook
  task-created.sh      # TaskCreated hook
  cwd-changed.sh       # CwdChanged hook
  directory-added.sh   # DirectoryAdded hook
  setup-hook.sh        # Setup hook (plugin init/maintenance)
  setup.sh             # Interactive setup (used by install.sh) — NOT a hook
  voice/               # Voice: lib.sh (arm/clear/announce, auto voice, long speech), timer.sh, speak.sh, cli.sh; chimes/*.wav (written by make_chimes.py)
install.sh             # One-liner installer with gum UI
mods/devscope-live/    # Second plugin: a Claude Code mod (see below)
docs/specs/            # Design specs
```

## DevScope Live mod (`mods/devscope-live`)

A separate plugin in the same marketplace (`source: ./mods/devscope-live`), built on
Claude Code's function hooks ("mods", early access; verified on 2.1.291). Design and the
`/api/live` backend contract: `docs/specs/2026-10-06-devscope-live-design.md`. It adds
in-session features (team prompts, team skills, stuck band, outcome labels, commit/PR
links, the voice progress bar); the Bash plugin still ships all events. It has its own version in its
`plugin.json` and its `marketplace.json` entry (keep both in sync); changing it does not
require bumping the `devscope` plugin.

```bash
claude plugin validate mods/devscope-live   # what the engine would refuse
claude plugin test mods/devscope-live       # tests/*.test.ts(x) against the engine
# Loading the mod writes .claude-plugin/types/ (self-ignored) and tsconfig.json (ignored).
```

Rules the engine enforces (learned the hard way):
- `$` may only be passed to functions **declared at the top level of the same file**. All
  I/O (`$.http`, `$.store`, `$.process`, ...) lives in `hooks/register.tsx`; the other
  files in `hooks/` are pure logic, which is also what the logic tests import.
- `$.http.fetch` has no timeout: race it with `$.clock.sleep`. Network work never runs
  inside `session.start` (it would delay the first prompt): schedule it with
  `$.clock.after(0, ...)`.
- Gating hooks (`prompt.submit`, `tool.call`) carry `.catch(($, e, next) => next(e))` so a
  failure lets the call through without running it twice.
- In tests, every event the test raises needs a stand-in beneath the plugin
  (`on('prompt.submit', ...)`, `on('session.cwd', ...)`, ...), each event hooked once and
  before the test's first `$` call; events take their full input (`origin`, `wait`).
  `mock.clock` starts near 0, so "last time" defaults must be `-Infinity`, not 0.

## Hook Selection Rule

Only register hook events that Claude Code treats as **observations**. Some events
delegate a *job* to the hook, and registering one makes Claude Code stop doing that
job itself — merely being registered claims the role, whether or not the hook is
`async`:

- `WorktreeCreate` / `WorktreeRemove` — Claude Code branches on
  `hasWorktreeCreateHook()`; a registered hook must create the directory and echo
  its absolute path, or worktree isolation fails for every repo. **Never register.**
- `PreModelSwitch` — gates the model switch and waits for an answer. **Never
  register.**
- An event key the hooks-config schema does not accept fails validation for the
  **whole file**, so every hook in the plugin stops loading. 0.15.0 registered
  `PostModelSwitch`, which Claude Code 2.1.251 rejected, and disabled the plugin.
  2.1.291 accepts it, so 0.23.0 registers it again; on a Claude Code too old to
  accept the key, no DevScope hook loads. `tests/check-hooks-consistency.sh`
  enforces the accepted set; note that `claude plugin validate` does **not**
  check `hooks.json` in this repo, because it validates the marketplace manifest
  instead.
- `MessageDisplay` — rewrites displayed assistant text and fires on every flush of
  every message. **Never register.**

Events whose output is *optional* (`PreToolUse`, `PostToolUse`, `PostToolBatch`,
`Stop`, `TaskCompleted`, `PermissionRequest`, `PermissionDenied`, `Elicitation`,
`UserPromptExpansion`) are safe: staying silent means "no opinion".

Note that `async: true` makes a hook fire-and-forget. Its late response is
validated against a reduced schema that accepts only `systemMessage`, `metrics`,
and `hookSpecificOutput.additionalContext` — any permission decision, block, or
path it prints is discarded. A hook that must return a decision cannot be `async`.

## Claude Code Marketplace

### How It Works

This repo is both a **plugin** and a **marketplace**. The `.claude-plugin/marketplace.json` file makes it discoverable as a marketplace, and `.claude-plugin/plugin.json` defines the plugin itself.

Users install the plugin with two commands:
```bash
# 1. Add this repo as a marketplace source
claude plugin marketplace add DowLucas/devscope-plugin

# 2. Install the plugin from that marketplace
claude plugin install devscope
```

Or via the one-liner installer (`install.sh`) which does both steps automatically.

### Versioning

**Version bumps are required** for `claude plugin update` to fetch new code. Claude Code caches plugins by version at `~/.claude/plugins/cache/<marketplace>/<plugin>/<version>/`.

The version is set in `.claude-plugin/plugin.json`. The `marketplace.json` also has a version field — keep them in sync (plugin.json takes priority if they differ).

To release a new version:
1. Bump `version` in `.claude-plugin/plugin.json`
2. Bump `version` in `.claude-plugin/marketplace.json` (keep in sync)
3. Commit and push to `main`
4. Users run `claude plugin update devscope` (restart required to apply)

**GitHub raw content has ~5 min cache**, so updates may not be immediately visible after push.

### Local Development / Testing

```bash
# Test plugin locally without installing from marketplace
claude --plugin-dir /path/to/devscope-plugin

# Force-update cache without waiting for GitHub cache expiry
cp -r . ~/.claude/plugins/cache/devscope/devscope/<version>/
```

### CLI Reference

```bash
claude plugin marketplace add DowLucas/devscope-plugin  # Add marketplace
claude plugin install devscope                           # Install
claude plugin update devscope                            # Update (bump version first!)
claude plugin uninstall devscope                         # Uninstall
claude plugin marketplace remove devscope                # Remove marketplace
claude plugin list                                       # List installed plugins
claude plugin marketplace list                           # List marketplaces
claude plugin validate .                                 # Validate plugin structure
claude plugin enable devscope@devscope                   # Enable
claude plugin disable devscope@devscope                  # Disable
```

### Installation Scopes

| Scope | Flag | Settings file | Use case |
|---|---|---|---|
| `user` (default) | `--scope user` | `~/.claude/settings.json` | Personal, across all projects |
| `project` | `--scope project` | `.claude/settings.json` | Shared with team via VCS |
| `local` | `--scope local` | `.claude/settings.local.json` | Project-specific, gitignored |

### Plugin Internals

- **`${CLAUDE_PLUGIN_ROOT}`**: Environment variable set by Claude Code, resolves to the plugin's cache directory. All `hooks.json` script paths use this.
- **Installed plugins path**: `~/.claude/plugins/cache/devscope/devscope/<version>/`
- **Marketplace source path**: `~/.claude/plugins/marketplaces/devscope/` (git clone of this repo)
- **Plugin config**: `~/.claude/plugins/installed_plugins.json` and `~/.claude/settings.json` (`enabledPlugins`)

## Key Patterns

- Hook scripts are **non-blocking** — they must exit quickly and suppress errors. All but
  one get this from `"async": true` in `hooks.json`. `PreToolUse` is the exception: it is
  registered *without* `async` so it can return a `permissionDecision`, and `tool-use.sh`
  instead announces `{"async": true}` on its first stdout line unless
  `DEVSCOPE_NUDGE_MODE=hard`. Claude Code backgrounds the process on seeing that line, so
  the common path costs the session nothing while hard mode stays synchronous and can deny.
- Cross-platform support: Linux + macOS (SHA256, timestamps, UUID all have OS-specific fallbacks in `_helpers.sh`)
- Config is read from `~/.config/devscope/config` (or `$XDG_CONFIG_HOME/devscope/config`)
- Developer identity: `SHA256(git config user.email)`
- Events POST to `$DEVSCOPE_URL/api/events` with optional `x-api-key` header
- **Voice announcer** (opt-in, `/devscope:voice on`, settings in `~/.config/devscope/voice.json`):
  `send-event.sh` calls `_ds_voice_on_event` for every event. Blocking events (permission
  prompt, `AskUserQuestion`, elicitation, `StopFailure`, optionally `Stop`) write a marker to
  `~/.cache/devscope/voice/pending/<session>.json` and start a detached `timer.sh`; later
  activity from that session deletes the marker (tool events only for the same tool, so a
  parallel tool does not count as an answer). No hook fires on approval, so
  before speaking a Bash permission marker the timer checks whether the session's `claude`
  process has a child shell running that command (recorded locally at arm time); if so it
  was approved and the marker is dropped. When the grace delay passes with the marker
  still there, the timer takes the global speak lock and speaks every due marker: an AI
  sentence from `/api/ai/voice-summary`, or a local template for `private` sessions or when
  the backend fails; three or more due within 15 s become one sentence. The template says what a permission prompt
  wants to do (`_ds_voice_action`, stored as `action` in the local marker, never sent): Claude's description
  of the Bash command, else the program ("run git push"), a file name, a host; reminders say how long it has
  waited ("has been waiting five minutes to ..."), AI text gets "Still waiting, N minutes now.", and the
  last one starts "Last reminder.". Speech uses the
  server voice by default (`/api/ai/voice-audio`; the server picks among its named voices: on the
  homelab Chatterbox Turbo on the B580, with Kokoro as fallback; voice.json `model` asks for one by name
  via `/devscope:voice model`, sent as `model`, omitted for the server's default; `model local` sets
  `engine: system` instead, i.e. macOS `say` with the System voice (Siri voices included), no `-v`; `voice` is a Kokoro
  voice name, default `am_michael`; `speed` 1.2× by default, presets slow 1.0 / normal 1.2 / fast 1.5,
  or any number 0.5-2, via `/devscope:voice speed`, applied to every engine), never for `private` sessions; if the server has
  no voice or is unreachable it falls back to Piper if installed (`/devscope:voice setup`),
  else `say`/`spd-say`/`espeak`. What is sent follows the
  privacy mode: `standard` sends no more than its events do. Tests: `tests/voice/run.sh`.
- **Cut on answer** (`_ds_voice_speak_announcement`): the announcer speaks in a background job in
  its own process group (`set -m`) and polls the markers it is about every 0.2 s (the approved-command
  `ps` check once a second). Once none still has the eventId it was armed with, it signals the group
  *and* every pid in the tree listed beforehand (`_ds_voice_tree`), since GNU `timeout` around the
  player makes a group of its own. Speech gets `TMPDIR=voice/ann/<timer-pid>`, pruned when that pid
  is dead, so a cut or a killed timer leaves no WAV behind. Log line: `answered: announcement cut short`.
- **Mute** (`/devscope:mute`, `cli.sh mute`; voice.json `mute_until`): silences everything, chimes included. Setting it runs
  `stop` (speak.sh speakers), and `_ds_voice_speak_announcement` cuts an announcement when it sees the mute;
  `speak.sh` skips replies and explanations, `cli.sh say`/`test` refuse. Markers armed before `mute_until` are
  dropped by `_ds_voice_due` once it passes (no catch-up); `mute off` sets 0 and keeps them (the timer notices
  within `DS_VOICE_MAX_SLEEP`).
- **Chimes** (`/devscope:chime`, `cli.sh chime`; opt-in): `_ds_voice_on_chime_event` runs on every event before the
  announcer and auto voice, independent of both, and plays `permission` / `question` / `finished` / `failed` at once
  through a detached `speak.sh chime <file>`, outside the speech queue (it may sound over speech). On or off per window
  in `chime/<claude-pid>`, default voice.json `chime.default`; auto voice uses the same `_ds_voice_window_*` helpers.
  `chime.<type>` is a name in `scripts/voice/chimes/`, a macOS system sound, an absolute path or `off`; unset means
  `_ds_voice_chime_default`, and so does a file that is gone. `chime.volume` is separate from `playback_volume`.
  Claude Code reports one prompt several times (AskUserQuestion: PreToolUse, PermissionRequest and a notification), so
  `chimed/<session>` (`<epoch> <type> <call>`, created with noclobber, replaced under `<session>.lock`; `call` is the
  tool plus a checksum of its input, since PermissionRequest has no `tool_use_id`) is claimed first: a notification
  only chimes when there is no claim, a question once until it is answered, permission prompts once per 3 s, by time and not until
  answered because no hook fires on approval and a second prompt may come while the approved command still runs.
  aplay plays a non-WAV file as noise, so with aplay only WAV is accepted. Tests: `tests/chime/run.sh` (fake `paplay`).
- **Speech queue** (`_ds_voice_with_lock`): every speaker (timer announcements, `speak.sh`
  replies and explanations) writes `queue/<ns>-<pid>`; the oldest ticket whose pid is alive is
  next, and the lock (flock, or on macOS a `speak.lock.d/pid` taken over only when that pid is
  dead) makes overlap impossible. No fixed wait: a turn is dropped only after
  `DS_VOICE_QUEUE_MAX_WAIT` (900 s) or when its process died. Reply summaries are fetched before
  the turn (in `speak.sh`), not under it. Tests set `DS_VOICE_NO_FLOCK=1` to exercise the macOS
  path, and `DS_VOICE_TEST_SPEAK_SEC` / `DS_VOICE_TIMELINE` to give fake speech a duration.
- **Endings**: `_ds_voice_server_fetch` needs curl's exit status 0 as well as `200 audio/*` (a
  timeout mid-body still reports 200). It passes `pad_ms` to voice-audio: `0` for every piece of
  long speech but the last, so only the end carries the server's trailing silence.
- **Session labels** (`labels/<session>`): every summary request sends `session_id` and, once known,
  the session's `label`. The server answers with text that already starts with the label and returns
  `label` ("project, topic" from the session title, else its branch); `_ds_voice_summary` keeps the
  first one per session and it is sent back on later calls, so a session's spoken name never changes.
  Fallback templates start with the kept label, else project + local branch (`_ds_voice_name`; the
  branch is read with `git symbolic-ref` at arm time, stored in the job file, never sent), and the
  batch sentence says "topic in project" (`_ds_voice_batch_name`) so labels' commas do not merge.
- **Auto voice** (opt-in) is per Claude Code window: `/devscope:voice auto` writes `auto/<claude-pid>`
  (`on`/`off`; the PID comes from Claude Code's `CLAUDE_PID`, else a walk up the process tree, so it survives
  `/clear`), and windows without one follow `speak_replies` in voice.json (`/devscope:voice auto-default`).
  Files of closed windows are pruned when `auto` runs. Alias `replies` = `auto`. It is
  independent of the announcer. On `response.complete`, `_ds_voice_on_reply_event` writes
  `replies/<session>.json` (the reply's first 2800 + last 1100 chars; nothing for `private`)
  and spawns `speak.sh reply`, which asks `/api/ai/voice-summary` with `trigger: "reply"`
  and speaks under the lock; a newer reply from the same session replaces an older one.
  This deliberately sends response text in `standard` mode too: the user turned the
  feature on for exactly that, and the endpoint stores nothing.
- **Skipping noise** (voice.json `auto_skip`, default on): the reply request carries `may_skip: true`,
  `background` (no `prompt.submit` since the last turn: `prompted/<session>` is written by the prompt
  hook and consumed by Stop, so a turn started by a monitor or task notification is background) and
  `previous` (the summary last spoken for the session, `last/<session>`, written by `speak.sh` after
  speaking). The server may answer `{skip: true}`; `_ds_voice_summary` then returns 2, nothing is
  spoken, the job is removed and `voice.log` gets `skip reply (background|prompted)`. A server
  without skip support ignores the fields and always returns text.
- **Verbosity** (`/devscope:voice verbosity`, voice.json `verbosity: {explain, auto}`: short |
  normal | long). Auto voice sends it as `length` with the `reply` summary request. Explain
  mode reads it inline (`` !`cli.sh verbosity explain` `` in commands/voice.md) and its level
  table sets the script's word count and card size; `--short` / `--long` override it.
- **Long speech** (`/devscope:voice explain` → `cli.sh say`, text on stdin): `speak.sh say` speaks
  it detached via `_ds_voice_speak_long`, which splits it into pieces of at most 400
  characters (first at most 200, so speech starts fast; `voice-audio` takes 440) and fetches
  the next piece while the current one plays. With `model local` (`engine: system`) it is not split:
  `_ds_voice_speak_whole` speaks the text (still cut at `DS_VOICE_LONG_MAX`) as one utterance, with an
  estimated `pieceMs` (15 chars/s at 1x) for the bar and a speech timeout scaled to it. `say` touches `spoke/<claude-pid>` so that
  turn's reply is not also summarized; the Stop hook consumes it, a new prompt clears it.
  `cli.sh stop` kills every registered `speakers/<pid>` process group.
- **Screen lock** (`_ds_voice_screen_locked`, `_ds_voice_can_play`; voice.json `when_locked:
  quiet|play`, default quiet). macOS: `ioreg -n Root -d1` → `"CGSSessionScreenIsLocked"=Yes`, or
  `ScreenSaverEngine` running. Linux: logind `LockedHint` of the user's graphical session
  (`loginctl show-user $USER -p Display`, falling back to `$XDG_SESSION_ID`). Anything it cannot
  read counts as unlocked (SSH, servers, lockers without LockedHint). While locked: `timer.sh`
  holds due announcements (re-checks every `DS_VOICE_LOCK_POLL` s, reminder count untouched; the
  30-minute stale rule still drops them), `_ds_voice_on_reply_event` and `speak.sh reply` skip auto
  voice, `_ds_voice_speak_long` stops before the next piece (with `model local`, whose speech is one
  piece, it polls the lock every second while speaking and kills the engine). Tests use `DS_VOICE_LOCKED_FILE`
  (locked while the file exists) and fake `loginctl`/`ioreg` on `PATH`.
- **Pieces** (`_ds_voice_chunks`): each piece is a separate recording and the voice's intonation
  restarts at each, so text up to `DS_VOICE_ONE_REQUEST` (440, what voice-audio takes) is never
  split; longer text is split only between sentences (first piece about 200 chars), and a single
  sentence over 400 at a comma/semicolon/colon, at a word only as a last resort.
- **`progress.json`** is the contract with the devscope-live mod's voice bar: the speak lock
  holder (`speak.sh`, `DS_VOICE_PROGRESS_KIND` set) writes `{kind, project, phase:
  summarizing|voicing|speaking, piece, pieces, pieceMs, at (epoch ms), pid}` atomically per
  phase and piece (`pieceMs` from the WAV header, 0 when unknown) and removes it on exit. `sessionId`
  (Claude Code's id; replies from the job, explanations via `sessions/<claude-pid>`, written by the prompt hook)
  makes the bar per session: the mod draws it only where `$.session.id()` matches, a dimmed one-liner elsewhere,
  and the whole bar everywhere when the field is absent (older plugins).
  The mod parses it in `hooks/voiceBar.ts` and treats a file past its piece's end + 15 s as
  dead; change both sides together.

## Rejected API key (401)

The first 401 writes `~/.cache/devscope/auth-rejected` (`_ds_auth_rejected` in `_helpers.sh`: URL, a hash of
URL + key, never the key; mode 600). While it matches the current key and is younger than
`DEVSCOPE_AUTH_BACKOFF_SEC` (600), `_ds_auth_paused` holds back every background call: `send-event.sh` queues
instead of sending, `drain-queue.sh` does not run (and on a 401 keeps the queue rather than deleting), `_ds_api`
returns 1, the hard-mode nudge check is skipped. After the backoff one call probes. Any 2xx removes the marker; a
different key or URL makes it stale, so `/devscope:setup` lifts the pause at once. `auth-notice.sh` prints the
user-only `systemMessage`. User commands (`_ds_api_get`/`_ds_api_post`) are not paused: they show the 401.
Why: a bad key otherwise failed on every hook, unseen, until the server's brute-force protection banned the IP.
Tests: `tests/auth/run.sh`.

## First use of a model

`model-first-use.sh` runs synchronously (no `async`, `timeout: 5`) beside the async
`session-start.sh` and `model-switch.sh`, because Claude Code ignores async output and
this one must reach Claude as `additionalContext` (both events accept it). It keeps
`~/.cache/devscope/models-seen` (ids lowercased, `[1m]`-style suffix dropped); with no
file it seeds the model in use, or on a switch the model switched from, so existing
users are not asked about the model they already run. On a new model it prints the
`systemMessage` + `additionalContext` and sends `model.first_use` (`{model, trigger:
session_start|model_switch, previousModel?}`) from a detached subshell with every
stream closed, so a slow backend never delays the session. That also means smoke cannot
see a delivery failure for it; the backend contract test covers the schema.
`DEVSCOPE_HINTS=off` silences the message only. Tests: `tests/models/run.sh`.

## Token usage

`response.complete` and `session.end` carry two usage fields:

- `usageSnapshot` (0.23.0+): exact cumulative totals per model for the transcript and its
  `<session>/subagents/*.jsonl`, from `scripts/token_usage.py`. Each API call is logged once
  per content block, so calls are deduplicated by `message.id` (last line wins); entries from
  another `sessionId` and `<synthetic>` messages are skipped. Parsing is incremental, with byte
  offsets cached in `~/.cache/devscope/usage/<transcript>.json`. Tests: `tests/usage/run.sh`.
- `tokenUsage`: the LAST API call's usage only (`_ds_extract_token_usage`). Not a running
  total. Still sent because older servers read it and the server's estimator uses it as the
  per-turn context size.

## Command timing

Bash `tool.complete` / `tool.fail` carry `toolUseId`, `commandSignature` and, for a backgrounded
command, `backgroundTaskId` + `runInBackground` (0.38.0+; the server's `command_runs`).
`duration` is Claude Code's `duration_ms` when it sends one (2.1.318+), else the start time
`tool-use.sh` wrote under `~/.cache/devscope/timings/<tool_use_id>`.

- **Signature** (`_ds_command_signature`, jq, bounded passes only since it runs on every Bash
  call). Quoted spans and heredoc bodies are removed first, so nothing quoted can become a
  program or word. Then the first segment of the chain that is not set-up (`cd`, `export`,
  `echo`, `mkdir`, ...), without `VAR=val` and wrappers (`sudo`, `env`, `time`, `timeout`,
  `nice`, `nohup`) with their options and option values; the program's basename. Only programs
  in `multi` (those that take subcommands: `git`, `docker`, `bun`, `npm`, `gh`, `make`, ...)
  keep words after it, matching `^[a-z][a-z0-9_:-]{0,23}$` up to the first that does not: two
  words, three only when the second names a group (`run`, `compose`, `pr`, `stash`, ...),
  because a third word is usually an argument (`git checkout <branch>`). Everything else is the
  program alone (`cat <file>` is `cat`). Private: program only. The backend's `cleanSignature`
  enforces the same `multi` list: change both.
- **Background commands**: PostToolUse fires when a command is backgrounded, and no hook fires
  when it settles. `tool-complete.sh` touches `~/.cache/devscope/bg/<session>.active`;
  `_ds_report_bg_commands` (Stop, and SessionEnd with `final`, before `session.end` because
  send-event.sh maps the session through the state file SessionEnd removes) runs
  `bg_commands.py scan` for marked sessions only, in batches of at most 200 (up to 5). It reads
  the transcript from a byte offset (`bg/<transcript>.offset`, read and written under
  `flock` on `.offset.lock`, so a concurrent Stop and SessionEnd never report twice; `final`
  drops only the marker, and offsets go 7 days after their marker) for
  `queue-operation` `enqueue` entries whose `<task-notification>`
  summary starts with `Background command` (agents and monitors notify too) and sends
  `{commands: [{toolUseId, taskId, status, exitCode?, finishedAt}]}` (exit code from the last
  `exit code N` in the summary: the description comes first) as
  `command.background_complete`. Never the summary (it holds the description) or the output path.
  Subagent transcripts hold no queue operations.
- Tests: `tests/commands/run.sh`.

## Making Changes

1. Edit scripts in `scripts/`
2. Test locally: `claude --plugin-dir .`
3. Bump version in both `.claude-plugin/plugin.json` and `.claude-plugin/marketplace.json`
4. Push to main

**Important — two version bumps required:** When releasing, bump the version in both:
- `.claude-plugin/plugin.json` (`"version"` field)
- `.claude-plugin/marketplace.json` (`plugins[0].version` field)

Both must match. Without bumping both, `claude plugin update devscope` won't pick up new code.
