#!/bin/bash
# Tests for --disableccusage (clock-only) mode.
# Runs entirely in a throwaway $HOME with stub `claude` and `ccusage` binaries,
# so it never touches a live daemon's state files and makes no API calls.
# The stub ccusage records any invocation: clock-only mode must never call it.

set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"
DAEMON_PID_STARTED=""

cleanup() {
    if [ -n "$DAEMON_PID_STARTED" ] && kill -0 "$DAEMON_PID_STARTED" 2>/dev/null; then
        kill -TERM "$DAEMON_PID_STARTED" 2>/dev/null
        for _ in 1 2 3 4 5; do kill -0 "$DAEMON_PID_STARTED" 2>/dev/null || break; sleep 1; done
        if kill -0 "$DAEMON_PID_STARTED" 2>/dev/null; then
            pkill -KILL -P "$DAEMON_PID_STARTED" 2>/dev/null
            kill -KILL "$DAEMON_PID_STARTED" 2>/dev/null
        fi
    fi
    rm -rf "$SB"
}
trap cleanup EXIT

mkdir -p "$SB/bin"
printf '#!/bin/bash\necho "hello from stub claude"\n' > "$SB/bin/claude"
printf '#!/bin/bash\ntouch "%s/ccusage-called"\nexit 1\n' "$SB" > "$SB/bin/ccusage"
chmod +x "$SB/bin/claude" "$SB/bin/ccusage"

export HOME="$SB"
export PATH="$SB/bin:$PATH"

# ---- Unit: get_clock_target_epoch ----------------------------------------
# shellcheck source=lib/ccusage-utils.sh
source "$REPO/lib/ccusage-utils.sh"
LAST_ACTIVITY_FILE="$SB/.claude-last-activity"
eval "$(sed -n '/^get_clock_target_epoch()/,/^}/p' "$REPO/claude-auto-renew-daemon.sh")"

if ! declare -F get_clock_target_epoch >/dev/null; then
    fail "get_clock_target_epoch not found in daemon"
else
    rm -f "$LAST_ACTIVITY_FILE"
    [ "$(get_clock_target_epoch)" = "0" ] && pass "no anchor -> renew immediately" || fail "no anchor should echo 0"

    echo "not-a-number" > "$LAST_ACTIVITY_FILE"
    [ "$(get_clock_target_epoch)" = "0" ] && pass "garbage anchor -> renew immediately" || fail "garbage anchor should echo 0"

    now=$(date +%s)
    echo "$now" > "$LAST_ACTIVITY_FILE"
    expect_end=$(( now - now % 3600 + 18000 ))
    got=$(get_clock_target_epoch)
    [ "$got" = "$(( expect_end + 300 ))" ] && pass "anchor now -> floor(hour)+5h+5min" || fail "target: expected $(( expect_end + 300 )), got '$got'"
    [ "$(grep '^BLOCK_END_EPOCH=' "$DAEMON_STATE_FILE" | cut -d= -f2)" = "$expect_end" ] \
        && pass "state file holds estimated block end (dashboard)" || fail "state file BLOCK_END_EPOCH wrong"

    echo $(( now - 6 * 3600 )) > "$LAST_ACTIVITY_FILE"
    [ "$(get_clock_target_epoch)" = "0" ] && pass "anchor 6h old (estimate passed) -> renew immediately" || fail "stale anchor should echo 0"
fi

# ---- Integration: daemon in clock-only mode ------------------------------
LOG="$SB/.claude-auto-renew-daemon.log"
rm -f "$LAST_ACTIVITY_FILE" "$DAEMON_STATE_FILE"
touch "$SB/.claude-auto-renew-renew-on-start"
nohup "$REPO/claude-auto-renew-daemon.sh" --disableccusage > /dev/null 2>&1 &
DAEMON_PID_STARTED=$!

for _ in $(seq 1 30); do
    grep -q "Next renewal at" "$LOG" 2>/dev/null && break
    sleep 1
done

grep -q "ccusage DISABLED" "$LOG" 2>/dev/null && pass "daemon announces clock-only mode" || fail "no clock-only startup message"
grep -q "Clock-only mode: skipping ccusage verification" "$LOG" 2>/dev/null && pass "verification skipped" || fail "verification was not skipped"
[ -s "$LAST_ACTIVITY_FILE" ] && pass "last-activity anchor written after renewal" || fail "anchor not written"
grep -q "Next renewal at" "$LOG" 2>/dev/null && pass "schedules next renewal from the clock" || fail "no next-renewal line"
[ ! -e "$SB/ccusage-called" ] && pass "ccusage never invoked" || fail "ccusage WAS invoked in clock-only mode"

# Restart without the renew-on-start marker: must schedule from the anchor, not renew again.
kill -TERM "$DAEMON_PID_STARTED" 2>/dev/null
for _ in 1 2 3 4 5; do kill -0 "$DAEMON_PID_STARTED" 2>/dev/null || break; sleep 1; done
before=$(grep -c "=== Starting renewal ===" "$LOG")
nohup "$REPO/claude-auto-renew-daemon.sh" --disableccusage > /dev/null 2>&1 &
DAEMON_PID_STARTED=$!
for _ in $(seq 1 30); do
    [ "$(grep -c "Next renewal at" "$LOG" 2>/dev/null)" -ge 2 ] && break
    sleep 1
done
after=$(grep -c "=== Starting renewal ===" "$LOG")
[ "$after" = "$before" ] && pass "restart with fresh anchor does not renew again" || fail "restart renewed again ($before -> $after)"
[ ! -e "$SB/ccusage-called" ] && pass "ccusage still never invoked" || fail "ccusage invoked after restart"

# ---- Integration: --days is re-checked when the long sleep ends ---------
# The event-driven sleep can cross midnight into a non-active day. A stub `sleep`
# flips the day filter to a non-active day during the first long sleep, simulating that.
kill -TERM "$DAEMON_PID_STARTED" 2>/dev/null
for _ in 1 2 3 4 5; do kill -0 "$DAEMON_PID_STARTED" 2>/dev/null || break; sleep 1; done
rm -f "$LOG" "$SB/.sleep-stub-fired" "$SB/.claude-auto-renew-renew-on-start"
date +%s > "$LAST_ACTIVITY_FILE"
today="$(date '+%a' | tr '[:upper:]' '[:lower:]')"
echo "$today" > "$SB/.claude-auto-renew-days"
cat > "$SB/bin/sleep" <<'STUB'
#!/bin/bash
if [ "${1:-0}" -gt 100 ] 2>/dev/null && [ ! -e "$HOME/.sleep-stub-fired" ]; then
    touch "$HOME/.sleep-stub-fired"
    today="$(date '+%a' | tr '[:upper:]' '[:lower:]')"
    other=mon; [ "$today" = mon ] && other=tue
    echo "$other" > "$HOME/.claude-auto-renew-days"
    exit 0
fi
exec /bin/sleep "$@"
STUB
chmod +x "$SB/bin/sleep"
nohup "$REPO/claude-auto-renew-daemon.sh" --disableccusage > /dev/null 2>&1 &
DAEMON_PID_STARTED=$!
for _ in $(seq 1 20); do [ -e "$SB/.sleep-stub-fired" ] && break; /bin/sleep 1; done
/bin/sleep 3
[ -e "$SB/.sleep-stub-fired" ] && pass "stub fired during the long sleep" || fail "stub never fired (test harness problem)"
grep -q "no longer applies" "$LOG" 2>/dev/null && pass "renewal skipped when day filter no longer applies" || fail "no skip message after the day changed"
[ "$(grep -c "=== Starting renewal ===" "$LOG" 2>/dev/null)" = "0" ] \
    && pass "no renewal fired on a non-active day" || fail "renewed on a non-active day"

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
