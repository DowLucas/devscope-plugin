---
allowed-tools: Bash(bash:*)
description: Chime when this session needs you or finishes, with a different sound for each (permission, question, finished, failed)
argument-hint: "[on|off|default on|off|list|test [name]|volume 0.5|permission|question|finished|failed <sound|off|default>]"
---

## Your task

Arguments: `$ARGUMENTS`

Run this, with the user's arguments as given (no arguments turns chimes on or off for this session):

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/voice/cli.sh" chime $ARGUMENTS
```

If the arguments are plain words rather than one of the forms in the hint, translate them first. For example, "use the bell when you're done" is `finished bell`, "no sound for permissions" is `permission off`, "quieter" is a lower `volume` than `list` shows, and "for all sessions" is `default on`. A request that covers several kinds is one command per kind.

Show the output to the user in a few short lines. Do not run anything else.
