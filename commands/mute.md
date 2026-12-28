---
allowed-tools: Bash(bash:*)
description: Mute all DevScope sound for a while (announcements, auto voice, explanations, chimes); `off` unmutes
argument-hint: "[30m|1h|1h30m|2h|off|status]"
---

## Your task

Arguments: `$ARGUMENTS`

Run this, with the user's arguments as given (no arguments mutes for 1 hour):

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/voice/cli.sh" mute $ARGUMENTS
```

Show the output to the user in one or two short lines. Do not run anything else.
