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
# the suite may run inside Claude Code: no test may see its session or its session files
unset CLAUDE_CODE_SESSION_ID CLAUDE_PID
export CLAUDE_CONFIG_DIR="$TMP/claude"
NCPU="$(sysctl -n hw.ncpu)"

# Tests never reach the real launchctl: a stand-in records every call and remembers whether the job is loaded.
# a stand-in launchctl: records every call, remembers whether the job is loaded
cat >"$TMP/fake-launchctl" <<FAKE
#!/bin/bash
echo "\$*" >>"$TMP/launchctl.calls"
case "\$1" in
  bootstrap) if [[ -f "$TMP/busy" ]]; then rm -f "$TMP/busy"; exit 5; fi; : >"$TMP/loaded" ;;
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
  unset HEAVY_TEST_BUSY HEAVY_MAX HEAVY_MIN HEAVY_RESERVE_CORES HEAVY_WARM_SECS HEAVY_WARM_CORES HEAVY_AGENT_MODE HEAVY_STUCK_SECS HEAVY_STUCK_POLL HEAVY_TEST_SKEW
  : >"$HEAVY_CONFIG"
}
waitfor() { local i=0; while ! eval "$1"; do i=$((i + 1)); (( i > ${2:-100} )) && return 1; sleep 0.1; done; return 0; }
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
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_WARM_CORES=1 HEAVY_RESERVE_CORES=0 HEAVY_TEST_PRESSURE=1 HEAVY_TEST_FREE=90
# the queue head is re-evaluated every POLL (1 s), so four jobs are in within about three seconds
for _ in 1 2 3 4; do "$HEAVY" sleep 5 & done
sleep 4
check "admits a burst back to back when there is room" '[[ $(starts) == 4 ]]' "started=$(starts)"
wait

fresh warm
# limit = NCPU - RESERVE = 2 cores; each warming job reserves 1 -> MIN + 2 admitted, the fourth waits for warm-up to end
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_WARM_CORES=1 HEAVY_WARM_SECS=8 HEAVY_RESERVE_CORES=$((NCPU - 2)) HEAVY_TEST_PRESSURE=1 HEAVY_TEST_FREE=90
for _ in 1 2 3 4; do "$HEAVY" sleep 12 & done
# one job goes in per poll, so the third needs about three seconds; the first is warm after eight
waitfor '[[ $(starts) == 3 ]]' 45
sleep 1.5   # more than one poll: room for the fourth to slip in
n1=$(starts)
waitfor '[[ $(starts) == 4 ]]' 60
n2=$(starts)
check "warm-up reservation holds back further admissions" '[[ $n1 == 3 && $n2 == 4 ]]' "while warming=$n1 (want 3: MIN + 2 reserved), after warm-up=$n2"
wait

fresh max
export HEAVY_TEST_BUSY=0 HEAVY_MAX=2 HEAVY_WARM_CORES=0 HEAVY_TEST_PRESSURE=1 HEAVY_TEST_FREE=90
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

JSONV() { /usr/bin/perl -MJSON::PP -e 'local $/; decode_json(scalar <STDIN>)' 2>/dev/null; }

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
check "status --json lists blocked_by codes" '[[ "$out" == *"\"blocked_by\":[\"memory-pressure\"]"* ]] && printf "%s" "$out" | JSONV' "$out"
out="$(HEAVY_TEST_FREE=10 HEAVY_TEST_BUSY=999 HEAVY_MAX=1 "$HEAVY" status --json)"
check "status --json lists every blocking rule" '[[ "$out" == *"\"blocked_by\":[\"max-jobs\",\"cpu\",\"low-memory\"]"* ]]' "$out"
out="$("$HEAVY" status)"
check "status prints no reason when the head is about to start" '[[ "$out" != *waiting* ]]' "$out"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"

echo "status json, usage, events"
fresh json
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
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

echo "queued jobs follow the config file"
# the default MAX is at least 2, so a queue that stays at one running job did not fall back to it
waiting_env() { export HEAVY_TEST_BUSY=0 HEAVY_WARM_CORES=0 HEAVY_RESERVE_CORES=0 HEAVY_TEST_PRESSURE=1 HEAVY_TEST_FREE=90; }

fresh raise; waiting_env
echo "MAX=1" >"$HEAVY_CONFIG"
"$HEAVY" sleep 30 & a=$!
sleep 1
"$HEAVY" sleep 30 & b=$!
sleep 2
before=$(starts)
"$HEAVY" config set MAX 2 >/dev/null
sleep 2.5
check "raising MAX admits a job that is already queued" '[[ $before == 1 && $(starts) == 2 ]]' "before=$before after=$(starts)"
"$HEAVY" true & c=$!
sleep 1.5
"$HEAVY" config set MAX 1 >/dev/null
kill -TERM "$a"; wait "$a" 2>/dev/null
sleep 2.5
check "lowering MAX leaves running jobs alone and holds the queue" '[[ $(starts) == 2 ]] && kill -0 "$b" 2>/dev/null' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$c"; rc=$?
check "the queued job starts once running jobs are below the new MAX" '[[ $rc == 0 && $(starts) == 3 ]]' "rc=$rc started=$(starts)"

fresh broken; waiting_env
echo "MAX=1" >"$HEAVY_CONFIG"
"$HEAVY" sleep 40 & a=$!
sleep 1
"$HEAVY" sleep 40 2>"$TMP/broken.err" & b=$!
sleep 2
for text in 'MAX=abc' 'MAX=0' 'MAX=' 'not a setting'; do
  printf '%s\n' "$text" >"$HEAVY_CONFIG"
  sleep 1.5
  check "a queued job keeps its MAX when the file says '$text'" '[[ $(starts) == 1 ]]' "started=$(starts)"
done
: >"$HEAVY_CONFIG"; sleep 1.5
mv "$HEAVY_CONFIG" "$HEAVY_CONFIG.away"; sleep 1.5
check "a queued job keeps its MAX when the file is empty or gone" '[[ $(starts) == 1 ]]' "started=$(starts)"
mkdir "$HEAVY_CONFIG"; sleep 1.5
check "a queued job keeps its MAX when the file cannot be read" '[[ $(starts) == 1 && ! -s "$TMP/broken.err" ]]' "started=$(starts) $(head -c 200 "$TMP/broken.err")"
rmdir "$HEAVY_CONFIG"
echo "MAX=2" >"$HEAVY_CONFIG"
sleep 2.5
check "a queued job follows the file again once it is usable" '[[ $(starts) == 2 ]]' "started=$(starts)"
kill -TERM "$a" "$b"; wait "$a" "$b" 2>/dev/null

fresh envwins; waiting_env
echo "MAX=4" >"$HEAVY_CONFIG"
HEAVY_MAX=1 "$HEAVY" sleep 30 & a=$!
sleep 1
HEAVY_MAX=1 "$HEAVY" sleep 30 & b=$!
sleep 1.5
"$HEAVY" config set MAX 8 >/dev/null
sleep 2.5
check "HEAVY_MAX still wins over a changed file" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$a" "$b"; wait "$a" "$b" 2>/dev/null

fresh badstart; waiting_env
printf 'MAX=0\nPOLL=abc\nMIN_FREE_PCT=\n' >"$HEAVY_CONFIG"
out="$("$HEAVY" config 2>&1)"
check "unusable values start from the defaults" '[[ "$out" != *"MAX            0"* && "$out" == *"POLL           1"* && "$out" == *"MIN_FREE_PCT   25"* ]]' "$out"
out="$("$HEAVY" config --json)"
check "config --json lists what the environment overrides" '[[ "$out" == *"\"env_overrides\":[\"RESERVE_CORES\",\"WARM_CORES\"]"* ]] && printf "%s" "$out" | JSONV' "$out"

echo "stuck holder"
# The machine is "busy" (HEAVY_TEST_BUSY=999), so only the MIN guarantee can admit a waiter. Thresholds are a couple
# of real seconds; waits poll for a condition with an upper bound instead of sleeping a fixed time. Sleep and clock
# jumps are imitated with HEAVY_TEST_SKEW. Notifications go to $HEAVY_HOME/notifications.test, never to macOS.
stuck_env() { export HEAVY_TEST_BUSY=${1:-999} HEAVY_MAX=${2:-8} HEAVY_MIN=1 HEAVY_STUCK_SECS=${3:-2} HEAVY_STUCK_POLL=${4:-1}; }
stuck_unset() { unset HEAVY_STUCK_SECS HEAVY_STUCK_POLL HEAVY_MIN HEAVY_MAX HEAVY_TEST_BUSY HEAVY_TEST_SKEW; }

fresh stuck-young
stuck_env 999 8 7200
"$HEAVY" sleep 6 & a=$!
waitfor '[[ $(starts) == 1 ]]' 50
"$HEAVY" true & b=$!
sleep 2.5
check "a job within the threshold still holds the MIN slot" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"

fresh stuck-over
stuck_env 999 8 0002   # a leading zero is a plain decimal
"$HEAVY" sleep 20 & a=$!
waitfor '[[ $(starts) == 1 ]]' 50
"$HEAVY" true & b=$!
check "a job past the threshold no longer counts towards MIN: the next one is admitted" 'waitfor "[[ \$(starts) == 2 ]]" 150' "started=$(starts)"
wait "$b" 2>/dev/null
out="$("$HEAVY" status)"
check "status marks the stuck job and shows how to stop it" '[[ "$out" == *"stuck: over 2s, not counted towards MIN"* && "$out" == *"kill -TERM $a"* ]]' "$out"
out="$("$HEAVY" status --json)"
check "status --json flags the stuck job" '[[ "$out" == *"\"stuck_secs\":2"* && "$out" == *"\"stuck\":true"* ]]' "$out"
kill -TERM "$a"; wait "$a" 2>/dev/null

fresh stuck-max
stuck_env 0 1 2
"$HEAVY" sleep 9 & a=$!
waitfor '[[ $(starts) == 1 ]]' 50
"$HEAVY" true & b=$!
waitfor '[[ "$("$HEAVY" status --json)" == *"\"stuck\":true"* ]]' 100
sleep 2
check "a stuck job still counts towards MAX" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
kill -TERM "$a"; wait "$a" 2>/dev/null

fresh stuck-off
stuck_env 999 8 0
"$HEAVY" sleep 7 & a=$!
waitfor '[[ $(starts) == 1 ]]' 50
"$HEAVY" true & b=$!
sleep 4
check "STUCK_SECS=0 turns it off: the job keeps the MIN slot however long it runs" '[[ $(starts) == 1 ]]' "started=$(starts)"
out="$("$HEAVY" status)"
check "STUCK_SECS=0 shows no stuck marker" '[[ "$out" != *"stuck:"* ]]' "$out"
kill -TERM "$b"; wait "$b" 2>/dev/null
wait "$a"
check "STUCK_SECS=0 never notifies" '[[ ! -e "$HEAVY_HOME/notifications.test" ]] && ! grep -q $'"'"'\tstuck pid='"'"' "$HEAVY_HOME/heavy.log"'

fresh stuck-notify
stuck_env 0 8 2
mkdir -p "$TMP/work dir"
n="$HEAVY_HOME/notifications.test"
( cd "$TMP/work dir" && exec "$HEAVY" sleep 8 ) & a=$!
check "the job is reported" 'waitfor "[[ -s \"$n\" ]]" 100' "no notification"
sleep 3.5   # a second report would have come by now (poll 1 s)
kid="$(pgrep -P "$a" | head -1)"
check "reported once, with the stop command" '[[ $(wc -l <"$n") -eq 1 && "$(cat "$n")" == HeavyLock$'"'"'\t'"'"'*"pid $a has run"*"kill -TERM $a"* ]]' "$(cat "$n" 2>/dev/null)"
check "the notification names the job process to KILL when TERM is ignored" '[[ -n "$kid" && "$(cat "$n")" == *"kill -KILL $kid"* ]]' "kid=$kid $(cat "$n" 2>/dev/null)"
check "the notification names the directory and command" '[[ "$(cat "$n")" == *"cwd $TMP/work dir"* && "$(cat "$n")" == *"sleep 8"* ]]' "$(cat "$n" 2>/dev/null)"
check "heavy.log gets exactly one stuck line" '[[ $(grep -c $'"'"'\tstuck pid='"'"'"$a" "$HEAVY_HOME/heavy.log") -eq 1 ]]' "$(cat "$HEAVY_HOME/heavy.log")"
wait "$a"; rc=$?
check "the job was not signalled (heavy never terminates it)" '[[ $rc == 0 && "$(grep -c "rc=0 " "$HEAVY_HOME/heavy.log")" == 1 ]]' "rc=$rc"
check "no marker or bookkeeping is left after the job ends" '[[ -z "$(ls "$HEAVY_HOME/stuck")" && -z "$(ls "$HEAVY_HOME/awake")" ]]' "stuck=$(ls "$HEAVY_HOME/stuck") awake=$(ls "$HEAVY_HOME/awake")"

fresh stuck-newline
stuck_env 0 8 2
nl="$TMP/nl"$'\n'"dir"; mkdir -p "$nl"
( cd "$nl" && exec "$HEAVY" sleep 5 ) & a=$!
check "a stuck line is logged for a directory with a newline in its name" 'waitfor "grep -q \$'"'"'\tstuck pid='"'"' \"$HEAVY_HOME/heavy.log\" 2>/dev/null" 100'
wait "$a"
check "newlines in cwd never split a log line" '! grep -qvE "^[0-9]{4}-[0-9]{2}-[0-9]{2} " "$HEAVY_HOME/heavy.log"' "$(cat "$HEAVY_HOME/heavy.log")"

fresh stuck-sleep
# 30 s of awake time is far beyond this test; a 2 h jump of the clock (sleep, resume) must not make the job look stuck
stuck_env 999 8 30 30
"$HEAVY" sleep 25 & a=$!
waitfor '[[ $(starts) == 1 ]]' 50
out="$(HEAVY_TEST_SKEW=7300 "$HEAVY" status --json)"; out="$(HEAVY_TEST_SKEW=7300 "$HEAVY" status --json)"
check "a 2 h clock jump forward is not run time" '[[ "$out" == *"\"stuck\":false"* ]]' "$out"
HEAVY_TEST_SKEW=7300 "$HEAVY" true & b=$!
sleep 2.5
check "a waiter that wakes after the jump is not admitted as if the job were stuck" '[[ $(starts) == 1 ]]' "started=$(starts)"
kill -TERM "$b"; wait "$b" 2>/dev/null
out="$(HEAVY_TEST_SKEW=-7300 "$HEAVY" status --json)"
check "a clock set back is not run time either" '[[ "$out" == *"\"stuck\":false"* ]]' "$out"
check "no notification came from the jumps" '[[ ! -e "$HEAVY_HOME/notifications.test" ]] && ! grep -q $'"'"'\tstuck pid='"'"' "$HEAVY_HOME/heavy.log"'
kill -TERM "$a"; wait "$a" 2>/dev/null

fresh stuck-wrapper
stuck_env 0 8 1
"$HEAVY" sh -c 'sleep 3; echo out; echo err >&2; exit 7' >"$TMP/o.txt" 2>"$TMP/e.txt"; rc=$?
check "exit code, stdout and stderr pass through unchanged while the watcher runs" '[[ $rc == 7 && "$(cat "$TMP/o.txt")" == out && "$(cat "$TMP/e.txt")" == err ]]' "rc=$rc out=$(cat "$TMP/o.txt") err=$(cat "$TMP/e.txt")"

fresh stuck-term
stuck_env 0 8 2 37
"$HEAVY" sleep 31 & a=$!
check "the watcher is running" 'waitfor "pgrep -qf \"^sleep 37\$\"" 50'
kill -TERM "$a"; wait "$a" 2>/dev/null; rc=$?
check "TERM leaves no watcher, watcher sleep or job behind" 'waitfor "! pgrep -qf \"^sleep 37\$\" && ! pgrep -qf \"^sleep 31\$\" && ! pgrep -qf \"bin/heavy sleep 31\"" 60' "rc=$rc $(pgrep -fl 'sleep 3[17]')"
pkill -f '^sleep 31$'; pkill -f '^sleep 37$'

fresh stuck-kill9
stuck_env 0 8 2 2
"$HEAVY" sleep 32 & a=$!
check "the watcher is running" 'waitfor "pgrep -qf \"^sleep 2\$\"" 50'
kill -KILL "$a"; wait "$a" 2>/dev/null
check "kill -9 on heavy ends its watcher even though the job lives on" 'waitfor "! pgrep -qf \"bin/heavy sleep 32\" && ! pgrep -qf \"^sleep 2\$\"" 100' "$(pgrep -fl 'sleep')"
check "the job was left alone" 'pgrep -qf "^sleep 32\$"'
pkill -f '^sleep 32$'
out="$("$HEAVY" echo after)"
check "a dead holder is still cleaned up and the queue moves on" '[[ "$out" == after && -z "$(ls "$HEAVY_HOME/holders")" && -z "$(ls "$HEAVY_HOME/awake" | grep -v "^$")" ]]' "out=$out holders=$(ls "$HEAVY_HOME/holders") awake=$(ls "$HEAVY_HOME/awake")"
stuck_unset

fresh stuck-config
out="$("$HEAVY" config --json)"
check "STUCK_SECS defaults to two hours" '[[ "$out" == *"\"STUCK_SECS\":7200"* ]]' "$out"
printf 'STUCK_SECS=0100\n' >"$HEAVY_CONFIG"
out="$("$HEAVY" config --json)"
check "a leading zero in the config file is decimal" '[[ "$out" == *"\"STUCK_SECS\":100"* ]]' "$out"
out="$(HEAVY_STUCK_SECS=08 "$HEAVY" config --json 2>&1)"
check "a leading zero in the environment is decimal (08 is not octal)" '[[ "$out" == *"\"STUCK_SECS\":8,"* || "$out" == *"\"STUCK_SECS\":8"* ]]' "$out"
out="$("$HEAVY" config set STUCK_SECS 007)"
check "config set normalises leading zeros" '[[ "$out" == "STUCK_SECS=7 "* ]]' "$out"
"$HEAVY" config set STUCK_SECS 0 >/dev/null
out="$("$HEAVY" config)"
check "config set accepts 0 (off) for STUCK_SECS" '[[ "$out" == *"STUCK_SECS     0"* ]]' "$out"
check "config set rejects a non-number for STUCK_SECS" '! "$HEAVY" config set STUCK_SECS soon 2>/dev/null'

echo "stop and snooze"
fresh stop
export HEAVY_STOP_WAIT=2
jsonf() { printf '%s' "$1" | plutil -extract "$2" raw -o - - 2>/dev/null; }
runkey() { "$HEAVY" status --json | plutil -extract "running.$1.key" raw -o - - 2>/dev/null; }
# start <name> <command...>: a job in the background; sets job (heavy's pid) and key once the command runs
start() {
  local name="$1"; shift
  rm -f "$TMP/$name.up"
  "$HEAVY" bash -c ': >"$1"; shift; "$@"' _ "$TMP/$name.up" "$@" >"$TMP/$name.out" 2>&1 & job=$!
  waitfor '[[ -f "$TMP/'"$name"'.up" ]]' 100
  key="$job-$(stat -f %m "$HEAVY_HOME/holders/h-$job" 2>/dev/null)"
}
gone() { [[ -z "$(ps -o stat= -p "$1" 2>/dev/null | grep -v '^Z')" ]]; }

start plain bash -c 'sleep 61 & echo $! >"'"$TMP"'/grand"; wait'
waitfor '[[ -s "$TMP/grand" ]]' 50; grand="$(cat "$TMP/grand")"
check "status gives the key stop takes, with no snooze" '[[ "$(runkey 0)" == "$key" && "$("$HEAVY" status --json)" == *"\"snoozedUntil\":null"* ]]'
out="$(HEAVY_LOCK_HELD=1 "$HEAVY" stop "$key" --json)"; rc=$?
wait "$job"; jrc=$?
check "stop ends the job" '[[ $rc == 0 && "$(jsonf "$out" result)" == stopped && "$(jsonf "$out" forced)" == false && "$(jsonf "$out" queued)" == false ]]' "rc=$rc $out"
check "what the job started is gone too" 'gone "$grand"'
check "the caller of a stopped job gets a failure" '[[ $jrc == 143 ]]' "jrc=$jrc"
check "the end is logged as stopped and a marker is kept for the history" 'grep -q "rc=143.* stopped=1 key=$key " "$HEAVY_HOME/heavy.log" && [[ -f "$HEAVY_HOME/stopped/$key" && -z "$(ls "$HEAVY_HOME/holders")" ]]' "$(cat "$HEAVY_HOME/heavy.log")"
out="$("$HEAVY" stop "$key" --json)"; rc=$?
check "a job that is gone is not found" '[[ $rc == 1 && "$(jsonf "$out" result)" == not-found && "$(jsonf "$out" error.code)" == NOT_FOUND ]]' "rc=$rc $out"

# a job that answers TERM by exiting successfully must still fail its caller
start polite bash -c 'trap "exit 0" TERM; while :; do sleep 0.2; done'
"$HEAVY" stop "$key" >/dev/null; rc=$?
wait "$job"; jrc=$?
check "a job that exits 0 on TERM is still a stopped failure" '[[ $rc == 0 && $jrc == 143 ]] && grep -q "rc=143.* stopped=1 key=$key " "$HEAVY_HOME/heavy.log"' "rc=$rc jrc=$jrc"

start stubborn bash -c 'trap "" TERM; echo $$ >"'"$TMP"'/stubborn.pid"; while :; do sleep 0.2; done'
waitfor '[[ -s "$TMP/stubborn.pid" ]]' 50
# shellcheck disable=SC2034  # read inside eval-ed check strings
stubborn="$(cat "$TMP/stubborn.pid")"
out="$("$HEAVY" stop "$key" --json)"; rc=$?
check "without --force a job that ignores TERM stays" '[[ $rc == 1 && "$(jsonf "$out" result)" == still-running && "$(jsonf "$out" error.code)" == STILL_RUNNING && "$(jsonf "$out" forced)" == false ]] && ! gone "$stubborn" && ! gone "$job"' "rc=$rc $out"
out="$("$HEAVY" stop "$key" --force --json)"; rc=$?
wait "$job"; jrc=$?
check "--force kills it after the wait" '[[ $rc == 0 && "$(jsonf "$out" result)" == stopped && "$(jsonf "$out" forced)" == true && $jrc != 0 ]] && gone "$stubborn"' "rc=$rc jrc=$jrc $out"
check "a forced stop leaves one end line, marked stopped, and no holder" '[[ $(grep -c "end .*key=$key " "$HEAVY_HOME/heavy.log") == 1 && -z "$(ls "$HEAVY_HOME/holders")" ]] && grep -q "stopped=1 key=$key " "$HEAVY_HOME/heavy.log"' "$(cat "$HEAVY_HOME/heavy.log")"

# the process heavy started ends on TERM while the one below it does not: heavy waits, and --force still finds it
# (a shell that runs its last command without exec, as bash 3.2 does in a list, makes any job look like this)
rm -f "$TMP/stubborn.pid"
start orphan bash -c 'bash -c "trap \"\" TERM; echo \$\$ >\"\$1\"; while :; do sleep 0.2; done" _ "$1" & wait' _ "$TMP/stubborn.pid"
waitfor '[[ -s "$TMP/stubborn.pid" ]]' 50
# shellcheck disable=SC2034  # read inside eval-ed check strings
stubborn="$(cat "$TMP/stubborn.pid")"
out="$("$HEAVY" stop "$key" --json)"; rc=$?
sleep 2
check "heavy stays while anything of a stopped job lives" '[[ $rc == 1 && "$(jsonf "$out" result)" == still-running && -d "$HEAVY_HOME/holders/h-$job" ]] && ! gone "$stubborn" && ! gone "$job"' "rc=$rc $out"
out="$("$HEAVY" stop "$key" --json)"; rc=$?
check "a second stop finds what lost its parent" '[[ $rc == 1 && "$(jsonf "$out" result)" == still-running ]] && ! gone "$job"' "rc=$rc $out"
out="$("$HEAVY" stop "$key" --force --json)"; rc=$?
wait "$job"; jrc=$?
check "--force clears it, and heavy then ends the job" '[[ $rc == 0 && "$(jsonf "$out" forced)" == true && $jrc == 143 && $(grep -c "end .*key=$key " "$HEAVY_HOME/heavy.log") == 1 && -z "$(ls "$HEAVY_HOME/holders")" ]] && gone "$stubborn"' "rc=$rc jrc=$jrc $out"

# heavy as the leader of its own process group (as from an interactive shell): the whole group goes, also orphans
rm -f "$TMP/grand"
set -m
"$HEAVY" bash -c '( sleep 62 & echo $! >"$1" ); sleep 63' _ "$TMP/grand" >/dev/null 2>&1 & job=$!
set +m
waitfor '[[ -s "$TMP/grand" ]]' 100
# shellcheck disable=SC2034  # read inside eval-ed check strings
grand="$(cat "$TMP/grand")"
key="$job-$(stat -f %m "$HEAVY_HOME/holders/h-$job")"
"$HEAVY" stop "$key" >/dev/null; rc=$?
wait "$job" 2>/dev/null
check "a group leader is stopped with its whole group" '[[ $rc == 0 ]] && gone "$grand"' "rc=$rc"

# a reused pid: the holder names a process that is not heavy, or one younger than the holder
sleep 64 & decoy=$!
mkdir -p "$HEAVY_HOME/holders/h-$decoy"; echo "$decoy" >"$HEAVY_HOME/holders/h-$decoy/pid"
key="$decoy-$(stat -f %m "$HEAVY_HOME/holders/h-$decoy")"
out="$("$HEAVY" stop "$key" --force --json)"; rc=$?
check "stop signals nothing that is not a heavy job" '[[ $rc == 1 && "$(jsonf "$out" result)" == not-a-heavy-job && "$(jsonf "$out" error.code)" == NOT_A_HEAVY_JOB ]] && kill -0 "$decoy"' "rc=$rc $out"
rm -rf "$HEAVY_HOME/holders/h-$decoy"
start young sleep 65
touch -t 202001010000 "$HEAVY_HOME/holders/h-$job"
old="$job-$(stat -f %m "$HEAVY_HOME/holders/h-$job")"
out="$("$HEAVY" stop "$old" --json)"; rc=$?
check "stop refuses a pid younger than the job it is said to be" '[[ $rc == 1 && "$(jsonf "$out" result)" == not-a-heavy-job ]] && kill -0 "$job"' "rc=$rc $out"
out="$("$HEAVY" stop "$key" --json)"; rc=$?
check "stop refuses a key with another start time" '[[ $rc == 1 && "$(jsonf "$out" result)" == not-found ]] && kill -0 "$job"' "rc=$rc $out"
"$HEAVY" stop "$old" >/dev/null 2>&1; kill -TERM "$job"; wait "$job" 2>/dev/null
kill "$decoy" 2>/dev/null; wait "$decoy" 2>/dev/null

out="$("$HEAVY" stop --json 2>&1)"; rc=$?
check "stop without a key is a usage error" '[[ $rc == 2 && "$(jsonf "$out" error.code)" == USAGE ]]' "rc=$rc $out"
out="$(env -u HEAVY_HOME "$HEAVY" stop 4242-1 --json)"; rc=$?
check "under HEAVY_TEST the real state directory is refused" '[[ $rc == 2 && "$(jsonf "$out" error.code)" == TEST_GUARD ]]' "rc=$rc $out"

export HEAVY_MAX=1
start holder sleep 66; holder=$job; hkey=$key
"$HEAVY" sleep 67 >/dev/null 2>&1 & waiter=$!
waitfor '[[ -n "$(ls "$HEAVY_HOME/queue")" ]]' 50
qkey="$("$HEAVY" status --json | plutil -extract queued.0.key raw -o - -)"
out="$("$HEAVY" snooze "$qkey" --json)"; rc=$?
check "a queued job cannot be snoozed" '[[ $rc == 1 && "$(jsonf "$out" error.code)" == NOT_RUNNING ]]' "rc=$rc $out"
out="$("$HEAVY" stop "$qkey" --json)"; rc=$?
wait "$waiter"; wrc=$?
check "stop cancels a queued job and says so" '[[ $rc == 0 && "$(jsonf "$out" result)" == stopped && "$(jsonf "$out" queued)" == true && $wrc == 143 && -z "$(ls "$HEAVY_HOME/queue")" ]] && kill -0 "$holder"' "rc=$rc wrc=$wrc $out"

# shellcheck disable=SC2034  # read inside eval-ed check strings
now="$(date +%s)"
out="$("$HEAVY" snooze "$hkey" --for 30m --json)"; rc=$?
# shellcheck disable=SC2034  # read inside eval-ed check strings
until_="$(jsonf "$out" snoozedUntil)"
check "snooze answers with its deadline" '[[ $rc == 0 && "$(jsonf "$out" result)" == snoozed ]] && (( until_ >= now + 1800 && until_ <= now + 1810 ))' "rc=$rc $out"
check "status shows the snooze" '[[ "$("$HEAVY" status --json)" == *"\"snoozedUntil\":$until_"* && "$("$HEAVY" status)" == *"snoozed: no stuck reminder"* ]]' "$("$HEAVY" status --json)"
"$HEAVY" snooze "$hkey" >/dev/null
check "snooze lasts an hour by default" '(( $(cat "$HEAVY_HOME/snooze/$hkey") >= now + 3600 ))'
out="$("$HEAVY" snooze "$hkey" --for soon --json)"; rc=$?
check "snooze rejects a bad duration" '[[ $rc == 2 && "$(jsonf "$out" error.code)" == USAGE ]] && ! "$HEAVY" snooze "$hkey" --for 0 2>/dev/null && ! "$HEAVY" snooze "$hkey" --for 2>/dev/null' "rc=$rc $out"
"$HEAVY" stop "$hkey" >/dev/null; wait "$holder" 2>/dev/null
check "the snooze goes with the job" '[[ -z "$(ls "$HEAVY_HOME/snooze")" ]]'
unset HEAVY_MAX

# past STUCK_SECS: silent while snoozed, reported once the snooze is over
export HEAVY_STUCK_SECS=2 HEAVY_STUCK_POLL=1
start quiet sleep 68
"$HEAVY" snooze "$key" --for 8s >/dev/null
sleep 5
check "a snoozed job is not reported" '! grep -q "stuck pid=$job " "$HEAVY_HOME/heavy.log"' "$(cat "$HEAVY_HOME/heavy.log")"
check "it is reported after the snooze" 'waitfor "grep -q \"stuck pid=$job \" \"$HEAVY_HOME/heavy.log\"" 100' "$(cat "$HEAVY_HOME/heavy.log")"
"$HEAVY" stop "$key" >/dev/null; wait "$job" 2>/dev/null
unset HEAVY_STUCK_SECS HEAVY_STUCK_POLL HEAVY_STOP_WAIT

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
check "plist keeps the sampler out of the background band, where an overloaded machine starves it" '[[ "$(plutil -extract ProcessType raw "$plist")" == Standard ]]'
check "plist hands HEAVY_HOME to the daemon" '[[ "$(plutil -extract EnvironmentVariables.HEAVY_HOME raw "$plist")" == "$HEAVY_HOME" ]]'
check "plist logs into the state directory" '[[ "$(plutil -extract StandardOutPath raw "$plist")" == "$HEAVY_HOME/heavyd.log" ]]'
check "install boots out then bootstraps the job" '[[ "$(sed -n 2p "$TMP/launchctl.calls")" == "bootout gui/0000/io.github.fantasywind.heavylock.heavyd" && "$(sed -n 3p "$TMP/launchctl.calls")" == "bootstrap gui/0000 $plist" ]]' "$(cat "$TMP/launchctl.calls")"
: >"$TMP/busy"; "$HEAVY" daemon install >/dev/null 2>&1; rc=$?
check "install tries again while launchd is still removing the old job" '[[ $rc == 0 && ! -f "$TMP/busy" && -f "$TMP/loaded" ]]' "rc=$rc"
check "install leaves the real LaunchAgents directory alone" '[[ "$(ls "$HOME/Library/LaunchAgents" 2>/dev/null | grep -E "lilas|heavy|waitboard")" == "$la_before" ]]'
: >"$TMP/launchctl.calls"; : >"$TMP/busy"; before="$(cat "$plist")"
out="$("$HEAVY" daemon restart --json 2>&1)"; rc=$?
check "restart boots out, waits for launchd and keeps the plist" '[[ $rc == 0 && "$out" == *"\"result\":\"restarted\""* && ! -f "$TMP/busy" && -f "$TMP/loaded" && "$(cat "$plist")" == "$before" && "$(head -1 "$TMP/launchctl.calls")" == "bootout gui/0000/io.github.fantasywind.heavylock.heavyd" && $(grep -c "^bootstrap" "$TMP/launchctl.calls") == 2 ]]' "rc=$rc $out $(cat "$TMP/launchctl.calls")"
out="$(HEAVY_LAUNCHCTL=/bin/launchctl "$HEAVY" daemon restart --json 2>&1)"; rc=$?
check "restart refuses the real launchctl under HEAVY_TEST" '[[ $rc == 2 && "$out" == *"\"code\":\"TEST_GUARD\""* ]]' "rc=$rc $out"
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
out="$("$HEAVY" daemon restart --json 2>&1)"; rc=$?
check "restart without an installed daemon says so" '[[ $rc == 1 && "$out" == *"\"code\":\"DAEMON_NOT_INSTALLED\""* ]]' "rc=$rc $out"
out="$(HEAVY_HEAVYD="$TMP/missing" "$HEAVY" daemon install 2>&1)"; rc=$?
check "install fails cleanly when heavyd is missing" '[[ $rc == 1 && ! -e "$plist" ]]' "rc=$rc $out"
# a cask layout: bin/heavy is a (relative or absolute) link into HeavyLock.app/Contents/Resources/bin, heavyd sits in Contents/MacOS
app="$TMP/cask/HeavyLock.app/Contents"; mkdir -p "$app/Resources/bin" "$app/MacOS" "$TMP/cask/brewbin"
cp "$HEAVY" "$app/Resources/bin/heavy"; cp "$TMP/heavyd" "$app/MacOS/heavyd"
ln -s "../HeavyLock.app/Contents/Resources/bin/heavy" "$TMP/cask/brewbin/heavy-rel"
ln -s "$app/Resources/bin/heavy" "$TMP/cask/brewbin/heavy-abs"
unset HEAVY_HEAVYD
for l in heavy-rel heavy-abs; do
  out="$(cd / && "$TMP/cask/brewbin/$l" daemon install 2>&1)"; rc=$?
  check "install finds heavyd in the app bundle through the $l link" '[[ $rc == 0 && "$(plutil -extract ProgramArguments.0 raw "$plist")" == "$(cd "$app/MacOS" && pwd -P)/heavyd" ]]' "rc=$rc $out"
  check "the $l plist keeps the label and logs into the state directory" '[[ "$(plutil -extract Label raw "$plist")" == io.github.fantasywind.heavylock.heavyd && "$(plutil -extract StandardOutPath raw "$plist")" == "$HEAVY_HOME/heavyd.log" ]]'
  "$HEAVY" daemon uninstall >/dev/null 2>&1
done
export HEAVY_HEAVYD="$TMP/heavyd"
check "the real LaunchAgents directory is unchanged after the daemon tests" '[[ "$(ls "$HOME/Library/LaunchAgents" 2>/dev/null | grep -E "lilas|heavy|waitboard")" == "$la_before" ]]'
unset HEAVY_HEAVYD

echo "session record"
fresh session
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_TEST_PRESSURE=1 HEAVY_TEST_FREE=90
export CLAUDE_CONFIG_DIR="$TMP/session-claude"
sdir="$CLAUDE_CONFIG_DIR/sessions"
mkdir -p "$sdir"
sid=00000000-0000-4000-8000-000000000001
# <file name> <session id> <name as JSON string body> [nameSource]
sfile() { printf '{"sessionId":"%s","name":"%s","nameSource":"%s"}' "$2" "$3" "${4:-user}" >"$sdir/$1.json"; }
# runs one job and prints the two lines the holder had for it
held() { "$HEAVY" sh -c 'sed -n 1,2p "$HEAVY_HOME"/holders/*/session' 2>&1; }
last_start() { grep $'\tstart' "$HEAVY_HOME/heavy.log" | tail -1; }

out="$(held)"
check "without a session id the record is empty (not started by Claude Code)" '[[ "$out" == "" && "$(last_start)" == *" session= session_name= cwd="* ]]' "$out"

export CLAUDE_CODE_SESSION_ID="$sid" CLAUDE_PID=4242
sfile 4242 "$sid" "Payment flow"
out="$(held)"
check "the session file of CLAUDE_PID names the job" '[[ "$out" == "$sid"$'"'"'\n'"'"'"Payment flow" ]]' "$out; plutil: $(/usr/bin/plutil -extract name raw -expect string -o - - <"$sdir/4242.json" 2>&1; echo "rc=$?")"
check "the start line carries the session, name percent-encoded" '[[ "$(last_start)" == *" session=$sid session_name=Payment%20flow cwd="* ]]' "$(last_start)"

sfile 4242 other-session "Somebody else"
sfile 5151 "$sid" "Found by id"
out="$(held)"
check "a CLAUDE_PID file of another session is not used; the id is looked up instead" '[[ "$out" == *$'"'"'\n'"'"'"Found by id" ]]' "$out"
rm "$sdir/5151.json"
out="$(held)"
check "no file of this session: the id is kept without a name" '[[ "$out" == "$sid" ]]' "$out"
CLAUDE_PID='../x' sfile 5151 "$sid" "Found by id"
out="$(CLAUDE_PID='not-a-number' held)"
check "a CLAUDE_PID that is not a number is ignored" '[[ "$out" == *"Found by id" ]]' "$out"
sfile 5252 "$sid" "Twice"
out="$(held)"
check "two files with the id: no name is guessed" '[[ "$out" == "$sid" ]]' "$out"
rm "$sdir/5151.json" "$sdir/5252.json"

sfile 4242 "$sid" "folder name" derived
out="$(held)"
check "a derived name counts as no name" '[[ "$out" == "$sid" ]]' "$out"

sfile 4242 "$sid" 'a b cwd=/x rc=9 \"q\" 50%\nnext\tcol\u0001'
out="$(held)"
check "control characters are removed from the name" '[[ "$out" == "$sid"$'"'"'\n'"'"'"a b cwd=/x rc=9 \"q\" 50%nextcol" ]]' "$out"
line="$(last_start)"
check "a hostile name cannot add fields to the log line" '[[ "$line" == *" session_name=a%20b%20cwd%3D/x%20rc%3D9%20%22q%22%2050%25nextcol cwd=$PWD cmd="* ]]' "$line"
out="$("$HEAVY" events --json)"
check "events --json still finds cwd and cmd" '[[ "$out" == *"\"cwd\":\"$PWD\""* ]] && printf "%s" "$out" | JSONV' "$out"

long=""; for _ in $(seq 1 130); do long="${long}中"; done
sfile 4242 "$sid" "$long"
out="$(LC_ALL=C "$HEAVY" sh -c 'sed -n 2p "$HEAVY_HOME"/holders/*/session')"
check "a long name is cut at 120 characters, not bytes, in the C locale" '[[ "$(printf "%s" "$out" | LC_ALL=en_US.UTF-8 wc -m | tr -d " ")" == 120 && "$(printf "%s" "$out" | wc -c | tr -d " ")" == 360 ]]' "bytes=$(printf "%s" "$out" | wc -c)"

# the sessions directory also holds key files. A fifo would block whoever opens it.
sfile 4242 "$sid" "Keys stay shut"
mkfifo "$sdir/4242.key" "$sdir/zz.key"
CLAUDE_PID=1 "$HEAVY" sh -c 'sed -n 2p "$HEAVY_HOME"/holders/*/session' >"$TMP/key.out" 2>&1 & a=$!
opened=0
waitfor '! kill -0 "$a" 2>/dev/null' 80 || { opened=1; kill "$a"; : >"$sdir/4242.key" & : >"$sdir/zz.key" & }
wait "$a" 2>/dev/null
check "key files are never opened" '[[ $opened == 0 && "$(cat "$TMP/key.out")" == "Keys stay shut" ]]' "opened=$opened $(cat "$TMP/key.out")"
rm -f "$sdir"/*.key

# one plutil run reads the record: a null beside the name, several lines and quotes in it change nothing
printf '{"sessionId":"%s","name":"two\\nlines \\"q\\"","extra":null,"nested":{"name":"inner"},"nameSource":"user"}' "$sid" >"$sdir/4242.json"
out="$(CLAUDE_PID=4242 "$HEAVY" sh -c 'sed -n 2p "$HEAVY_HOME"/holders/*/session')"
check "a record with nulls, nesting, newlines and quotes is read" '[[ "$out" == "twolines \"q\"" ]]' "$out"
# a fifo named like a session file would block the search for the id
sfile 4242 "$sid" "Past the fifo"
mkfifo "$sdir/aa.json"
CLAUDE_PID=1 "$HEAVY" sh -c 'sed -n 2p "$HEAVY_HOME"/holders/*/session' >"$TMP/fifo.out" 2>&1 & a=$!
opened=0
waitfor '! kill -0 "$a" 2>/dev/null' 80 || { opened=1; kill "$a"; : >"$sdir/aa.json" & }
wait "$a" 2>/dev/null
check "a fifo among the session files is skipped" '[[ $opened == 0 && "$(cat "$TMP/fifo.out")" == "Past the fifo" ]]' "opened=$opened $(cat "$TMP/fifo.out")"
rm -f "$sdir/aa.json"

# the state directory is private, and what is made in it; the command that runs keeps its own umask
modes='cd "$HEAVY_HOME" && stat -f "%Lp %N" . holders queue prio awake holders/* holders/*/* awake/*'
for mask in 022 002; do
  out="$(umask $mask; HEAVY_HOME="$TMP/private-$mask/state" "$HEAVY" sh -c "umask; : >\"$TMP/made-$mask\"; $modes")"
  check "the command keeps umask $mask" '[[ "$(sed -n 1p <<<"$out")" == 0$mask && "$(stat -f %Lp "$TMP/made-$mask")" == $(printf %o $(( 0666 & ~0$mask ))) ]]' "$out"
  check "everything in a new state directory is the owner's only (umask $mask)" '[[ $(grep -c . <<<"$out") -ge 12 ]] && ! sed 1d <<<"$out" | grep -qvE "^[0-7]00 "' "$out"
done
mkdir -p "$TMP/wide/state"; chmod 755 "$TMP/wide" "$TMP/wide/state"
HEAVY_HOME="$TMP/wide/state" "$HEAVY" true
check "a wider state directory is narrowed, its parent is not" '[[ "$(stat -f %Lp "$TMP/wide/state")" == 700 && "$(stat -f %Lp "$TMP/wide")" == 755 ]]' "$(stat -f %Lp "$TMP/wide/state" "$TMP/wide")"
mkdir -p "$TMP/no-chmod" "$TMP/kept"; chmod 755 "$TMP/kept"
printf '#!/bin/sh\nexit 1\n' >"$TMP/no-chmod/chmod"; /bin/chmod +x "$TMP/no-chmod/chmod"
out="$(PATH="$TMP/no-chmod:$PATH" HEAVY_HOME="$TMP/kept" "$HEAVY" sh -c 'echo ran; exit 7' 2>"$TMP/err")"; rc=$?
check "a directory that cannot be narrowed changes nothing for the command" '[[ "$out" == ran && $rc == 7 && ! -s "$TMP/err" && "$(stat -f %Lp "$TMP/kept")" == 755 ]]' "rc=$rc $(cat "$TMP/err")"

# the names heavy uses for itself must not leak into the command's exported variables
names=(SESSION_ID SESSION_NAME SAFE_CMD F_ID F_NAME F_SOURCE REDACT_HINT)
show='for n in SESSION_ID SESSION_NAME SAFE_CMD F_ID F_NAME F_SOURCE REDACT_HINT; do printenv "$n"; done'
out="$(for n in "${names[@]}"; do export "$n=mine-$n"; done; CLAUDE_CODE_SESSION_ID="$sid" "$HEAVY" sh -c "$show")"
check "exported variables reach the command unchanged" '[[ "$out" == "$(printf "mine-%s\n" "${names[@]}")" ]]' "$out"

# whatever goes wrong while reading, the command runs as before
for broken in 'garbage{' '[1,2]' ''; do
  printf '%s' "$broken" >"$sdir/4242.json"
  out="$("$HEAVY" sh -c 'echo ran; exit 7' 2>"$TMP/err")"; rc=$?
  check "a session file holding '$broken' changes nothing for the command" '[[ "$out" == ran && $rc == 7 && ! -s "$TMP/err" ]]' "rc=$rc $(cat "$TMP/err")"
done
rm -rf "$sdir"
out="$("$HEAVY" sh -c 'echo ran; exit 7' 2>"$TMP/err")"; rc=$?
check "no sessions directory changes nothing for the command" '[[ "$out" == ran && $rc == 7 && ! -s "$TMP/err" ]]' "rc=$rc $(cat "$TMP/err")"
out="$(CLAUDE_CODE_SESSION_ID='bad id/..' held)"
check "a malformed session id is treated as none" '[[ -z "$out" ]]' "$out"

mkdir -p "$sdir"; sfile 4242 "$sid" "Queue name"
"$HEAVY" sh -c 'stat -f %m "$HEAVY_HOME"/holders/*/ >"$HEAVY_HOME/mtime"; sleep 3' & a=$!
waitfor '[[ -s "$HEAVY_HOME/mtime" ]]' 50
HEAVY_MAX=1 "$HEAVY" true two & b=$!
sleep 1.3
t="$(ls "$HEAVY_HOME/queue")"
q="$(cat "$HEAVY_HOME/queue/$t")"
check "a ticket keeps line 1 and adds the session, directory and command" '[[ "$(sed -n 1p <<<"$q")" == "v2 "* && "$q" == *$'"'"'\nsession='"'"'"$sid"$'"'"'\nsession_name=Queue%20name\ncwd='"'"'"$PWD"$'"'"'\ncmd=true two'"'"' ]]' "$q"
HEAVY_MAX=1 "$HEAVY" printf '%s' $'x\ny' >"$TMP/nl.out" & c=$!
sleep 1.3
t2="$(cd "$HEAVY_HOME/queue" && echo *-"$(printf %07d "$c")")"
check "a newline in the command stays on the cmd line of the ticket" '[[ "$(sed -n 5p "$HEAVY_HOME/queue/$t2")" == "cmd=printf %s x y" && $(wc -l <"$HEAVY_HOME/queue/$t2") -eq 5 ]]' "$(cat "$HEAVY_HOME/queue/$t2")"
# a ticket as heavy 0.3.2 wrote it (one line) next to new ones
printf '%s\n' "$(sed -n 1p "$HEAVY_HOME/queue/$t")" >"$HEAVY_HOME/queue/$t"
check "bump works with an old one-line ticket next to new ones" '"$HEAVY" bump "$c" >/dev/null && "$HEAVY" bump "$b" >/dev/null'
"$HEAVY" cancel "$b" >/dev/null; rc_cancel=$?
wait "$b" 2>/dev/null
check "cancel works with an old one-line ticket" '[[ $rc_cancel == 0 ]]'
"$HEAVY" cancel "$c" >/dev/null
# shellcheck disable=SC2034  # read inside the eval-ed check string
rc_cancel=$?
wait "$c" 2>/dev/null
check "cancel works with a ticket carrying the new lines" '[[ $rc_cancel == 0 && ! -s "$TMP/nl.out" ]]'
wait "$a"
key="$(sed -n 's/.* key=\([0-9-]*\) .*/\1/p' <<<"$(grep $'\tstart' "$HEAVY_HOME/heavy.log" | tail -1)")"
check "the log key is the pid and the start time of the holder, the sampler's key" '[[ "$key" == "$a-$(cat "$HEAVY_HOME/mtime")" ]]' "key=$key mtime=$(cat "$HEAVY_HOME/mtime")"
check "the end line carries the same key before cmd" '[[ "$(grep $'"'"'\tend '"'"' "$HEAVY_HOME/heavy.log" | tail -1)" == *" rc=0 key=$key cmd="* ]]'
"$HEAVY" sleep 20 & a=$!
waitfor '[[ -n "$(ls "$HEAVY_HOME/holders")" ]]' 50
sleep 0.5
kill -TERM "$a"; wait "$a" 2>/dev/null
check "the end line of a terminated job carries its key" '[[ "$(tail -1 "$HEAVY_HOME/heavy.log")" == *"rc=143(TERM) key=$a-"*" cmd=sleep 20" ]]' "$(tail -1 "$HEAVY_HOME/heavy.log")"
unset CLAUDE_CODE_SESSION_ID CLAUDE_PID
export CLAUDE_CONFIG_DIR="$TMP/claude"

echo "query commands"
fresh query
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
export HEAVY_LAUNCH_AGENTS_DIR="$TMP/query-agents"
mkdir -p "$TMP/query-home" "$TMP/fake bin" "$HEAVY_LAUNCH_AGENTS_DIR"
# a stand-in heavyd of the given version that records how it was called
fake_heavyd() {
  printf '#!/bin/sh\necho "$*" >>"%s"\nif [ "$1" = --version ]; then echo "heavyd %s"; exit 0; fi\necho "ran: $*"; exit 7\n' "$TMP/heavyd.calls" "$2" >"$1"
  chmod +x "$1"
}
fake_heavyd "$TMP/fake bin/new" 0.5.0
fake_heavyd "$TMP/fake bin/old" 0.3.2
fake_heavyd "$TMP/fake bin/future" 1.0.0
# HOME without ~/.local/bin/heavyd, so only what the test names is found
q() { HOME="$TMP/query-home" "$HEAVY" "$@"; }

for c in stats history show; do
  : >"$TMP/heavyd.calls"
  out="$(HEAVY_HEAVYD="$TMP/fake bin/new" q "$c" --json --range "1h x")"; rc=$?
  check "$c is handed to heavyd query with its arguments and exit status" '[[ $rc == 7 && "$out" == "ran: query $c --json --range 1h x" ]]' "rc=$rc $out"
  : >"$TMP/heavyd.calls"
  out="$(HEAVY_HEAVYD="$TMP/fake bin/old" q "$c" --json)"; rc=$?
  check "$c refuses an older heavyd and never runs it with query" '[[ $rc == 69 && "$out" == "$(cat "$ROOT/app/Tests/Fixtures/cli/error-heavyd-outdated.json")" && "$(cat "$TMP/heavyd.calls")" == --version ]]' "rc=$rc $out calls=$(cat "$TMP/heavyd.calls")"
  : >"$TMP/heavyd.calls"
  out="$(HEAVY_LOCK_HELD=1 HEAVY_HEAVYD="$TMP/fake bin/future" q "$c" --json)"
  check "$c is a subcommand inside another heavy too" '[[ "$out" == "ran: query $c --json" ]]' "$out"
done
out="$(q stats --json --range now)"; rc=$?
check "without any heavyd the error is JSON" '[[ $rc == 69 && "$out" == *"\"code\":\"HEAVYD_MISSING\""* ]] && printf "%s" "$out" | JSONV' "rc=$rc $out"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>ProgramArguments</key><array><string>%s</string></array></dict></plist>\n' "$TMP/fake bin/new" \
  >"$HEAVY_LAUNCH_AGENTS_DIR/io.github.fantasywind.heavylock.heavyd.plist"
out="$(q history --json)"
check "heavyd is found through the launch agent" '[[ "$out" == "ran: query history --json" ]]' "$out"
mkdir -p "$TMP/named"
printf '#!/bin/sh\necho "program %s $*"\n' stats >"$TMP/named/stats"; chmod +x "$TMP/named/stats"
out="$(PATH="$TMP/named:$PATH" q -- stats now)"
check "heavy -- stats still runs a program of that name" '[[ "$out" == "program stats now" ]]' "$out"

export CLAUDE_CODE_SESSION_ID=00000000-0000-4000-8000-000000000009 CLAUDE_PID=909 CLAUDE_CONFIG_DIR="$TMP/query-claude"
mkdir -p "$CLAUDE_CONFIG_DIR/sessions"
printf '{"sessionId":"%s","name":"Status 100%% check","nameSource":"user"}' "$CLAUDE_CODE_SESSION_ID" >"$CLAUDE_CONFIG_DIR/sessions/909.json"
export HEAVY_MAX=1
"$HEAVY" sh -c 'sleep 5' TOKEN=ghp_running & a=$!
waitfor '[[ $(starts) == 1 ]]' 50
"$HEAVY" true --password hunter2 https://me:pw@example.com/x & b=$!
sleep 1.3
out="$("$HEAVY" status --json)"
check "status --json names the key and session of running and queued jobs" '[[ "$out" == *"\"key\":\"$a-"*"\"session_id\":\"$CLAUDE_CODE_SESSION_ID\",\"session_name\":\"Status 100% check\""*"\"queued\":[{\"pid\":$b,"*"\"key\":\"queue-$b-"*"\"cwd\":\"$PWD\""*"\"session_name\":\"Status 100% check\"}]"* ]] && printf "%s" "$out" | JSONV' "$out"
check "status --json hides secrets in commands" '[[ "$out" != *ghp_running* && "$out" != *hunter2* && "$out" != *me:pw* && "$out" == *"TOKEN=•••"* && "$out" == *"--password ••• https://•••@example.com/x"* ]]' "$out"
# a ticket as heavy 0.3.2 wrote it
t="$HEAVY_HOME/queue/$(ls "$HEAVY_HOME/queue")"
printf '%s\n' "$(sed -n 1p "$t")" >"$t"
out="$("$HEAVY" status --json)"
check "an old ticket has nulls" '[[ "$out" == *"\"cwd\":null,\"cmd\":null,\"session_id\":null,\"session_name\":null}]"* ]] && printf "%s" "$out" | JSONV' "$out"
wait "$a" "$b"
out="$("$HEAVY" events --json)"
check "events --json hides secrets" '[[ "$out" != *ghp_running* && "$out" != *hunter2* && "$out" != *me:pw* ]] && printf "%s" "$out" | JSONV' "$out"
check "the log holds the redacted command and is readable by the owner only" '! grep -qE "hunter2|ghp_running|me:pw" "$HEAVY_HOME/heavy.log" && grep -q "password •••" "$HEAVY_HOME/heavy.log" && [[ "$(stat -f %Lp "$HEAVY_HOME/heavy.log")" == 600 ]]' "$(cat "$HEAVY_HOME/heavy.log")"
"$HEAVY" printf 'colour\033[0m' >/dev/null
out="$("$HEAVY" events --json)"
check "a control character in a command keeps the JSON valid" 'printf "%s" "$out" | JSONV'
unset CLAUDE_CODE_SESSION_ID CLAUDE_PID HEAVY_MAX
export CLAUDE_CONFIG_DIR="$TMP/claude"

echo "redaction"
cases="$ROOT/app/Tests/Fixtures/redaction-cases.tsv"
json() { /usr/bin/perl -MJSON::PP -e 'local $/; my $j = decode_json(scalar <STDIN>); binmode STDOUT, ":utf8"; print "$_->{cmd}\n" for @$j'; }
# argv cases: run for real, then read what was stored
fresh redact-argv
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
: >"$TMP/argv.expected"
while IFS=$'\t' read -r kind input expected; do
  [[ "$kind" == argv ]] || continue
  IFS=$'\x1f' read -r -a words <<<"${input//␟/$'\x1f'}"
  "$HEAVY" "${words[@]}"
  printf '%s\n' "$expected" >>"$TMP/argv.expected"
done <"$cases"
sed -n 's/^.*'$'\t''start .* cmd=//p' "$HEAVY_HOME/heavy.log" >"$TMP/argv.got"
check "stored commands hide exactly the secret arguments ($(wc -l <"$TMP/argv.expected" | tr -d ' ') cases)" 'diff "$TMP/argv.expected" "$TMP/argv.got" >"$TMP/diff"' "$(diff "$TMP/argv.expected" "$TMP/argv.got" | head -12)"
# flat cases: as an older heavy logged them, read through events --json
fresh redact-flat
awk -F'\t' '$1 == "flat" { printf "2026-01-01 00:00:00\tstart pid=1 wait=0s cwd=/w cmd=%s\n", $2 }' "$cases" >"$TMP/flat.log"
awk -F'\t' '$1 == "flat" { print $3 }' "$cases" >"$TMP/flat.expected"
mkdir -p "$HEAVY_HOME"; cp "$TMP/flat.log" "$HEAVY_HOME/heavy.log"
"$HEAVY" events --json --limit 1000 | json >"$TMP/flat.got"
check "events --json applies the same rules to old lines ($(wc -l <"$TMP/flat.expected" | tr -d ' ') cases)" 'diff "$TMP/flat.expected" "$TMP/flat.got" >/dev/null' "$(diff "$TMP/flat.expected" "$TMP/flat.got" | head -12)"

# the rules of several tools add up: the order the tools are named in changes nothing
eval "$(sed -n '/^redact_perl() {$/,/^PERL$/p' "$HEAVY"; echo '}')"
orders() {   # orders "<chosen>" <left...>: every order of the names
  local chosen="$1" name other rest; shift
  if (( $# == 0 )); then printf '%s\n' "${chosen# }"; return; fi
  for name in "$@"; do
    rest=()
    for other in "$@"; do [[ "$other" == "$name" ]] || rest+=("$other"); done
    orders "$chosen $name" ${rest[@]+"${rest[@]}"}
  done
}
for set in "curl mysql sshpass redis-cli|-phunterb -uab:cd -bk=v -a zz -p qq -u ef:gh end" \
           "curl mysql vault config|login tok1 set x_password tok2 -phunterb -u ab:cd end"; do
  tail="${set#*|}"
  : >"$TMP/argv.orders"; : >"$TMP/flat.orders"
  read -r -a names <<<"${set%%|*}"
  read -r -a words <<<"$tail"
  while read -r head; do
    read -r -a tools <<<"$head"
    out="$(redact_perl argv "${tools[@]}" "${words[@]}")"; printf '%s\n' "${out#"$head "}" >>"$TMP/argv.orders"
    out="$(printf '%s' "$head $tail" | redact_perl text)"; printf '%s\n' "${out#"$head "}" >>"$TMP/flat.orders"
  done < <(orders "" "${names[@]}")
  got="$(sort -u "$TMP/argv.orders"; sort -u "$TMP/flat.orders")"
  check "the order of the tool names changes nothing (${set%%|*})" '[[ $(wc -l <"$TMP/argv.orders") -eq 24 && $(sort -u "$TMP/argv.orders" | wc -l) -eq 1 && $(sort -u "$TMP/flat.orders" | wc -l) -eq 1 ]] && ! grep -qE "hunterb|ab:cd|ef:gh|k=v|tok1|tok2|zz" <<<"$got"' "$got"
done

fresh redact-run
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
printf '#!/bin/sh\nfor a; do printf "[%%s]" "$a"; done\n' >"$TMP/argdump"; chmod +x "$TMP/argdump"
out="$("$HEAVY" "$TMP/argdump" --password 'two words' 'TOKEN=a b' -H 'Cookie: x=1; y=2')"
check "the command that runs gets its arguments unchanged" '[[ "$out" == "[--password][two words][TOKEN=a b][-H][Cookie: x=1; y=2]" ]]' "$out"
check "and nothing of them is stored" '! grep -qE "two words|a b|x=1" "$HEAVY_HOME/heavy.log"' "$(cat "$HEAVY_HOME/heavy.log")"
out="$("$HEAVY" sh -c 'cat "$HEAVY_HOME"/holders/*/cmd' --token s3cr3t)"
check "the holder is redacted while the job runs" '[[ "$out" == *"--token •••" && "$out" != *s3cr3t* ]]' "$out"
# without perl nothing of a suspicious command is stored, and it still runs
sed 's#/usr/bin/perl /dev/fd/3#/nonexistent/perl /dev/fd/3#' "$HEAVY" >"$TMP/heavy-noperl"; chmod +x "$TMP/heavy-noperl"
fresh redact-noperl
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
out="$("$TMP/heavy-noperl" "$TMP/argdump" --token s3cr3t 2>"$TMP/err")"; rc=$?
check "when redaction fails only the program name is stored and the command still runs" '[[ $rc == 0 && "$out" == "[--token][s3cr3t]" && ! -s "$TMP/err" ]] && grep -q "cmd=argdump •••" "$HEAVY_HOME/heavy.log" && ! grep -q s3cr3t "$HEAVY_HOME/heavy.log"' "rc=$rc $(cat "$TMP/err" "$HEAVY_HOME/heavy.log")"
export HEAVY_AGENT_MODE=enforce
printf '{"tool_input":{"command":"API_KEY=s3cr3t pnpm test"}}' | "$HEAVY" hook pre >/dev/null
check "the hook log line is redacted" 'grep -q "action=deny.*API_KEY=•••" "$HEAVY_HOME/heavy.log" && ! grep -q s3cr3t "$HEAVY_HOME/heavy.log"'
unset HEAVY_AGENT_MODE HEAVY_MAX HEAVY_TEST_BUSY

echo "log times"
fresh zones
export HEAVY_TEST_BUSY=0 HEAVY_MAX=8
before=$(date +%s)
TZ=Pacific/Kiritimati "$HEAVY" true
TZ=Pacific/Honolulu "$HEAVY" sleep 20 & a=$!
waitfor '[[ -n "$(ls "$HEAVY_HOME/holders")" ]]' 50
sleep 0.5
kill -TERM "$a"; wait "$a" 2>/dev/null
printf '{"tool_input":{"command":"pnpm test"}}' | TZ=UTC HEAVY_AGENT_MODE=enforce "$HEAVY" hook pre >/dev/null
after=$(date +%s)
# every imported line says when it was written, whatever the time zone of its first column
stamped=0
while IFS= read -r line; do
  head="${line%% cwd=*}"; head="${head%% cmd=*}"
  [[ "$head" =~ \ at=([0-9]+)\  ]] && (( BASH_REMATCH[1] >= before && BASH_REMATCH[1] <= after )) && stamped=$((stamped + 1))
done <"$HEAVY_HOME/heavy.log"
check "start, end and hook lines carry the epoch before cwd and cmd" '[[ $stamped == 5 ]]' "stamped=$stamped $(cat "$HEAVY_HOME/heavy.log")"
unset HEAVY_MAX HEAVY_TEST_BUSY

# the real sampler and queries, when a build of heavyd is named (HEAVY_E2E_HEAVYD=app/.build/debug/heavyd)
if [[ -n "${HEAVY_E2E_HEAVYD:-}" ]]; then
  echo "end to end with $HEAVY_E2E_HEAVYD"
  fresh e2e
  e2e_dir="$(cd "$(dirname "$HEAVY_E2E_HEAVYD")" && pwd)"
  export HEAVY_TEST_BUSY=0 HEAVY_MAX=8 HEAVY_HEAVYD="$e2e_dir/${HEAVY_E2E_HEAVYD##*/}"
  export CLAUDE_CODE_SESSION_ID=00000000-0000-4000-8000-00000000000e CLAUDE_PID=909 CLAUDE_CONFIG_DIR="$TMP/query-claude"
  printf '{"sessionId":"%s","name":"End to end","nameSource":"user"}' "$CLAUDE_CODE_SESSION_ID" >"$CLAUDE_CONFIG_DIR/sessions/909.json"
  mkdir -p "$HEAVY_HOME"
  "$HEAVY_HEAVYD" >"$HEAVY_HOME/heavyd.out" 2>&1 & d=$!
  sleep 2
  "$HEAVY" sh -c 'sleep 14' & a=$!
  "$HEAVY" sh -c 'exit 3' short; true
  sleep 9
  out="$("$HEAVY" stats --json --range 1h)"
  check "stats shows the running job with its session and usage" '[[ "$out" == *"\"state\":\"running\""* && "$out" == *"\"name\":\"End to end\""* && "$out" =~ \"cpu_cores_peak\":[0-9] && "$out" == *"\"state\":\"heavyd\""* ]] && printf "%s" "$out" | JSONV || printf "%s" "$out" | grep -q schema' "$(head -c 600 <<<"$out")"
  wait "$a"
  sleep 7
  out="$("$HEAVY" history --json)"
  check "history has both jobs, the short one too" '[[ "$out" == *"\"matched\":2"* && "$out" == *"\"exit_code\":3"* && "$out" == *"\"command\":\"sh -c sleep 14\""* ]]' "$out"
  key="$(sed -n 's/.* key=\('"$a"'-[0-9]*\) .*/\1/p' "$HEAVY_HOME/heavy.log" | head -1)"
  out="$("$HEAVY" show --json "$key")"
  check "show has the curve" '[[ "$out" == *"\"samples_status\":\"ok\""* && "$out" == *"\"result\":\"ok\""* ]]' "$out"
  check "the database is readable by the owner only" '[[ "$(stat -f %Lp "$HEAVY_HOME/stats.db")" == 600 ]]'
  kill -TERM "$d"; wait "$d" 2>/dev/null
  unset CLAUDE_CODE_SESSION_ID CLAUDE_PID HEAVY_HEAVYD
  export CLAUDE_CONFIG_DIR="$TMP/claude"
fi
unset HEAVY_LAUNCH_AGENTS_DIR

echo "closed pipe"

# the reader is gone before heavy writes; with SIGPIPE ignored by the parent a write fails instead of ending the writer
late() { ( trap '' PIPE; { sleep 0.3; "$HEAVY" "$@" 2>"$TMP/pipe.err"; echo $? >"$TMP/pipe.rc"; } | true ); }
fresh closedpipe
for c in help version status "status --json" "usage --json" "events --json" config "config --json" mode "classify pnpm test"; do
  late $c
  check "heavy $c ends quietly when its output is closed" '[[ ! -s "$TMP/pipe.err" && $(<"$TMP/pipe.rc") == 0 ]]' "rc=$(<"$TMP/pipe.rc") $(head -c 200 "$TMP/pipe.err")"
done
late events --limit nope
check "a failing report keeps its exit status" '[[ $(<"$TMP/pipe.rc") != 0 ]]'
# the job ends the same way with and without the gate, whatever SIGPIPE disposition the suite was started with
{ sleep 0.3; sh -c 'echo x; exit 7' 2>/dev/null; echo $? >"$TMP/bare.rc"; } | true
{ sleep 0.3; "$HEAVY" sh -c 'echo x; exit 7' 2>/dev/null; echo $? >"$TMP/pipe.rc"; } | true
check "a gated job ends like the same job without the gate" '[[ $(<"$TMP/pipe.rc") == $(<"$TMP/bare.rc") ]]' "rc=$(<"$TMP/pipe.rc") bare=$(<"$TMP/bare.rc")"

rm -rf "$TMP"
echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
