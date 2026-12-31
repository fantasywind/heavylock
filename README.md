# HeavyLock

**A machine-wide queue for heavy commands on macOS, with a menu bar monitor and Claude Code integration.**

[繁體中文](README.zh-TW.md)

When several terminals or AI coding agents run builds, tests and typechecks at the same time, the machine stalls: everything gets slower, and sometimes the whole Mac freezes. HeavyLock puts those commands through one gate. A command starts as soon as there is room and otherwise waits its turn, then runs unchanged.

```bash
heavy pnpm test          # starts now, or when the machine has room
heavy npx tsc --noEmit
heavy bash -c 'cd apps/web && pnpm build'
```

<p align="center"><img src="docs/images/panel.png" width="440" alt="Menu bar panel"> <img src="docs/images/detail.png" width="460" alt="Per-job CPU and memory"></p>
<p align="center"><img src="docs/images/usage.png" width="460" alt="Hover a project in the 24-hour usage for its timeline and top commands"></p>

- **`heavy`**: the gate itself, a single bash script with no dependencies. It works on its own.
- **HeavyLock.app**: a menu bar monitor. It shows running and queued jobs, CPU and memory history per job, and which projects used the most. It also has the settings window.
- **Claude Code integration**: five levels, from "tell Claude about it" to "refuse unwrapped heavy commands". You pick one, see [below](#claude-code-integration). [Machine-wide shims](#machine-wide-shims) cover other tools and agents too.

macOS 13 or later. MIT licensed.

## How the gate decides

`heavy` is first come, first served. Only the head of the queue is evaluated, once a second. It starts when all of these hold:

| Check | Default |
|---|---|
| Fewer than `MAX` jobs are running | half the cores, at most 8 |
| Busy cores + warm-up reservation ≤ cores − `RESERVE_CORES` | reserve 20 % of the cores |
| Available memory ≥ `MIN_FREE_PCT` and no memory pressure | 25 % |

- **Warm-up reservation**: a job admitted less than `WARM_SECS` (10 s) ago has not shown its real CPU load yet. Each such job counts as `WARM_CORES` (2) busy cores. A burst of jobs therefore starts back to back while there is room, but cannot all start in the same second and overload the machine.
- **Guaranteed start**: when fewer than `MIN` (1) jobs are running, the next one always starts. A job that has run longer than `STUCK_SECS` (2 h, sleep time excluded) is *stuck* and no longer counts towards `MIN`, so a hung job cannot hold the guaranteed slot and stall the queue. It still counts towards `MAX` and CPU.
- **Stuck jobs**: once a job passes `STUCK_SECS`, heavy notifies you once (macOS notification titled HeavyLock, plus a `stuck` line in `heavy.log`) with the pid, command, directory, run time and a ready-to-run `kill -TERM <pid>`. heavy never terminates a job by itself; stopping it is your call.
- **Nesting**: `heavy` inside `heavy` runs immediately.
- **Exit status, signals and stdin**: they pass through, so Ctrl-C and CI exit codes behave as usual.

Every start, end and hook decision is logged to `~/.local/state/heavylock/heavy.log`.

## Install

Pick one of the three. Each gives you the `heavy` command and the menu bar app.

### Homebrew (recommended; signed and notarized)

```bash
brew tap fantasywind/heavylock https://github.com/fantasywind/heavylock
brew trust fantasywind/heavylock     # recent Homebrew versions require trusting third-party taps
brew install --cask heavylock
```

`heavy` and `heavyd` are linked into Homebrew's `bin`; `heavyd` itself lives in `HeavyLock.app/Contents/MacOS`. Run `heavy daemon install` to keep it running as a launchd agent (`io.github.fantasywind.heavylock.heavyd`, socket `~/.local/state/heavylock/heavyd.sock`); while it runs the app only shows its status. The app updates itself through Sparkle, or with `brew upgrade`.

### Download

Get `HeavyLock-<version>.zip` from [Releases](https://github.com/fantasywind/heavylock/releases) and move HeavyLock.app to Applications. Open it and use **Settings → Command line → Install** to link `heavy` into `~/.local/bin`. For the command alone, use `heavy-<version>.tar.gz`.

### From source

```bash
git clone https://github.com/fantasywind/heavylock && cd heavylock
./install.sh              # heavy + HeavyLock.app (needs Xcode Command Line Tools)
./install.sh --cli-only   # just heavy
```

`heavy` goes to `~/.local/bin` and the app to `~/Applications`. Update with `git pull && ./install.sh`.

### After installing

Open HeavyLock. The first launch shows a setup window: pick the Claude Code integration level (see [the next section](#claude-code-integration)) and turn on "Open at login". If you don't use Claude Code, pick L0.

### Uninstall

- **Homebrew**: `brew uninstall --cask heavylock`. Add `--zap` to also remove the config and history.
- **Other installs**: run `./uninstall.sh` in the repo. It removes the app, the login item, `heavy`, any shims, the CLAUDE.md block and the plugin. Config and history are kept unless you add `--purge`.

## Claude Code integration

Agents run the most heavy commands in parallel, and they are the ones who forget to wrap them. The integration has five levels. The default is L1.

### 1. Pick a level

| Level             | When Claude forgets `heavy`                                   | Cost                                   |
|-------------------|---------------------------------------------------------------|----------------------------------------|
| **L0 Off**        | Nothing happens                                               | none                                   |
| **L1 Guide**      | Claude is told up front; it usually wraps, sometimes forgets  | none                                   |
| **L2 Nudge**      | The command runs as is; afterwards Claude is reminded         | that one run skips the gate            |
| **L3 Auto-wrap**  | The command is rewritten to `heavy …` before it runs          | only in bypass-permissions sessions    |
| **L4 Enforce**    | The command is refused with the fix; Claude reruns it         | one extra round trip                   |

- Not sure? Use **L1**.
- Want a reminder when something slips through, without ever blocking a command? **L2**.
- Want every heavy command queued? Use **L4**. If you always run sessions with `--dangerously-skip-permissions`, **L3** is smoother.
- L2–L4 add a check of about 15 ms around each Bash command. L0 and L1 add nothing.

> **Why L3 only works with bypass permissions**: Claude Code lets a hook rewrite a command only if the hook also approves it, and approving skips the permission prompt. HeavyLock never grants permissions you didn't give, so it only rewrites in sessions that would not have prompted anyway. Other sessions get the L4 behaviour.

### 2. Set it up

| Level | CLAUDE.md block | Claude Code plugin |
|-------|-----------------|--------------------|
| L0    | not needed      | not needed         |
| L1    | needed          | optional           |
| L2–L4 | recommended     | **required**       |

- **The CLAUDE.md block** is a short, marked section in `~/.claude/CLAUDE.md` that tells Claude what to wrap and what not to. Every session reads it, and it can be removed cleanly.
- **The plugin** provides the hooks L2–L4 need. It also carries the same guidance as a skill, plus `/heavylock:mode`, `/heavylock:status` and `/heavylock:setup`. At L0 and L1 its hooks exit immediately, so keeping it installed costs nothing.

**Option A: the settings window** (works with every install method)

1. Click HeavyLock in the menu bar → **Settings…**.
2. Pick a level. Below it, the window lists what that level needs, each marked *Required*, *Recommended*, *Optional* or *Not needed*.
3. Click **Add** or **Install** as marked. A missing required piece gets a highlighted button. The last line tells you whether the level is ready.

<p align="center"><img src="docs/images/settings.png" width="520" alt="Settings"></p>

**Option B: the terminal**

```bash
heavy mode nudge     # the level: off | guide | nudge | wrap | enforce

# the plugin (required for L2–L4); or type /plugin inside Claude Code
claude plugin marketplace add fantasywind/heavylock
claude plugin install heavylock@heavylock
```

From the terminal, the CLAUDE.md block can only be added with `./install.sh --claude-md` from a source checkout. With other installs, use the settings window. A source install can also do everything at once: `./install.sh --mode nudge --plugin --claude-md`.

To change the level later, use `heavy mode <level>`, `/heavylock:mode <level>` or the settings window. The change applies to the next command, with no restart.

**Other agents** (Codex, Cursor and so on): paste [`share/claude-md-block.md`](share/claude-md-block.md) into their instruction file (for example `AGENTS.md`), or use the machine-wide shims below.

## Machine-wide shims

This is a separate approach that works alongside any level. Instead of going through Claude Code, it intercepts `pnpm`, `jest`, `tsc` and other tools on your `PATH`, so people, scripts and every agent are covered. Light invocations (`pnpm dev`) run the real tool directly. Heavy ones (`pnpm test`) go through the gate.

```bash
heavy shim install                    # npm npx pnpm yarn bun jest vitest tsc eslint playwright make cargo go gradle mvn xcodebuild
heavy shim install pnpm vitest        # or pick tools
export PATH="$HOME/.local/share/heavylock/shims:$PATH"   # add to ~/.zshrc, before other PATH entries
heavy shim uninstall
```

Shims have the widest reach and therefore the most room for a wrong guess. Check your usual commands with `heavy classify` before you turn them on.

## What counts as heavy

The hooks and shims classify the command line:
- **Heavy**: test, build, typecheck/`tsc`, lint, e2e, vitest, jest, playwright, cypress, pytest, `cargo build/test`, `go build/test`, `xcodebuild`, gradle, mvn, make, bazel, and `npm/pnpm/yarn/bun install`.
- **Never heavy**: dev servers, watchers, `storybook`, commands already prefixed with `heavy`, and commands Claude starts in the background.

Check a command with `heavy classify "<command>"`. You can extend the rules in `~/.config/heavylock/rules`:

```
include (^|[[:space:]])python3[[:space:]]+-m[[:space:]]+pytest
exclude pnpm[[:space:]]+test:smoke
```

(These are extended regular expressions, matched against the whole command line. `exclude` wins over `include`.)

## Configuration

`~/.config/heavylock/config` holds one `KEY=VALUE` per line. A `HEAVY_<KEY>` environment variable overrides the file. `heavy config` prints the effective values.

Queued jobs pick up a changed file within `POLL` seconds (`MIN`, `MAX`, `RESERVE_CORES`, `MIN_FREE_PCT`, `WARM_SECS`, `WARM_CORES`, `POLL`, `STUCK_SECS`, `NOTIFY`):

- Raising `MAX` lets the head of the queue start, subject to the other admission rules. Lowering it never touches a running job; queued jobs wait until fewer than the new `MAX` are running.
- A file that is missing, empty, unreadable or without any `KEY=VALUE` line changes nothing. A setting with an unusable value (`MAX=0`, `MAX=abc`) keeps its last usable value, or the default for a job that starts then. Deleting just one line returns that setting to its default.
- A job's own `HEAVY_<KEY>` variables still win.
- Order is first come, first served and only the head decides, by its own settings. A job still waiting under heavy 0.7.0 or earlier keeps the values it started with: after lowering `MAX` it can still start up to the old limit, and after raising it, it holds the queue until the old limit has room. `heavy cancel <pid>` and running the command again moves it to the new settings.

| Key | Default | Meaning |
|---|---|---|
| `MAX` | cores / 2, 2–8 | most jobs at once |
| `MIN` | 1 | jobs that always start, even under load |
| `RESERVE_CORES` | 20 % of cores | cores kept free for everything else |
| `MIN_FREE_PCT` | 25 | minimum available memory (%) |
| `WARM_SECS` / `WARM_CORES` | 10 / 2 | warm-up reservation per newly started job |
| `POLL` | 1 | seconds between checks while waiting |
| `STUCK_SECS` | 7200 | a job running longer is reported once and stops counting towards `MIN`; 0 turns it off |
| `AGENT_MODE` | guide | Claude Code integration level |
| `HOME` | `~/.local/state/heavylock` | state directory (queue, holders, log, history) |
| `RULES` | `~/.config/heavylock/rules` | extra classification rules |
| `SHIM_DIR` | `~/.local/share/heavylock/shims` | where `heavy shim` puts its links |

`heavy status` lists running and queued jobs. While jobs are queued it adds a line with the reason, for example `waiting: memory pressure (level 2), swap 8.5/9.2 GB`. With `--json`, `blocked_by` lists the reasons as stable codes: `max-jobs`, `cpu`, `low-memory`, `memory-pressure` (empty when nothing is blocked). A running job past `STUCK_SECS` is marked `stuck: over 2h00m, not counted towards MIN; stop it with: kill -TERM <pid>`; with `--json` every running job has `"stuck":true|false` and the top level has `stuck_secs`.

`heavy status --json` also reports `cwd`, `cpu` (percent) and `rss` (KB, the job's whole process tree) per running job. More machine-readable and control commands:

- `heavy usage --json [--pid <pid>]`: `cpu` and `rss` of each running job (or one pid).
- `heavy events --json [--limit <n>]`: the last n log entries (default 100) as a JSON array.
- `heavy stats --json --range now|1h|24h|7d|30d`, `heavy history --json [options]`, `heavy show --json <key>`: what ran, for whom, how long it waited and what it used. They need `heavyd` 0.4.0 or later and answer errors as JSON too; examples of every answer are in `app/Tests/Fixtures/cli/`. `--bucket <seconds>` narrows the series and the lanes of one range: `5` for `1h`, `60` for `24h`, `600` for `7d`; no other value is accepted, and without it the answer is as before. Samples are about 5 seconds apart, so some 5-second buckets are `null` while the sampler runs. To run a program that is itself called `stats`, `history` or `show`, use `heavy -- stats`. `30d` comes in one-hour buckets; besides load, memory and queue the series include `swap_used` and `disk_free` (bytes) and `thermal_max` (0–3), and while `heavyd` samples, `machine.cores_busy` lists each core's busy share and performance level.
  - `history` filters: `--from`/`--to` (jobs that overlap the span), `--started-from`/`--started-to` (jobs that started in it, the end excluded), `--search`, `--project`, `--session`, `--result ok|failed|interrupted|stopped|unknown|running`, `--min-run <seconds>`, `--min-wait <seconds>` and `--kind` (see [Job kinds](#job-kinds); several separated by commas).
  - `heavy history --json --summary --range 24h|7d|30d` counts instead of listing: jobs per hour (`24h`) or calendar day in `buckets` by outcome, their `totals`, the median wait, the core hours and the projects of the range. It takes the filters above, and counts a job in the bucket it started in.
- `heavy config --json`, `heavy config set <KEY> <value>`: read or write the settings above. `env_overrides` in the JSON lists the keys whose value comes from a `HEAVY_<KEY>` variable of the calling process.
- `heavy bump <pid>`: move a queued job to the head of the queue. `heavy cancel <pid>`: drop a queued job and stop its waiting `heavy`.

Other commands: `heavy status [--json]`, `heavy classify "<cmd>"`, `heavy version`.

### Job kinds

Every job object has a `kind`: `test`, `e2e`, `typecheck`, `lint`, `build`, `install`, `script` or `other`. It is decided in this order:

1. a `kind` line of the rules file (`~/.config/heavylock/rules`);
2. what the command says (`pnpm test`, `cargo clippy`, `node_modules/.bin/tsc`);
3. for scripts and other commands that do not say: the programs the sampler saw running under the job, by CPU time (a script that starts `jest` is a test run). Only the kind is recorded, never the arguments of those programs;
4. a guess from the file name (`run-tests.sh`);
5. `script` or `other`.

```
kind e2e (^|[[:space:]/])smoke\.sh
kind lint ^check-style
```

Jobs recorded by older versions are classified from their command when read; the history is not rewritten.

`heavy stats` for a range adds:

- `kinds` and `projects_kinds`: jobs, seconds run, core hours and failures per kind, overall and per project (the 20 busiest; the rest share the entry whose `name` is `null`).
- `segments` in each of `lanes` and `lanes_other`: stretches of work in time order that do not overlap, each with the `kind` that used most CPU, the number of `jobs` and `failed` ones, their composition in `kinds` and up to two job `keys`. Jobs that run at the same time share a segment. The slots are `segment_seconds` long (30 s for `1h`, 10 min for `24h`, 1 h for `7d`, 4 h for `30d`), whatever `--bucket` says.
- `segment_jobs`: what a hover card needs of the jobs those keys name.

### Stopping, snoozing and restarting

`<key>` is the `key` of a job in `heavy status --json` (`<pid>-<start epoch>`, or `queue-<pid>-<epoch>` for a queued one). Only your own account's jobs can be acted on.

- `heavy stop <key> [--force] [--json]`: sends SIGTERM to the job and waits up to 10 s. `--force` then sends SIGKILL to what is left; without it nothing is ever killed. As long as any process of a stopped job lives, its `heavy` stays too, so the job keeps its slot and `--force` still finds it. Before signalling, heavy checks that the pid is still a `heavy` process that is no younger than the job, so a reused pid is not touched. When `heavy` leads its process group (a command typed in a shell), the whole group is signalled; otherwise `heavy` and every process below it, so that the script or agent that called it survives. The caller gets a non-zero exit status (143, or 137 if `heavy` itself had to be killed), and the job shows as `stopped` in `heavy history` (`--result stopped`) and `heavy show`. A queued job is cancelled, as by `heavy cancel`.
- `heavy snooze <key> [--for 1h] [--json]`: no stuck notification for this running job until the time is over (`s`, `m`, `h` or `d`, default `1h`, at most `30d`) or the job ends. A job still stuck then is reported again. `heavy status --json` has `snoozedUntil` (epoch seconds, or `null`) per running job; `stuck` and the gate's counting are unchanged.
- `heavy daemon restart [--json]`: restarts the installed `heavyd` without rewriting its LaunchAgent. Jobs are not affected.

With `--json`, success is one of

```json
{"schema":1,"key":"4101-1797999000","result":"stopped","pid":4101,"queued":false,"forced":false}
{"schema":1,"key":"4101-1797999000","result":"snoozed","pid":4101,"snoozedUntil":1798002600}
{"schema":1,"result":"restarted","label":"io.github.fantasywind.heavylock.heavyd"}
```

and a failure carries `result` and a stable error code:

```json
{"schema":1,"key":"4101-1797999000","result":"still-running","pid":4101,"queued":false,"forced":false,"remaining":[4101,4102],"error":{"code":"STILL_RUNNING","message":"…"}}
```

| Code | `result` | Exit | Meaning |
|---|---|---|---|
| `NOT_FOUND` | `not-found` | 1 | no running or queued job with this key |
| `NOT_A_HEAVY_JOB` | `not-a-heavy-job` | 1 | the pid is not (or no longer) that `heavy` job; nothing was signalled |
| `STILL_RUNNING` | `still-running` | 1 | processes listed in `remaining` did not end |
| `NOT_RUNNING` | `not-running` | 1 | `snooze` of a queued job |
| `USAGE` | `usage` | 2 | wrong arguments of `stop` or `snooze` |
| `TEST_GUARD` | `refused` / `failed` | 2 | `HEAVY_TEST` is set and the real state directory or `launchctl` would be used |
| `DAEMON_NOT_INSTALLED` | `failed` | 1 | `daemon restart` without an installed LaunchAgent |
| `DAEMON_RESTART_FAILED` | `failed` | 1 | `launchctl bootstrap` kept failing |
| `LAUNCHCTL_UNAVAILABLE` | `failed` | 2 | `HEAVY_LAUNCHCTL` is not an executable |

## The menu bar app

- **Icon**: one cell per allowed concurrent job.
  - filled: running
  - outlined: queued
  - dot: free, and a new job would start right now
  - dash: free, but CPU or memory is holding new jobs back

  It turns orange when a job has waited over a minute and red after ten.
- **Panel**: a status line saying why something waits (when memory is the reason it also names the largest process, e.g. `Memory pressure · fseventsd 11.6 GB`), 30-minute machine charts, last-hour statistics, every running and queued job, and 24-hour usage per project. Usage shows core-hours, runs, average wait, and *missed* (heavy commands an agent ran outside the gate, from the L2/L4 hooks). Hover a project for a 24-hour timeline of its jobs (queue time, failures) over faint bars of the project's average cores per 15 minutes, and its most frequent commands. Nothing moves on its own while the panel is open. Rows keep their place and only the numbers update.
- **Detail**: hover a job to see its CPU and memory over its whole run.
- **Cost**: it samples once a second through system APIs (no `ps` spawning). That uses about 1.5 % of one core, 0.1 % of a 16-core machine. History is kept in SQLite: per-job and machine samples 7 days, hourly machine totals, jobs and events 90 days.

## Privacy

Everything stays on your Mac. The log and history contain working directories and command lines and, for jobs started from Claude Code, the session's id and name. Job records, events and hourly machine totals are kept 90 days, samples 7 days; the state directory is mode 700 (a wider one of yours is narrowed), and the log and database are readable by your user only. There is no telemetry and nothing is uploaded.

Likely secrets are replaced by `•••` before a command is stored, and again when it is shown. The command that runs is never changed. What is recognised:

- **By name**: values of options (`--token`, `--api-key`, `--signing-key`, `--pass`, `-password`, `-storepass`), variables (`TOKEN=`, `KEY=`, `PASS=`), headers (`Authorization:`, `Cookie:`, `X-Auth-Key:`, `apikey:`), `password: …`, URL parameters and JSON string fields whose name says token, password, secret, key, cookie or authorization. `PWD=/path` and `--pwd ./path` are left as they are, as are options and JSON fields such as `--cache-key`, `--sort-key`, `--public-key` or `--two-pass`; a variable gets no such exception.
- **By tool**: `curl -u` / `--user` / `--proxy-user` / `-b name=value`, `mysql -p…`, `sshpass -p`, `redis-cli -a`, `-passin pass:…`, `aws configure set` and `npm config set` of a secret and `vault login` (every positional argument after those, since a flag's value looks the same).
- **By shape**: user and password in URLs, Slack webhook URLs, private key blocks, and tokens starting `ghp_`, `github_pat_`, `sk-`, `sk_live_`, `sk_test_`, `whsec_`, `xox…-`, `AKIA`, `AIza`, `ya29.`, `SG.`, `npm_`, `glpat-`, `dop_v1_`, `hf_`, `hvs.`, `hvb.`, `hvr.` or `eyJ`.

**Redaction is best effort: common forms are hidden, not every way of writing a secret. Do not put passwords on the command line.** A secret with no telling name and no known format stays visible, such as a positional argument or a short option of a tool not listed above. When the quoting of a command is no longer known (lines of earlier versions, hook lines, `bash -c` scripts), a value with blanks can be hidden only in part, or more than the value is hidden. It can also hide things that are not secret. The running process's arguments remain visible to `ps`, and lines written by earlier versions stay in the log and database as typed until they expire. Pass secrets through the environment or a file rather than on the command line.

Network access happens in two cases only: Sparkle's update check (release builds; can be turned off in Settings), and the `claude plugin` commands when you choose to install the plugin.

## Development

```bash
tests/run.sh                        # gate, classifier, hooks, shims (plain bash, no dependencies)
scripts/build-app.sh                # dist/HeavyLock.app (ad-hoc signed)
dist/HeavyLock.app/Contents/MacOS/HeavyLock --snapshot /tmp/shots --demo   # render the panels to PNG
```

- **Layout**:
  - `bin/heavy`: the gate, hooks and shims
  - `app/`: SwiftPM, AppKit + SwiftUI, Sparkle
  - `plugin/`: the Claude Code plugin; `.claude-plugin/marketplace.json` makes this repo its marketplace
  - `share/claude-md-block.md`: the CLAUDE.md text
  - `Casks/`: the Homebrew cask
- **Releases**: pushing a tag `vX.Y.Z` that matches `HEAVY_VERSION` in `bin/heavy` builds a universal app. The app is signed with Developer ID, notarized and stapled. The release also publishes the zip, the CLI tarball, the Sparkle appcast and checksums, and bumps the cask. The required secrets are listed at the top of [`.github/workflows/release.yml`](.github/workflows/release.yml).

## License

MIT, see [LICENSE](LICENSE).
