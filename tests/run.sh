#!/bin/bash
# Self-contained tests for bin/heavy (no dependencies). Usage: tests/run.sh
# Each test gets an isolated HEAVY_HOME and config; CPU load is pinned with HEAVY_TEST_BUSY.
set -u
export HEAVY_TEST=1   # daemon commands refuse the real launchctl
unset HEAVY_LOCK_HELD   # the suite may itself run under heavy
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HEAVY="$ROOT/bin/heavy"
TMP="$(mktemp -d "${TMPDIR:-/tmp}"/heavy-test.XXXXXX)"; TMP="$(cd "$TMP" && pwd)"
pass=0 fail=0
NCPU="$(sysctl -n hw.ncpu)"

# Tests never reach the real launchctl: a stand-in records every call and remembers whether the job is loaded.
# a stand-in launchctl: records every call, remembers whether the job is loaded
cat >"$TMP/fake-launchctl" <<FAKE
#!/bin/bash
echo "\$*" >>"$TMP/launchctl.calls"
case "\$1" in
  bootstrap) : >"$TMP/loaded" ;;
  bootout) rm -f "$TMP/loaded" ;;
  print) [[ -f "$TMP/loaded" ]] ;;
esac
FAKE
chmod +x "$TMP/fake-launchctl"
export HEAVY_LAUNCHCTL="$TMP/fake-launchctl"

ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

fresh() {
  export HEAVY_HOME="$TMP/$1" HEAVY_CONFIG="$TMP/$1.config" HEAVY_RULES="$TMP/$1.rules"
  unset HEAVY_TEST_BUSY HEAVY_MAX HEAVY_MIN HEAVY_RESERVE_CORES HEAVY_WARM_SECS HEAVY_WARM_CORES HEAVY_AGENT_MODE HEAVY_STUCK_SECS HEAVY_STUCK_POLL HEAVY_TEST_NOW
  : >"$HEAVY_CONFIG"
}
starts() { grep -c $'\tstart' "$HEAVY_HOME/heavy.log" 2>/dev/null || echo 0; }

echo "gate"

fresh passthrough
out="$("$HEAVY" sh -c 'echo out; echo err >&2; exit 7' 2>&1)"; rc=$?
check "passes output and exit code through" '[[ "$out" == $'"'"'out\nerr'"'"' && $rc == 7 ]]' "rc=$rc out=$out"

fresh nested
out="$(HEAVY_LOCK_HELD=1 "$HEAVY" echo nested)"
check "nested call runs without queuing" '[[ "$out" == nested && ! -f "$HEAVY_HOME/heavy.log" ]]'
out="$(HEAVY_LOCK_HELD=1 "$HEAVY" mode)"
check "subcommands still work when nested" '[[ "$out" == guide ]]'

fresh burst
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_WARM_CORES=1 HEAVY_RESERVE_CORES=0
# the queue head is re-evaluated every POLL (1 s), so four jobs are in within about three seconds
for _ in 1 2 3 4; do "$HEAVY" sleep 5 & done
sleep 4
check "admits a burst back to back when there is room" '[[ $(starts) == 4 ]]' "started=$(starts)"
wait

fresh warm
# limit = NCPU - RESERVE = 2 cores; each warming job reserves 1 -> two admitted, the rest wait for warm-up to end
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_WARM_CORES=1 HEAVY_WARM_SECS=4 HEAVY_RESERVE_CORES=$((NCPU - 2))
for _ in 1 2 3 4; do "$HEAVY" sleep 6 & done
sleep 2.5
n1=$(starts)
sleep 3.5
n2=$(starts)
check "warm-up reservation holds back further admissions" '[[ $n1 == 3 && $n2 == 4 ]]' "after 2.5s=$n1 (want 3: MIN + 2 reserved), after 6s=$n2"
wait

fresh max
export HEAVY_TEST_BUSY=0 HEAVY_MAX=2 HEAVY_WARM_CORES=0
for _ in 1 2 3; do "$HEAVY" sleep 3 & done
sleep 2
check "never exceeds MAX" '[[ $(starts) == 2 ]]' "started=$(starts)"
wait

fresh overload
export HEAVY_TEST_BUSY=999 HEAVY_MAX=8
"$HEAVY" sleep 3 & a=$!
sleep 0.5
"$HEAVY" true & b=$!
sleep 2
check "MIN admits one even when the machine is busy; the next waits" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
check "a killed waiter removes its ticket" '[[ -z "$(ls "$HEAVY_HOME/queue")" ]]'
wait "$a"
check "holder released after exit" '[[ -z "$(ls "$HEAVY_HOME/holders")" ]]'

fresh term
"$HEAVY" sleep 30 & a=$!
sleep 1
kill -TERM "$a"; wait "$a" 2>/dev/null; rc=$?
check "TERM is forwarded and the slot freed" '[[ $rc == 143 && -z "$(ls "$HEAVY_HOME/holders")" ]]' "rc=$rc"

fresh config
printf 'MAX = 3\nWARM_SECS=7 # trailing comment\nHOME="%s"\n' "$TMP/elsewhere" >"$HEAVY_CONFIG"
out="$(env -u HEAVY_HOME "$HEAVY" config)"
check "reads the config file" '[[ "$out" == *"MAX            3"* && "$out" == *"WARM_SECS      7"* && "$out" == *"$TMP/elsewhere"* ]]'
out="$(HEAVY_MAX=5 "$HEAVY" config)"
check "environment overrides the config file" '[[ "$out" == *"MAX            5"* ]]'

echo "classify"
fresh classify
for c in "pnpm test" "npx tsc --noEmit" "pnpm install" "cargo build --release" "make -j8" "cd app && pnpm run build" "npx playwright test"; do
  check "heavy: $c" '[[ "$("$HEAVY" classify "$c")" == heavy ]]'
done
for c in "pnpm dev" "vitest --watch" "git commit -m 'add test'" "ls -la" "heavy pnpm test" "bash ~/.claude/locks/heavy.sh pnpm test" "python3 script.py"; do
  check "light: $c" '[[ "$("$HEAVY" classify "$c")" == light ]]'
done
printf 'include (^|[[:space:]])python3[[:space:]]+-m[[:space:]]+unittest\nexclude pnpm[[:space:]]+test:smoke\n' >"$HEAVY_RULES"
check "rules file can add heavy patterns" '[[ "$("$HEAVY" classify "python3 -m unittest discover")" == heavy ]]'
check "rules file can exclude patterns" '[[ "$("$HEAVY" classify "pnpm test:smoke")" == light ]]'

echo "hooks"
fresh hooks
input() { printf '{"session_id":"t","permission_mode":"%s","tool_name":"Bash","tool_input":{"command":%s,"description":"d","timeout":1000}}' "$1" "$2"; }
valid() { /usr/bin/plutil -convert xml1 -o /dev/null - 2>/dev/null; }
heavy_cmd='"cd app && pnpm test -- --run \"a b\""'
check "guide mode stays silent" '[[ -z "$(input default "$heavy_cmd" | "$HEAVY" hook pre)$(input default "$heavy_cmd" | "$HEAVY" hook post)" ]]'
export HEAVY_AGENT_MODE=nudge
out="$(input default "$heavy_cmd" | "$HEAVY" hook post)"
check "nudge adds context after a heavy command" '[[ "$out" == *additionalContext* ]] && printf "%s" "$out" | valid'
check "nudge stays silent before the command" '[[ -z "$(input default "$heavy_cmd" | "$HEAVY" hook pre)" ]]'
check "nudge ignores light commands" '[[ -z "$(input default "\"ls\"" | "$HEAVY" hook post)" ]]'
check "nudge ignores already wrapped commands" '[[ -z "$(input default "\"heavy pnpm test\"" | "$HEAVY" hook post)" ]]'
check "background commands are left alone" '[[ -z "$(printf "%s" "{\"tool_input\":{\"command\":\"pnpm test\",\"run_in_background\":true}}" | "$HEAVY" hook post)" ]]'
export HEAVY_AGENT_MODE=enforce
enforce_out="$(input default "$heavy_cmd" | "$HEAVY" hook pre)"
out="$(input default '"pnpm test"' | "$HEAVY" hook pre)"
check "enforce catches a command ending in the keyword" '[[ "$out" == *\"deny\"* ]]' "$out"
out="$enforce_out"
check "enforce denies with the wrapped command" '[[ "$out" == *\"deny\"* && "$out" == *"heavy cd app"* ]] && printf "%s" "$out" | valid'
export HEAVY_AGENT_MODE=wrap
out="$(input bypassPermissions "$heavy_cmd" | "$HEAVY" hook pre)"
check "wrap rewrites the command under bypassPermissions" '[[ "$out" == *updatedInput* && "$out" == *"heavy "* && "$out" == *description* && "$out" == *timeout* ]] && printf "%s" "$out" | valid' "$out"
# a compound command with quotes must survive the rewrite: run the rewritten form for real
out="$(input bypassPermissions '"cd app && npx tsc --version >/dev/null 2>&1; printf \"%s|\" \"a b\" \"$PWD\""' | "$HEAVY" hook pre)"
inner="$(printf '%s' "$out" | plutil -extract hookSpecificOutput.updatedInput.command raw -o - -)"
mkdir -p "$TMP/app"
ran="$(cd "$TMP" && PATH="$ROOT/bin:$PATH" eval "$inner")"
check "rewritten command runs through the gate in the same directory" '[[ "$ran" == "a b|$TMP/app|" ]]' "inner=$inner ran=$ran"
out="$(input default "$heavy_cmd" | "$HEAVY" hook pre)"
check "wrap falls back to deny where it would skip a permission prompt" '[[ "$out" == *\"deny\"* ]]'
check "hook decisions are logged" '[[ $(grep -c $'"'"'\thook'"'"' "$HEAVY_HOME/heavy.log") -ge 4 ]]'

echo "status"
fresh status
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_TEST_PRESSURE=1 HEAVY_TEST_FREE=90 HEAVY_TEST_SWAP="8.5 9.2"
check "status prints no reason when nothing is queued" '[[ "$("$HEAVY" status)" != *waiting* && "$("$HEAVY" status --json)" == *"\"blocked_by\":[]"* ]]'
"$HEAVY" sleep 6 & a=$!
sleep 0.5
HEAVY_TEST_PRESSURE=2 "$HEAVY" true & b=$!
sleep 1.5
out="$(HEAVY_TEST_PRESSURE=2 "$HEAVY" status)"
check "status explains memory pressure with swap" '[[ "$out" == *"waiting: memory pressure (level 2), swap 8.5/9.2 GB"* ]]' "$out"
out="$(HEAVY_TEST_PRESSURE=2 "$HEAVY" status --json)"
check "status --json lists blocked_by codes" '[[ "$out" == *"\"blocked_by\":[\"memory-pressure\"]"* ]] && printf "%s" "$out" | /usr/bin/plutil -convert xml1 -o /dev/null -' "$out"
out="$(HEAVY_TEST_FREE=10 HEAVY_TEST_BUSY=999 HEAVY_MAX=1 "$HEAVY" status --json)"
check "status --json lists every blocking rule" '[[ "$out" == *"\"blocked_by\":[\"max-jobs\",\"cpu\",\"low-memory\"]"* ]]' "$out"
out="$("$HEAVY" status)"
check "status prints no reason when the head is about to start" '[[ "$out" != *waiting* ]]' "$out"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"

echo "status json, usage, events"
fresh json
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
JSONV() { /usr/bin/plutil -convert xml1 -o /dev/null - 2>/dev/null; }
"$HEAVY" sleep 6 & a=$!
sleep 1.5
out="$("$HEAVY" status --json)"
check "status json has cwd cpu rss" '[[ "$out" == *"\"cwd\":\"$PWD\""* && "$out" =~ \"cpu\":[0-9.]+ && "$out" =~ \"rss\":[0-9]+ ]] && printf "%s" "$out" | JSONV' "$out"
out="$("$HEAVY" usage --json)"
check "usage --json lists running jobs with cpu and rss" '[[ "$out" =~ \"cpu\":[0-9.]+ && "$out" =~ \"rss\":[1-9][0-9]* ]] && printf "%s" "$out" | JSONV' "$out"
pid_run="$(sed -n 's/.*"pid":\([0-9]*\).*/\1/p' <<<"$out" | head -1)"
out="$("$HEAVY" usage --json --pid "$pid_run")"
check "usage --json --pid filters to one job" '[[ "$out" == *"\"pid\":$pid_run"* ]]' "$out"
"$HEAVY" usage --json --pid 999999 >/dev/null 2>&1
check "usage --json --pid fails for an unknown pid" '[[ $? == 1 ]]'
out="$("$HEAVY" events --json)"
check "events --json lists log entries as valid JSON" '[[ "$out" == \[\{*\"event\":\"start\"* && "$out" == *\"wait\":\"0s\"* ]] && printf "%s" "$out" | JSONV' "$out"
out="$("$HEAVY" events --json --limit 1)"
check "events --json honours --limit" '[[ $(grep -o "\"ts\"" <<<"$out" | wc -l) -le 1 ]]' "$out"
wait "$a"
fresh nolog
check "events --json is an empty array without a log" '[[ "$("$HEAVY" events --json)" == "[]" ]]'

echo "bump and cancel"
fresh queue
export HEAVY_TEST_BUSY=0 HEAVY_MAX=1 HEAVY_MIN=1
"$HEAVY" sleep 8 & a=$!
sleep 1.5
"$HEAVY" true & b=$!
sleep 1.1
"$HEAVY" true & c=$!
sleep 1.1
check "two jobs are queued behind the holder" '[[ $(ls "$HEAVY_HOME/queue" | wc -l) -eq 2 ]]'
"$HEAVY" cancel "$b" >/dev/null
wait "$b" 2>/dev/null; rc_b=$?
check "cancel removes queued job" '[[ $(ls "$HEAVY_HOME/queue" | wc -l) -eq 1 && $rc_b == 143 && -z "$(ls "$HEAVY_HOME/queue" | grep -- "-$(printf %07d "$b")$")" ]]' "rc=$rc_b queue=$(ls "$HEAVY_HOME/queue")"
check "cancel refuses a pid that is not queued" '! "$HEAVY" cancel "$a" 2>/dev/null && ! "$HEAVY" cancel 999999 2>/dev/null'
"$HEAVY" bump "$c" >/dev/null
check "bump marks the job without renaming its ticket" '[[ $(ls "$HEAVY_HOME/queue" | wc -l) -eq 1 && "$(ls "$HEAVY_HOME/prio")" == *"-$(printf %07d "$c")" ]]' "$(ls "$HEAVY_HOME/queue" "$HEAVY_HOME/prio")"
kill -TERM "$a" 2>/dev/null; wait "$a" 2>/dev/null
wait "$c" 2>/dev/null; rc_c=$?
check "a bumped job still starts and finishes, leaving no marker" '[[ $rc_c == 0 && -z "$(ls "$HEAVY_HOME/queue")" && -z "$(ls "$HEAVY_HOME/prio")" ]]' "rc=$rc_c"
"$HEAVY" bump 999999 >/dev/null 2>&1
check "bump refuses a pid that is not queued" '[[ $? == 1 ]]'

fresh bumporder
export HEAVY_TEST_BUSY=0 HEAVY_MAX=1 HEAVY_MIN=1
"$HEAVY" sleep 6 & a=$!
sleep 1.5
"$HEAVY" true & b=$!
sleep 1.1
"$HEAVY" true & c=$!
sleep 1.1
"$HEAVY" bump "$c" >/dev/null
kill -TERM "$a" 2>/dev/null; wait "$a" 2>/dev/null; wait "$b" "$c" 2>/dev/null
order="$(grep $'\tstart' "$HEAVY_HOME/heavy.log" | sed -n 's/.*pid=\([0-9]*\) .*/\1/p' | tr '\n' ' ')"
check "bumped job starts before an older queued one" '[[ "$order" == "$a $c $b " ]]' "order=$order a=$a b=$b c=$c"

fresh bumprace
export HEAVY_TEST_BUSY=0 HEAVY_MAX=1 HEAVY_MIN=1
"$HEAVY" sleep 4 & a=$!
sleep 1.5
"$HEAVY" true & b=$!
"$HEAVY" true & c=$!
sleep 1.5
# hammer bump on both waiters while the holder ends and the waiters are admitted
( end=$((SECONDS + 7)); while (( SECONDS < end )); do "$HEAVY" bump "$b" >/dev/null 2>&1; "$HEAVY" bump "$c" >/dev/null 2>&1; done ) & hammer=$!
wait "$a" "$b" "$c" 2>/dev/null; wait "$hammer"
check "bumping while waiters are admitted leaves no ticket or marker" '[[ -z "$(ls "$HEAVY_HOME/queue")" && -z "$(ls "$HEAVY_HOME/prio")" ]]' "queue=$(ls "$HEAVY_HOME/queue") prio=$(ls "$HEAVY_HOME/prio")"
check "both raced waiters ran" '[[ $(starts) == 3 ]]' "starts=$(starts)"

fresh oldwaiter
export HEAVY_TEST_BUSY=0 HEAVY_MAX=1 HEAVY_MIN=1
"$HEAVY" sleep 4 & a=$!
sleep 1.5
"$HEAVY" true & b=$!
sleep 1.1
# an older heavy wrote an empty ticket and ignores bump markers
: >"$HEAVY_HOME/queue/1-$(printf %07d 999990)"; sleep 600 & fake=$!
mv "$HEAVY_HOME/queue/1-$(printf %07d 999990)" "$HEAVY_HOME/queue/1-$(printf %07d "$fake")"
out="$("$HEAVY" bump "$b" 2>&1)"; rc=$?
check "bump refuses while an older waiter is queued" '[[ $rc == 1 && "$out" == *"older heavy"* && -z "$(ls "$HEAVY_HOME/prio")" ]]' "rc=$rc out=$out"
kill "$fake" 2>/dev/null; wait "$fake" 2>/dev/null
wait "$a" "$b" 2>/dev/null

fresh decoy
export HEAVY_TEST_BUSY=0 HEAVY_MAX=1 HEAVY_MIN=1
"$HEAVY" sleep 4 & a=$!
sleep 1.5
printf '#!/bin/sh\nexec sleep 30\n' >"$TMP/heavy-notes.sh"; chmod +x "$TMP/heavy-notes.sh"
"$TMP/heavy-notes.sh" & decoy=$!
sleep 0.3
# forge a ticket for it with a matching start time: the process name check must still refuse
printf 'v2 %s\n' "$(ps -o lstart= -p "$decoy" | sed 's/^ *//')" >"$HEAVY_HOME/queue/$(date +%s)-$(printf %07d "$decoy")"
out="$("$HEAVY" cancel "$decoy" 2>&1)"; rc=$?
check "cancel does not signal a non-heavy process whose name contains heavy" 'kill -0 "$decoy" 2>/dev/null && [[ $rc == 1 ]]' "rc=$rc out=$out"
kill "$decoy" 2>/dev/null; wait "$decoy" 2>/dev/null
"$HEAVY" true & b=$!
sleep 1.1
# a real waiter whose ticket start time does not match (pid reuse) is not signalled either
# shellcheck disable=SC2010
printf 'v2 Thu Jan  1 00:00:00 1970\n' >"$HEAVY_HOME/queue/$(ls "$HEAVY_HOME/queue" | grep -- "-$(printf %07d "$b")$")"
out="$("$HEAVY" cancel "$b" 2>&1)"; rc=$?
check "cancel refuses when the ticket start time does not match" 'kill -0 "$b" 2>/dev/null && [[ $rc == 1 ]]' "rc=$rc out=$out"
kill -TERM "$b" 2>/dev/null; wait "$b" 2>/dev/null; wait "$a" 2>/dev/null

echo "stuck holder"
# The machine is "busy", so only the MIN guarantee can admit. Time is injected with HEAVY_TEST_NOW (the waiter's
# clock runs ahead of the holder's start), and notifications go to $HEAVY_HOME/notifications.test, never to macOS.
fresh stuck-young
export HEAVY_TEST_BUSY=999 HEAVY_MAX=8 HEAVY_MIN=1 HEAVY_STUCK_SECS=7200
"$HEAVY" sleep 6 & a=$!
sleep 0.7
HEAVY_TEST_NOW=$(( $(date +%s) + 100 )) "$HEAVY" true & b=$!
sleep 2.5
check "a job within the threshold still holds the MIN slot" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"

fresh stuck-over
export HEAVY_TEST_BUSY=999 HEAVY_MAX=8 HEAVY_MIN=1 HEAVY_STUCK_SECS=7200
"$HEAVY" sleep 6 & a=$!
sleep 0.7
HEAVY_TEST_NOW=$(( $(date +%s) + 7300 )) "$HEAVY" true & b=$!
sleep 2.5
check "a job past the threshold no longer counts towards MIN: the next one is admitted" '[[ $(starts) == 2 ]]' "started=$(starts)"
wait "$b" 2>/dev/null
out="$(HEAVY_TEST_NOW=$(( $(date +%s) + 7300 )) "$HEAVY" status)"
check "status marks the stuck job and shows how to stop it" '[[ "$out" == *"stuck: over 2h00m"* && "$out" == *"kill -TERM $a"* ]]' "$out"
out="$(HEAVY_TEST_NOW=$(( $(date +%s) + 7300 )) "$HEAVY" status --json)"
check "status --json flags the stuck job" '[[ "$out" == *"\"stuck_secs\":7200"* && "$out" == *"\"stuck\":true"* ]]' "$out"
out="$("$HEAVY" status --json)"
check "status --json does not flag a young job" '[[ "$out" == *"\"stuck\":false"* ]]' "$out"
wait "$a"

fresh stuck-max
export HEAVY_TEST_BUSY=0 HEAVY_MAX=1 HEAVY_MIN=1 HEAVY_STUCK_SECS=7200
"$HEAVY" sleep 5 & a=$!
sleep 0.7
HEAVY_TEST_NOW=$(( $(date +%s) + 7300 )) "$HEAVY" true & b=$!
sleep 2.5
check "a stuck job still counts towards MAX" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"

fresh stuck-off
export HEAVY_TEST_BUSY=999 HEAVY_MAX=8 HEAVY_MIN=1 HEAVY_STUCK_SECS=0
"$HEAVY" sleep 6 & a=$!
sleep 0.7
HEAVY_TEST_NOW=$(( $(date +%s) + 999999 )) "$HEAVY" true & b=$!
sleep 2.5
check "STUCK_SECS=0 turns it off: the job keeps the MIN slot however long it runs" '[[ $(starts) == 1 ]]' "started=$(starts)"
out="$(HEAVY_TEST_NOW=$(( $(date +%s) + 999999 )) "$HEAVY" status)"
check "STUCK_SECS=0 shows no stuck marker" '[[ "$out" != *"stuck:"* ]]' "$out"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"
check "STUCK_SECS=0 never notifies" '[[ ! -e "$HEAVY_HOME/notifications.test" ]] && ! grep -q $'"'"'\tstuck pid='"'"' "$HEAVY_HOME/heavy.log"'

fresh stuck-notify
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_MIN=1 HEAVY_STUCK_SECS=7200 HEAVY_STUCK_POLL=1
# the holder's own clock is ahead, so its watcher reports it within a second; it keeps polling for four more
HEAVY_TEST_NOW=$(( $(date +%s) + 7300 )) "$HEAVY" sleep 5 & a=$!
sleep 4
n="$HEAVY_HOME/notifications.test"
check "reports the job once, with the stop command" '[[ $(wc -l <"$n") -eq 1 && "$(cat "$n")" == HeavyLock$'"'"'\t'"'"'*"pid $a has run 2h01m"*"kill -TERM $a"* ]]' "$(cat "$n" 2>/dev/null)"
check "the notification names the directory and command" '[[ "$(cat "$n")" == *"cwd $PWD"* && "$(cat "$n")" == *"sleep 5"* ]]' "$(cat "$n" 2>/dev/null)"
check "heavy.log gets one stuck line" '[[ $(grep -c $'"'"'\tstuck pid='"'"'"$a" "$HEAVY_HOME/heavy.log") -eq 1 ]]' "$(cat "$HEAVY_HOME/heavy.log")"
wait "$a"
check "the job was not signalled (heavy never terminates it)" '[[ "$(grep -c "rc=0 " "$HEAVY_HOME/heavy.log")" == 1 ]]' "$(cat "$HEAVY_HOME/heavy.log")"
check "the marker is removed once the job is gone" '[[ $(ls "$HEAVY_HOME/stuck" | wc -l) -le 1 ]]'

fresh stuck-cleanup
export HEAVY_TEST_BUSY=999 HEAVY_MAX=8 HEAVY_MIN=1 HEAVY_STUCK_SECS=7200
"$HEAVY" sleep 30 & a=$!
sleep 0.7
pkill -KILL -P "$a"; kill -KILL "$a"; wait "$a" 2>/dev/null
out="$(HEAVY_TEST_NOW=$(( $(date +%s) + 7300 )) "$HEAVY" echo after)"
check "a dead holder is still cleaned up and the queue moves on" '[[ "$out" == after && -z "$(ls "$HEAVY_HOME/holders")" ]]' "out=$out holders=$(ls "$HEAVY_HOME/holders")"
unset HEAVY_STUCK_SECS HEAVY_STUCK_POLL HEAVY_MIN HEAVY_MAX HEAVY_TEST_BUSY

fresh stuck-config
out="$("$HEAVY" config --json)"
check "STUCK_SECS defaults to two hours" '[[ "$out" == *"\"STUCK_SECS\":7200"* ]]' "$out"
"$HEAVY" config set STUCK_SECS 0 >/dev/null
out="$("$HEAVY" config)"
check "config set accepts 0 (off) for STUCK_SECS" '[[ "$out" == *"STUCK_SECS     0"* ]]' "$out"
check "config set rejects a non-number for STUCK_SECS" '! "$HEAVY" config set STUCK_SECS soon 2>/dev/null'

echo "config json and set"
fresh cfgjson
out="$("$HEAVY" config --json)"
check "config --json is valid JSON with settings" '[[ "$out" == *"\"MAX\":"* && "$out" == *"\"AGENT_MODE\":\"guide\""* ]] && printf "%s" "$out" | JSONV' "$out"
"$HEAVY" config set MAX 3 >/dev/null
check "config set writes the file and takes effect" '[[ "$(unset HEAVY_MAX; "$HEAVY" config --json)" == *"\"MAX\":3"* ]] && grep -q "^MAX=3$" "$HEAVY_CONFIG"'
"$HEAVY" config set MAX 4 >/dev/null
check "config set replaces an existing key" '[[ $(grep -c "^MAX" "$HEAVY_CONFIG") == 1 ]]'
check "config set rejects unknown keys and bad values" '! "$HEAVY" config set BOGUS 1 2>/dev/null && ! "$HEAVY" config set MAX abc 2>/dev/null && ! "$HEAVY" config set MAX 0 2>/dev/null'
"$HEAVY" config set AGENT_MODE nudge >/dev/null
check "config set AGENT_MODE goes through mode validation" '[[ "$("$HEAVY" mode)" == nudge ]] && ! "$HEAVY" config set AGENT_MODE bogus 2>/dev/null'

echo "mode"
fresh mode
"$HEAVY" mode nudge >/dev/null
check "mode writes AGENT_MODE to the config file" '[[ "$("$HEAVY" mode)" == nudge ]] && grep -q "^AGENT_MODE=nudge$" "$HEAVY_CONFIG"'
"$HEAVY" mode enforce >/dev/null
check "mode replaces the existing value" '[[ $(grep -c AGENT_MODE "$HEAVY_CONFIG") == 1 && "$("$HEAVY" mode)" == enforce ]]'
check "mode rejects unknown values" '! "$HEAVY" mode bogus 2>/dev/null'

echo "shims"
fresh shimtest
export HEAVY_SHIM_DIR="$TMP/shims"
mkdir -p "$TMP/tools"
printf '#!/bin/sh\necho "real pnpm $* held=${HEAVY_LOCK_HELD:-}"\n' >"$TMP/tools/pnpm"; chmod +x "$TMP/tools/pnpm"
"$HEAVY" shim install pnpm >/dev/null
check "shim install links the tool" '[[ -L "$TMP/shims/pnpm" && "$("$HEAVY" shim list)" == pnpm ]]'
out="$(PATH="$TMP/shims:$TMP/tools:$PATH" pnpm dev)"
check "shim passes light commands straight through" '[[ "$out" == "real pnpm dev held=" && ! -f "$HEAVY_HOME/heavy.log" ]]' "$out"
out="$(PATH="$TMP/shims:$TMP/tools:$PATH" pnpm test)"
check "shim sends heavy commands through the gate" '[[ "$out" == "real pnpm test held=1" && $(starts) == 1 ]]' "$out"
out="$(PATH="$TMP/shims:$TMP/tools:$PATH" HEAVY_LOCK_HELD=1 pnpm test)"
check "shim inside the gate does not queue again" '[[ "$out" == "real pnpm test held=1" && $(starts) == 1 ]]' "$out"
"$HEAVY" shim uninstall >/dev/null
check "shim uninstall removes the links" '[[ ! -e "$TMP/shims" ]]' "$(ls -la "$TMP/shims" 2>&1)"
unset HEAVY_SHIM_DIR

echo "daemon"
fresh daemon
# shellcheck disable=SC2010,SC2034  # la_before and plist are read inside eval-ed check strings
la_before="$(ls "$HOME/Library/LaunchAgents" 2>/dev/null | grep -E 'lilas|heavy|waitboard')"
export HEAVY_LAUNCH_AGENTS_DIR="$TMP/agents" HEAVY_LAUNCH_DOMAIN="gui/0000"
printf '#!/bin/sh\nexit 0\n' >"$TMP/heavyd"; chmod +x "$TMP/heavyd"
export HEAVY_HEAVYD="$TMP/heavyd"

for sub in install uninstall status; do
  out="$(env -u HEAVY_LAUNCHCTL "$HEAVY" daemon $sub 2>&1)"; rc=$?
  check "daemon $sub refuses the default /bin/launchctl under HEAVY_TEST" '[[ $rc == 2 && "$out" == *HEAVY_TEST* && ! -e "$TMP/agents" && ! -e "$TMP/launchctl.calls" ]]' "rc=$rc $out"
  out="$(HEAVY_LAUNCHCTL=/bin/launchctl "$HEAVY" daemon $sub 2>&1)"; rc=$?
  check "daemon $sub refuses an explicit /bin/launchctl under HEAVY_TEST" '[[ $rc == 2 && "$out" == *HEAVY_TEST* && ! -e "$TMP/agents" ]]' "rc=$rc $out"
done
out="$(env -u HEAVY_LAUNCHCTL HEAVY_HOME=/var/empty/heavy-not-tmp "$HEAVY" daemon status 2>&1)"; rc=$?
check "a non-temporary HEAVY_HOME without HEAVY_LAUNCHCTL is still refused under HEAVY_TEST" '[[ $rc == 2 && "$out" == *HEAVY_TEST* ]]' "rc=$rc $out"
out="$(HEAVY_LAUNCHCTL=/usr/bin/launchctl "$HEAVY" daemon install 2>&1)"; rc=$?
check "the guard covers /usr/bin/launchctl too" '[[ $rc == 2 && ! -e "$TMP/agents" ]]' "rc=$rc $out"
check "daemon rejects unknown subcommands" '! HEAVY_LAUNCHCTL="$TMP/fake-launchctl" "$HEAVY" daemon bogus 2>/dev/null'
check "daemon refuses a launchctl that is not an executable" '! HEAVY_LAUNCHCTL="$TMP/nope" "$HEAVY" daemon status 2>/dev/null'

out="$("$HEAVY" daemon status 2>&1)"
check "status before install reports nothing installed" '[[ "$out" == *"plist"*absent* && "$out" == *"not loaded"* ]]' "$out"
out="$("$HEAVY" daemon install 2>&1)"; rc=$?
# shellcheck disable=SC2034
plist="$TMP/agents/io.github.fantasywind.heavylock.heavyd.plist"
check "install writes the plist into the given directory" '[[ $rc == 0 && -f "$plist" ]]' "rc=$rc $out"
check "plist is valid and runs heavyd with KeepAlive" 'plutil -lint "$plist" >/dev/null && [[ "$(plutil -extract ProgramArguments.0 raw "$plist")" == "$TMP/heavyd" && "$(plutil -extract KeepAlive raw "$plist")" == true ]]'
check "plist hands HEAVY_HOME to the daemon" '[[ "$(plutil -extract EnvironmentVariables.HEAVY_HOME raw "$plist")" == "$HEAVY_HOME" ]]'
check "plist logs into the state directory" '[[ "$(plutil -extract StandardOutPath raw "$plist")" == "$HEAVY_HOME/heavyd.log" ]]'
check "install boots out then bootstraps the job" '[[ "$(sed -n 2p "$TMP/launchctl.calls")" == "bootout gui/0000/io.github.fantasywind.heavylock.heavyd" && "$(sed -n 3p "$TMP/launchctl.calls")" == "bootstrap gui/0000 $plist" ]]' "$(cat "$TMP/launchctl.calls")"
check "install leaves the real LaunchAgents directory alone" '[[ "$(ls "$HOME/Library/LaunchAgents" 2>/dev/null | grep -E "lilas|heavy|waitboard")" == "$la_before" ]]'
out="$("$HEAVY" daemon status 2>&1)"
check "status sees the plist and the loaded job" '[[ "$out" == *present* && "$out" == *"launchd    loaded"* && "$out" == *"none (the app"* ]]' "$out"
mkdir -p "$HEAVY_HOME"
printf '{"pid":%s,"ts":%s,"version":"t"}' "$$" "$(date +%s)" >"$HEAVY_HOME/heavyd.json"
out="$("$HEAVY" daemon status --json 2>&1)"
check "status --json reports a fresh heartbeat" '[[ "$out" == *"\"installed\":true"* && "$out" == *"\"loaded\":true"* && "$out" == *"\"running\":true"* && "$out" == *"\"pid\":$$"* ]]' "$out"
printf '{"pid":%s,"ts":%s,"version":"t"}' "$$" "$(( $(date +%s) - 60 ))" >"$HEAVY_HOME/heavyd.json"
out="$("$HEAVY" daemon status --json 2>&1)"
check "a stale heartbeat is not running" '[[ "$out" == *"\"running\":false"* ]]' "$out"
out="$("$HEAVY" daemon uninstall 2>&1)"; rc=$?
check "uninstall boots the job out and removes the plist" '[[ $rc == 0 && ! -e "$plist" && ! -e "$TMP/loaded" && "$(tail -1 "$TMP/launchctl.calls")" == "bootout gui/0000/io.github.fantasywind.heavylock.heavyd" ]]' "rc=$rc $out"
out="$(HEAVY_HEAVYD="$TMP/missing" "$HEAVY" daemon install 2>&1)"; rc=$?
check "install fails cleanly when heavyd is missing" '[[ $rc == 1 && ! -e "$plist" ]]' "rc=$rc $out"
check "the real LaunchAgents directory is unchanged after the daemon tests" '[[ "$(ls "$HOME/Library/LaunchAgents" 2>/dev/null | grep -E "lilas|heavy|waitboard")" == "$la_before" ]]'
unset HEAVY_HEAVYD

rm -rf "$TMP"
echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
