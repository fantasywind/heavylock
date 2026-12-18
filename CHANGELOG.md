# Changelog

## 0.3.2 — 2026-12-19

### Added

- The release zip and the Homebrew cask now include `heavyd`, signed with Developer ID and notarized with the app (`HeavyLock.app/Contents/MacOS/heavyd`). The cask also links it into Homebrew's `bin`.

### Fixed

- `heavy daemon install` finds `heavyd` after a cask install, including when `heavy` is reached through a relative symlink.
- Packaging fails when `heavyd` is missing from the app bundle or the zip.

## 0.3.1 — 2026-12-17

### Added

- `STUCK_SECS` (default 7200, 0 = off): a running job older than this no longer counts towards the `MIN` guaranteed slot, so a hung job cannot stall the queue. It still counts towards `MAX` and CPU.
- A job past `STUCK_SECS` is reported once: a macOS notification titled HeavyLock (muted by `NOTIFY=0`) and a `stuck` line in `heavy.log`, with pid, command, directory, run time and a `kill -TERM <pid>` to stop it. heavy never terminates a job itself. Run time excludes sleep and clock jumps (awake time is accumulated from observations; after a wake counting restarts, so a report is late rather than false). The text also gives `kill -KILL <child pid>` for a job that ignores TERM, and is sent only if the pid is still a heavy process.
- `heavy status` marks stuck jobs; `heavy status --json` adds `stuck` per running job and `stuck_secs`; `heavy config` lists `STUCK_SECS`.
- heavyd: running jobs past the limit carry the `stuck` badge in the IPC status, and `STUCK_SECS` is readable and settable through `config.get` / `config.set`.
