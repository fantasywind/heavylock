# Changelog

## 0.7.1 — 2026-12-31

### Added

- `heavy config --json` lists in `env_overrides` the settings that come from `HEAVY_<KEY>` variables.

### Changed

- Queued jobs apply a changed config file, so `heavy config set MAX <n>` also reaches jobs that are already waiting. Running jobs are not touched. Jobs still waiting under an earlier version keep the values they started with.

### Fixed

- An unusable value in the config file (`MAX=0`, `MAX=abc`, `POLL=abc`) no longer stalls or breaks the queue; the default or the last usable value applies.

## 0.7.0 — 2026-12-29

### Added

- Job kinds (`test`, `e2e`, `typecheck`, `lint`, `build`, `install`, `script`, `other`): `kind` on every job, `heavy history --kind`, and `kind <kind> <regex>` lines in the rules file. The sampler looks at what scripts start; only the kind is recorded (new column `tasks.kind_cpu`, older versions ignore it). Run `heavy daemon restart` after updating.
- `heavy stats` ranges add `kinds`, `projects_kinds`, per-lane `segments`, `segment_seconds` and `segment_jobs`.

## 0.6.2 — 2026-12-27

### Fixed

- `heavyd` and the menu bar app no longer end when a program that asked them something hangs up before reading the answer.
- `heavy status | head` and other reports end quietly instead of printing write errors. Gated commands behave as before.

## 0.6.1 — 2026-12-27

Includes everything of 0.6.0, which was not released.

### Added

- `heavy stop <key> [--force]`, `heavy snooze <key> [--for 1h]` and `heavy daemon restart`, each with `--json` and stable error codes (see README). Stopped jobs show as `stopped` in `history` and `show`; `status --json` adds `snoozedUntil`.
- `heavy stats --bucket <seconds>`: narrower buckets for one range (`5` for `1h`, `60` for `24h`, `600` for `7d`). Without it the answer is unchanged.
- `heavy history --json --summary --range 24h|7d|30d`: jobs per hour or day by outcome, median wait, core hours and projects, without listing the jobs.
- `heavy history` filters `--min-wait`, `--started-from` and `--started-to`.

### Fixed

- CPU time of jobs (`core_hours`, `cpu_jobs`) was about 10% too low: most samples were 6 seconds apart and counted as 5. Run `heavy daemon restart` after updating; history recorded earlier is not corrected.
- `heavy daemon install` over a running `heavyd` waits for the old one to end instead of failing with "Bootstrap failed: 5".

## 0.5.0 — 2026-12-26

### Added

- `heavy stats --range 30d`, in one-hour buckets. heavyd (or the app) keeps the machine values of each hour for 90 days in a new table, filled from the samples already there; older versions ignore it.
- `stats` series `swap_used`, `disk_free` and `thermal_max`, top-level `from`, `to` and `bucket_seconds`, and `machine.cores_busy` with each core's busy share and performance level.

### Fixed

- `heavyd` keeps sampling while the machine is overloaded: it ran in the background band, so its heartbeat aged by more than a minute exactly when the load was worth reading. Run `heavy daemon install` once to renew the LaunchAgent.

## 0.4.0 — 2026-12-23

### Added

- `heavy stats`, `heavy history` and `heavy show` (JSON, answered by `heavyd` 0.4.0).
- Jobs record the Claude Code session that started them; `heavy status --json` adds `key`, `session_id` and `session_name`, and lists `cwd`, `cmd` and session of queued jobs.
- heavyd keeps one row per job with its queue time, run time and exit code, and samples memory pressure, swap, free disk space and thermal state.

### Changed

- `stats`, `history` and `show` are now subcommands of `heavy`: run a program of that name with `heavy -- <name>`.
- Job samples are kept 7 days (was 3).
- `heavy.log` and `stats.db` are readable by the owner only. The state directory is mode 700 whether the CLI, the app or heavyd creates it, and an existing wider one of yours is narrowed; the command that runs keeps its umask.

### Security

- Likely secrets are redacted before commands are stored, and in everything that shows them: by the name of an option, variable, header or JSON field, by the flags of `curl`, `mysql`, `sshpass`, `redis-cli`, `vault` and others, and by known token formats. It is best effort and does not cover every way of writing a secret: do not put passwords on the command line. Earlier records stay as written until they expire.

### Fixed

- Commands such as `env CI=1 npx vitest run` are labelled by their tool.
- Job times no longer depend on the time zone of the calling shell: `heavy.log` lines carry `at=<epoch>` (also in `heavy events --json`). A job run with another `TZ` could stop `heavy stats` for 24 hours and 7 days with a crash. Times that were stored wrong are restored from the run time where possible, otherwise the job ends where it was last sampled; lines of earlier versions only have local time, so their jobs can be off by the zone difference.
- Jobs imported by an older version after a downgrade are no longer skipped on the next upgrade.
- A database without its `-wal` and `-shm` files can be queried.
- A fifo among Claude Code's session files can no longer block a job from starting.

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
