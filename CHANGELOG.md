# Changelog

## Unreleased

### Added

- `STUCK_SECS` (default 7200, 0 = off): a running job older than this no longer counts towards the `MIN` guaranteed slot, so a hung job cannot stall the queue. It still counts towards `MAX` and CPU.
- A job past `STUCK_SECS` is reported once: a macOS notification titled HeavyLock (muted by `NOTIFY=0`) and a `stuck` line in `heavy.log`, with pid, command, directory, run time and a `kill -TERM <pid>` to stop it. heavy never terminates a job itself.
- `heavy status` marks stuck jobs; `heavy status --json` adds `stuck` per running job and `stuck_secs`; `heavy config` lists `STUCK_SECS`.
- heavyd: running jobs past the limit carry the `stuck` badge in the IPC status, and `STUCK_SECS` is readable and settable through `config.get` / `config.set`.
