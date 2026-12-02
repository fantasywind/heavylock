---
description: Show or change how strongly Claude Code is steered to use heavy (off, guide, nudge, wrap, enforce)
argument-hint: "[off|guide|nudge|wrap|enforce]"
allowed-tools: Bash(heavy mode:*)
---

Run `heavy mode $ARGUMENTS` and report the result in one line.

If no argument was given, also list the levels:
- off (L0): nothing; heavy is used by hand
- guide (L1): instructions only (this plugin's skill and/or the CLAUDE.md block); no hooks act
- nudge (L2): after a heavy command ran outside the gate, Claude is reminded to wrap next time; never blocks
- wrap (L3): heavy commands are rewritten to go through the gate, only in bypass-permissions sessions (rewriting skips the permission prompt); elsewhere behaves like enforce
- enforce (L4): heavy commands outside the gate are refused with the exact command to re-run

The change applies to the next command; no restart is needed.
