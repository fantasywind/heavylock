#!/bin/bash
# Remove HeavyLock. Keeps the config and the usage history unless --purge is given.
#   ./uninstall.sh [--purge] [--prefix DIR] [--app-dir DIR]
set -uo pipefail
PREFIX="$HOME/.local"
APP_DIR="$HOME/Applications"
PURGE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge) PURGE=1 ;;
    --prefix) PREFIX="$2"; shift ;;
    --app-dir) APP_DIR="$2"; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
CONFIG="${HEAVY_CONFIG:-$HOME/.config/heavylock/config}"
STATE="$("$PREFIX/bin/heavy" config 2>/dev/null | awk '$1 == "state" {print $2}')"
STATE="${STATE:-$HOME/.local/state/heavylock}"

for app in "$APP_DIR/HeavyLock.app" /Applications/HeavyLock.app; do
  if [[ -d "$app" ]]; then
    "$app/Contents/MacOS/HeavyLock" --unregister-login >/dev/null 2>&1 || true
    osascript -e 'quit app id "io.github.fantasywind.heavylock"' >/dev/null 2>&1 || true
    rm -rf "$app" && echo "removed $app"
  fi
done
"$PREFIX/bin/heavy" shim uninstall 2>/dev/null || true
rm -f "$PREFIX/bin/heavy" "$PREFIX/share/heavylock/heavy"
rmdir "$PREFIX/share/heavylock" 2>/dev/null || true
echo "removed $PREFIX/bin/heavy"

md="$HOME/.claude/CLAUDE.md"
if [[ -f "$md" ]] && grep -q '<!-- heavylock:begin' "$md"; then
  awk '/<!-- heavylock:begin/{skip=1} !skip{print} /<!-- heavylock:end -->/{skip=0}' "$md" >"$md.tmp" && mv -f "$md.tmp" "$md"
  echo "removed the heavy block from $md"
fi
if command -v claude >/dev/null 2>&1 && claude plugin uninstall heavylock@heavylock >/dev/null 2>&1; then
  echo "uninstalled the Claude Code plugin"
fi

if (( PURGE )); then
  rm -f "$CONFIG"; rmdir "$(dirname "$CONFIG")" 2>/dev/null || true
  rm -rf "$STATE"
  echo "removed $CONFIG and $STATE"
else
  echo "kept $CONFIG and $STATE (use --purge to remove them)"
fi
