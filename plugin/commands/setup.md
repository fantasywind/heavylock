---
description: Check the HeavyLock installation and explain how to finish it
allowed-tools: Bash(heavy version:*), Bash(heavy config:*), Bash(command -v heavy:*)
---

1. Run `command -v heavy` and `heavy version`. If heavy is missing, tell the user to install HeavyLock (`brew tap fantasywind/heavylock https://github.com/fantasywind/heavylock && brew trust fantasywind/heavylock && brew install --cask heavylock`, or `./install.sh` from a clone of https://github.com/fantasywind/heavylock) and stop.
2. Run `heavy config` and report the integration level (AGENT_MODE) and the admission limits.
3. Explain that the level can be changed with `/heavylock:mode <level>` or in HeavyLock's settings window, and that the README compares the levels.

Do not edit any configuration file yourself.
