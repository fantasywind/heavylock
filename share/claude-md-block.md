<!-- heavylock:begin (managed by HeavyLock; change it from HeavyLock settings or uninstall.sh) -->
## Heavy commands
Run typecheck, lint, test, build, e2e and package installs through the machine-wide gate: `heavy <command>` (for example `heavy pnpm test`, or `heavy bash -c 'cd app && pnpm build'` for compound commands). It waits until the machine has room, then runs the command unchanged and returns its exit code. Do not wrap dev servers, watchers or quick commands: they would hold a slot without using it. A long-running script that keeps a core busy (a data build, a long single-threaded test run) is heavy too. Nested calls are fine.
<!-- heavylock:end -->
