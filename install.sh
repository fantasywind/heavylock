#!/bin/bash
# Install HeavyLock from a clone of this repository.
#   ./install.sh [--cli-only] [--mode off|guide|nudge|wrap|enforce] [--claude-md] [--plugin] [--prefix DIR] [--app-dir DIR]
#
#   --cli-only    install only the `heavy` command (no menu bar app; no Xcode tools needed)
#   --mode        Claude Code integration level written to the config (default: guide, or keep the current one)
#   --claude-md   add the managed heavy block to ~/.claude/CLAUDE.md
#   --plugin      install the Claude Code plugin (skill, hooks, /heavylock commands) from GitHub
#   --prefix      where `heavy` goes: DIR/bin/heavy (default ~/.local)
#   --app-dir     where HeavyLock.app goes (default ~/Applications)
# Safe to run again to upgrade.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
PREFIX="$HOME/.local"
APP_DIR="$HOME/Applications"
CLI_ONLY=0 CLAUDE_MD=0 PLUGIN=0 MODE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cli-only) CLI_ONLY=1 ;;
    --mode) MODE="$2"; shift ;;
    --claude-md) CLAUDE_MD=1 ;;
    --plugin) PLUGIN=1 ;;
    --prefix) PREFIX="$2"; shift ;;
    --app-dir) APP_DIR="$2"; shift ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
[[ "$(uname)" == Darwin ]] || { echo "HeavyLock supports macOS only." >&2; exit 1; }

step() { printf '\n==> %s\n' "$*"; }

step "heavy command -> $PREFIX/bin/heavy"
mkdir -p "$PREFIX/share/heavylock" "$PREFIX/bin"
# write a new file and move it over: a running gate keeps reading the old one safely
cp "$ROOT/bin/heavy" "$PREFIX/share/heavylock/heavy.new"
chmod +x "$PREFIX/share/heavylock/heavy.new"
mv -f "$PREFIX/share/heavylock/heavy.new" "$PREFIX/share/heavylock/heavy"
ln -sfn "$PREFIX/share/heavylock/heavy" "$PREFIX/bin/heavy"
case ":$PATH:" in *":$PREFIX/bin:"*) ;; *) echo "note: $PREFIX/bin is not on PATH; add it to your shell profile." ;; esac

step "config"
HEAVY="$PREFIX/bin/heavy"
CONFIG="${HEAVY_CONFIG:-$HOME/.config/heavylock/config}"
if [[ -n "$MODE" ]]; then
  "$HEAVY" mode "$MODE"
elif [[ ! -f "$CONFIG" ]]; then
  "$HEAVY" mode guide
else
  echo "keeping $CONFIG (level: $("$HEAVY" mode))"
fi

if (( ! CLI_ONLY )); then
  step "HeavyLock.app -> $APP_DIR"
  xcrun --find swift >/dev/null 2>&1 || { echo "Building the app needs the Xcode Command Line Tools (xcode-select --install), or use --cli-only." >&2; exit 1; }
  "$ROOT/scripts/build-app.sh" --out "$ROOT/dist"
  mkdir -p "$APP_DIR"
  osascript -e 'quit app id "io.github.fantasywind.heavylock"' >/dev/null 2>&1 || true
  rm -rf "$APP_DIR/HeavyLock.app"
  cp -R "$ROOT/dist/HeavyLock.app" "$APP_DIR/"
  open "$APP_DIR/HeavyLock.app" --args --register-login
  echo "HeavyLock is running in the menu bar and opens at login (turn that off in its settings)."
fi

if (( CLAUDE_MD )); then
  step "CLAUDE.md block"
  md="$HOME/.claude/CLAUDE.md"
  mkdir -p "$(dirname "$md")"
  touch "$md"
  # drop an older copy of the block, then append the current one
  awk '/<!-- heavylock:begin/{skip=1} !skip{print} /<!-- heavylock:end -->/{skip=0}' "$md" >"$md.tmp"
  { cat "$md.tmp"; [[ -s "$md.tmp" ]] && echo; cat "$ROOT/share/claude-md-block.md"; } >"$md"
  rm -f "$md.tmp"
  echo "updated $md"
fi

if (( PLUGIN )); then
  step "Claude Code plugin"
  if command -v claude >/dev/null 2>&1; then
    claude plugin marketplace add fantasywind/heavylock || true
    claude plugin install heavylock@heavylock
  else
    echo "claude not found; inside Claude Code run: /plugin marketplace add fantasywind/heavylock, then /plugin install heavylock@heavylock"
  fi
fi

step "done"
"$HEAVY" version
echo "Integration level: $("$HEAVY" mode)  (change with: heavy mode <off|guide|nudge|wrap|enforce>; see README)"
