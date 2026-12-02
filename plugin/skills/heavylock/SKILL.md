---
name: heavylock
description: Run heavy shell commands (typecheck, lint, test, build, e2e, package installs) through the machine-wide `heavy` gate so parallel sessions don't overload the machine. Use before running any build, test, tsc, lint, e2e, playwright, xcodebuild, cargo, go test, gradle, make, or npm/pnpm/yarn install command, and when a hook says a command should go through heavy.
---

# Heavy commands go through `heavy`

This machine runs several agent sessions at once. `heavy` is a first-come, first-served gate: it starts a command as soon as the machine has room (CPU, memory, a concurrency limit) and otherwise waits, then runs the command unchanged and returns its exit code.

## Wrap

Prefix the command:

```bash
heavy pnpm test
heavy npx tsc --noEmit
heavy pnpm install
```

For compound commands wrap the whole thing in a shell:

```bash
heavy bash -c 'cd apps/web && pnpm build'
```

Wrap: typecheck, lint, unit / integration / e2e tests, builds, package installs, anything else that keeps several cores busy for more than a few seconds, and long-running scripts that keep one core busy for minutes (a data build, a long single-threaded test suite).

## Don't wrap

- Dev servers, watchers, `storybook`, `--watch`: they would hold a slot indefinitely.
- Quick commands (`git`, `ls`, `cat`, a script that finishes in seconds) and scripts that mostly wait on the network or disk: they don't need a slot and would only wait.
- Commands already inside `heavy` (nesting is detected and runs immediately, so double-wrapping is harmless but pointless).

## When it waits

Waiting is normal: it means other sessions are using the machine. Don't kill and retry, and don't work around it by running the command unwrapped. `heavy status` shows what is running and queued.
