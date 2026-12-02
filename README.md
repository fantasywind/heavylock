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

- **`heavy`**: the gate itself, a single bash script with no dependencies. It works on its own.
- **HeavyLock.app**: a menu bar monitor. It shows running and queued jobs, CPU and memory history per job, and which projects used the most. It also has the settings window.
- **Claude Code integration**: five levels, from "tell Claude about it" to "refuse unwrapped heavy commands". You pick one, see [below](#claude-code-integration).

macOS 13 or later. MIT licensed.

## How the gate decides

`heavy` is first come, first served. Only the head of the queue is evaluated, once a second. It starts when all of these hold:

| Check | Default |
|---|---|
| Fewer than `MAX` jobs are running | half the cores, at most 8 |
| Busy cores + warm-up reservation ≤ cores − `RESERVE_CORES` | reserve 20 % of the cores |
| Available memory ≥ `MIN_FREE_PCT` and no memory pressure | 25 % |

- **Warm-up reservation**: a job admitted less than `WARM_SECS` (10 s) ago has not shown its real CPU load yet. Each such job counts as `WARM_CORES` (2) busy cores. A burst of jobs therefore starts back to back while there is room, but cannot all start in the same second and overload the machine.
- **Guaranteed start**: when fewer than `MIN` (1) jobs are running, the next one always starts.
- **Nesting**: `heavy` inside `heavy` runs immediately.
- **Exit status, signals and stdin**: they pass through, so Ctrl-C and CI exit codes behave as usual.

Every start, end and hook decision is logged to `~/.local/state/heavylock/heavy.log`.

## Install

### Homebrew (signed and notarized)

```bash
brew tap fantasywind/heavylock https://github.com/fantasywind/heavylock
brew install --cask heavylock
```

This installs HeavyLock.app and links `heavy` into Homebrew's `bin`. Open HeavyLock once. The setup window lets you pick the Claude Code level and turn on "Open at login". The app updates itself through Sparkle (or with `brew upgrade`).

### Download

Get `HeavyLock-<version>.zip` from [Releases](https://github.com/fantasywind/heavylock/releases) and move HeavyLock.app to Applications. Then use **Settings → Command line → Install** to link `heavy` into `~/.local/bin`. For the command alone, use `heavy-<version>.tar.gz`.

### From source

```bash
git clone https://github.com/fantasywind/heavylock && cd heavylock
./install.sh                      # heavy + HeavyLock.app (needs Xcode Command Line Tools)
./install.sh --cli-only           # just heavy
./install.sh --mode nudge --plugin --claude-md   # choose the integration in one go
```

`install.sh` puts `heavy` in `~/.local/bin` and the app in `~/Applications`. You can run it again to upgrade. Source builds are ad-hoc signed and update with `git pull && ./install.sh`.

### Uninstall

`./uninstall.sh` removes the following:
- the app and the login item
- `heavy`
- any shims
- the CLAUDE.md block
- the Claude Code plugin

Your config and history are kept. Add `--purge` to remove them too. With Homebrew, run `brew uninstall --cask heavylock` (add `--zap` to also remove the config and history).

## Claude Code integration

Agents are the main source of parallel heavy commands. They are also the ones who forget to wrap them. HeavyLock offers five levels and leaves the choice to you. The default is **L1 Guide**.

| Level | `AGENT_MODE` | What happens | Unwrapped heavy commands | Permissions | Cost per command |
|---|---|---|---|---|---|
| **L0 Off** | `off` | Nothing. You use `heavy` yourself. | Not handled | Unchanged | none |
| **L1 Guide** | `guide` | Claude gets instructions: the plugin's skill and/or a managed block in `~/.claude/CLAUDE.md`. | Usually wrapped; can be forgotten | Unchanged | none (no hooks act) |
| **L2 Nudge** | `nudge` | After an unwrapped heavy command finishes, Claude is reminded to wrap the next one. | Run once outside the gate, then corrected | Unchanged | ~15 ms hook, heavy-looking commands only |
| **L3 Auto-wrap** | `wrap` | The command is rewritten to `heavy …` before it runs. | Always gated | See below | ~15 ms hook |
| **L4 Enforce** | `enforce` | The command is refused. The reason includes the exact command to run instead. | Always gated | Unchanged | ~15 ms hook + one extra agent round trip |
| Machine-wide shims | (`heavy shim`) | `pnpm`, `jest`, `tsc` and others resolve to shims that route heavy invocations through the gate. | Always gated, for every caller | Unchanged | one extra exec per call |

How to choose:

- **L1** fits most people. It costs nothing, but an agent may sometimes forget.
- **L2** is the gentlest automatic correction. It never blocks a command and never changes what Claude may run. The heavy command still runs once outside the gate.
- **L3** is the smoothest if you run sessions with `--dangerously-skip-permissions` (bypass permissions). Claude Code only lets a hook rewrite a command when the hook also approves it, and approving skips the permission prompt you would otherwise see. So HeavyLock only rewrites in sessions that would not have prompted anyway. In every other session L3 behaves like L4. It never grants a permission you didn't already give.
- **L4** guarantees nothing heavy slips through without touching permissions. The price is a short refusal-and-retry exchange.
- **Machine-wide shims** also catch people, scripts and other agents (Codex, Cursor and so on), not just Claude Code. They have the widest reach and therefore the most room for a wrong guess. Review the classification rules before you turn them on.

### Setting it up

- **The plugin** contains:
  - the `heavylock` skill (when to wrap, when not to)
  - the hooks that L2–L4 need
  - the commands `/heavylock:mode`, `/heavylock:status` and `/heavylock:setup`

  Install it from inside Claude Code:

  ```
  /plugin marketplace add fantasywind/heavylock
  /plugin install heavylock@heavylock
  ```

  At L0 and L1 the hooks exit immediately, so the plugin is safe to keep installed while you try levels.
- **The CLAUDE.md block** is a short, marked section in `~/.claude/CLAUDE.md`. It is loaded in every session, which makes it the most reliable form of L1. Add or remove it in Settings, or with `install.sh --claude-md`. `uninstall.sh` removes it.
- **Switching levels** works with any of the following. The change applies to the next command, with no restart:
  - `heavy mode nudge`
  - `/heavylock:mode nudge`
  - the settings window
- **Other agents**: add the text of [`share/claude-md-block.md`](share/claude-md-block.md) to their instruction file (for example `AGENTS.md`), or use the machine-wide shims.

<p align="center"><img src="docs/images/settings.png" width="520" alt="Settings"></p>

### What counts as heavy

The hooks and shims classify the command line:
- **Heavy**: test, build, typecheck/`tsc`, lint, e2e, vitest, jest, playwright, cypress, pytest, `cargo build/test`, `go build/test`, `xcodebuild`, gradle, mvn, make, bazel, and `npm/pnpm/yarn/bun install`.
- **Never heavy**: dev servers, watchers, `storybook`, commands already prefixed with `heavy`, and commands Claude starts in the background.

Check a command with `heavy classify "<command>"`. You can extend the rules in `~/.config/heavylock/rules`:

```
include (^|[[:space:]])python3[[:space:]]+-m[[:space:]]+pytest
exclude pnpm[[:space:]]+test:smoke
```

(These are extended regular expressions, matched against the whole command line. `exclude` wins over `include`.)

### Machine-wide shims

```bash
heavy shim install                    # npm npx pnpm yarn bun jest vitest tsc eslint playwright make cargo go gradle mvn xcodebuild
heavy shim install pnpm vitest        # or pick tools
export PATH="$HOME/.local/share/heavylock/shims:$PATH"   # add to ~/.zshrc, before other PATH entries
heavy shim uninstall
```

A shim runs the real tool directly for light invocations (`pnpm dev`) and through the gate for heavy ones (`pnpm test`).

## Configuration

`~/.config/heavylock/config` holds one `KEY=VALUE` per line. A `HEAVY_<KEY>` environment variable overrides the file. `heavy config` prints the effective values.

| Key | Default | Meaning |
|---|---|---|
| `MAX` | cores / 2, 2–8 | most jobs at once |
| `MIN` | 1 | jobs that always start, even under load |
| `RESERVE_CORES` | 20 % of cores | cores kept free for everything else |
| `MIN_FREE_PCT` | 25 | minimum available memory (%) |
| `WARM_SECS` / `WARM_CORES` | 10 / 2 | warm-up reservation per newly started job |
| `POLL` | 1 | seconds between checks while waiting |
| `AGENT_MODE` | guide | Claude Code integration level |
| `HOME` | `~/.local/state/heavylock` | state directory (queue, holders, log, history) |
| `RULES` | `~/.config/heavylock/rules` | extra classification rules |
| `SHIM_DIR` | `~/.local/share/heavylock/shims` | where `heavy shim` puts its links |

Other commands: `heavy status [--json]`, `heavy classify "<cmd>"`, `heavy version`.

## The menu bar app

- **Icon**: one cell per allowed concurrent job.
  - filled: running
  - outlined: queued
  - dot: free, and a new job would start right now
  - dash: free, but CPU or memory is holding new jobs back

  It turns orange when a job has waited over a minute and red after ten.
- **Panel**: a status line saying why something waits, 30-minute machine charts, last-hour statistics, every running and queued job, and 24-hour usage per project. Usage shows core-hours, runs, average wait, and *missed* (heavy commands an agent ran outside the gate, from the L2/L4 hooks). Nothing moves on its own while the panel is open. Rows keep their place and only the numbers update.
- **Detail**: hover a job to see its CPU and memory over its whole run.
- **Cost**: it samples once a second through system APIs (no `ps` spawning). That uses about 1.5 % of one core, 0.1 % of a 16-core machine. History is kept in SQLite: per-job samples 3 days, machine samples 7 days, jobs and events 90 days.

## Privacy

Everything stays on your Mac. The log and history contain working directories and command lines. There is no telemetry. Network access happens in two cases only: Sparkle's update check (release builds; can be turned off in Settings), and the `claude plugin` commands when you choose to install the plugin.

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
