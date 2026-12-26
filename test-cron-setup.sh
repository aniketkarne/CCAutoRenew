#!/bin/bash

# Contract tests for setup-claude-cron.sh.
#
# Every test runs the real setup script against a throwaway sandbox: a temp
# HOME, a stub crontab that keeps its table in a file, and stub ccusage /
# jq / claude on PATH. Nothing here touches the user's crontab, daemon,
# PID file or logs.

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
SETUP_SRC="$REPO_DIR/setup-claude-cron.sh"
OLD_SCRIPT_SRC="$REPO_DIR/claude-auto-renew.sh"
CRON_MATCH="claude-auto-renew"

TESTS_TOTAL=0
TESTS_PASSED=0
TESTS_FAILED=0

BG_PIDS=()
SANDBOXES=()

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

print_test() {
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    echo -e "\n${BLUE}[TEST $TESTS_TOTAL]${NC} $1"
}

print_pass() {
    TESTS_PASSED=$((TESTS_PASSED + 1))
    echo -e "${GREEN}[PASS]${NC} $1"
}

print_fail() {
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo -e "${RED}[FAIL]${NC} $1"
}

assert_ok() {
    if [ "$1" = "0" ]; then print_pass "$2"; else print_fail "$2"; fi
}

assert_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then print_pass "$3"; else print_fail "$3 (missing: $2)"; fi
}

assert_not_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then print_fail "$3 (unexpected: $2)"; else print_pass "$3"; fi
}

cleanup() {
    local pid
    for pid in "${BG_PIDS[@]}"; do
        kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    done
    local dir
    for dir in "${SANDBOXES[@]}"; do
        rm -rf "$dir"
    done
}
trap cleanup EXIT

# --- sandbox -------------------------------------------------------------

new_sandbox() {
    SB="$(mktemp -d -t cc-cron-setup-XXXXXX)"
    SANDBOXES+=("$SB")
    SBHOME="$SB/home"
    STUBBIN="$SB/stub bin"
    MARKERS="$SB/markers"
    mkdir -p "$SBHOME" "$STUBBIN" "$MARKERS"
    CC_TEST_CRONTAB="$SB/crontab.table"
    rm -f "$CC_TEST_CRONTAB"
    REMAINING="30m"
    OUT=""
    RC=0
}

write_stub() {
    local name="$1"
    {
        printf '#!/bin/bash\n'
        printf 'MARKERS=%q\n' "$MARKERS"
        printf 'TABLE=%q\n' "$CC_TEST_CRONTAB"
        printf 'REMAINING=%q\n' "$REMAINING"
        cat <<'BODY'
case "$(basename "$0")" in
    crontab)
        if [ "${1:-}" = "-l" ]; then
            if [ ! -s "$TABLE" ]; then
                echo "crontab: no crontab for user" >&2
                exit 1
            fi
            cat "$TABLE"
            exit 0
        fi
        if [ -n "${CC_TEST_CRONTAB_FAIL:-}" ]; then
            echo "crontab: stub refuses to install" >&2
            exit 1
        fi
        if [ "${1:-}" = "-" ]; then
            cat > "$TABLE.in"
            mv "$TABLE.in" "$TABLE"
            exit 0
        fi
        if [ -f "${1:-}" ]; then
            cp "$1" "$TABLE"
            exit 0
        fi
        echo "crontab: usage error" >&2
        exit 1
        ;;
    ccusage)
        echo "ccusage $*" >> "$MARKERS/ccusage"
        printf '{"current_block":{"time_remaining":"%s"}}\n' "$REMAINING"
        ;;
    jq)
        cat > /dev/null
        echo "jq $*" >> "$MARKERS/jq"
        printf '%s\n' "$REMAINING"
        ;;
    claude)
        cat > /dev/null
        echo "claude $*" >> "$MARKERS/claude"
        exit 0
        ;;
esac
BODY
    } > "$STUBBIN/$name"
    chmod +x "$STUBBIN/$name"
}

make_repo() {
    local dir="$1"
    mkdir -p "$dir"
    cp "$SETUP_SRC" "$dir/setup-claude-cron.sh"
    cp "$OLD_SCRIPT_SRC" "$dir/claude-auto-renew.sh"
    chmod +x "$dir/setup-claude-cron.sh" "$dir/claude-auto-renew.sh"
}

make_stub_manager() {
    local dir="$1" rc="$2"
    cat > "$dir/claude-daemon-manager.sh" <<EOF
#!/bin/bash
echo "\$*" >> "$MARKERS/manager"
exit $rc
EOF
    chmod +x "$dir/claude-daemon-manager.sh"
}

# run_setup <repo dir> <stdin> [args...]
run_setup() {
    local dir="$1" input="$2"
    shift 2
    OUT="$(cd "$dir" && printf '%s' "$input" | env HOME="$SBHOME" PATH="$STUBBIN:/usr/bin:/bin" CC_TEST_CRONTAB="$CC_TEST_CRONTAB" "$dir/setup-claude-cron.sh" "$@" 2>&1)"
    RC=$?
}

# Everything after the five schedule fields of the installed Claude entry.
cron_command() {
    grep "$CRON_MATCH" "$CC_TEST_CRONTAB" 2>/dev/null | tail -1 \
        | sed 's/^[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* //'
}

# Execute the installed entry the way cron would: no inherited environment
# beyond HOME, whatever PATH the entry itself carries, and cron's own
# unescaping of \% back to % before the line reaches the shell.
run_cron_command() {
    local cmd
    cmd="$(cron_command | sed 's/\\%/%/g')"
    printf '%s\n' "$cmd" > "$SB/cmd.sh"
    env -i HOME="$SBHOME" /bin/sh "$SB/cmd.sh" > "$SB/cron-run.out" 2>&1
}

# --- tests ---------------------------------------------------------------

test_help() {
    print_test "--help prints usage and changes nothing"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"
    make_stub_manager "$SB/repo" 0

    run_setup "$SB/repo" "" --help
    assert_ok "$RC" "--help exits 0"
    assert_contains "$OUT" "Usage:" "--help prints usage"
    if [ -f "$CC_TEST_CRONTAB" ]; then
        print_fail "--help must not touch the crontab"
    else
        print_pass "--help leaves the crontab alone"
    fi
    if [ -f "$MARKERS/manager" ]; then
        print_fail "--help must not start a daemon"
    else
        print_pass "--help starts nothing"
    fi

    run_setup "$SB/repo" "" -h
    assert_ok "$RC" "-h exits 0"
}

test_unknown_option() {
    print_test "unknown option is rejected"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    run_setup "$SB/repo" "" --frobnicate
    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "unknown option exits non-zero"
    assert_contains "$OUT" "unknown option" "unknown option is named"
}

test_invalid_choice() {
    print_test "invalid choice still exits 1 with 'Invalid choice'"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    run_setup "$SB/repo" "3"
    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "invalid choice exits non-zero"
    assert_contains "$OUT" "Invalid choice" "invalid choice is reported"
}

test_cron_entry_resolves_tools() {
    print_test "installed cron entry finds ccusage/claude under cron's minimal environment"
    new_sandbox
    REMAINING="5m"
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    run_setup "$SB/repo" "2"
    assert_ok "$RC" "cron setup exits 0"
    assert_contains "$(cat "$CC_TEST_CRONTAB" 2>/dev/null)" "PATH='" "entry pins an explicit PATH"

    run_cron_command

    if [ -f "$MARKERS/ccusage" ]; then
        print_pass "ccusage was reachable from the cron entry"
    else
        print_fail "ccusage was NOT reachable from the cron entry"
    fi
    if [ -f "$MARKERS/claude" ]; then
        print_pass "claude was reachable from the cron entry"
    else
        print_fail "claude was NOT reachable from the cron entry"
    fi
    assert_not_contains "$(cat "$SBHOME/.claude-auto-renew.log" 2>/dev/null)" \
        "not found" "renewal log has no missing-tool errors"
}

test_cron_entry_quotes_paths() {
    print_test "cron entry survives a clone path containing a space"
    new_sandbox
    REMAINING="30m"
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/My Projects/CCAutoRenew"

    run_setup "$SB/My Projects/CCAutoRenew" "2"
    assert_ok "$RC" "cron setup exits 0"

    run_cron_command

    if [ -f "$MARKERS/ccusage" ]; then
        print_pass "entry with a space in its path still ran"
    else
        print_fail "entry with a space in its path did not run"
    fi
}

test_cron_entry_escapes_percent() {
    print_test "cron entry escapes % in paths (cron turns it into a newline)"
    new_sandbox
    REMAINING="30m"
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo%20"

    run_setup "$SB/repo%20" "2"
    assert_ok "$RC" "cron setup exits 0"
    assert_contains "$(cat "$CC_TEST_CRONTAB" 2>/dev/null)" '\%' "entry escapes %"

    run_cron_command

    if [ -f "$MARKERS/ccusage" ]; then
        print_pass "entry with a % in its path still ran"
    else
        print_fail "entry with a % in its path did not run"
    fi
}

test_crontab_failure_is_reported() {
    print_test "a crontab that refuses the install is reported, not swallowed"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    OUT="$(cd "$SB/repo" && printf '2' | env HOME="$SBHOME" PATH="$STUBBIN:/usr/bin:/bin" CC_TEST_CRONTAB="$CC_TEST_CRONTAB" CC_TEST_CRONTAB_FAIL=1 "$SB/repo/setup-claude-cron.sh" 2>&1)"
    RC=$?

    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "failed install exits non-zero"
    assert_contains "$OUT" "failed to install" "failure is reported"
    assert_not_contains "$OUT" "Cron setup complete" "no success banner on failure"
}

test_daemon_still_running_aborts() {
    print_test "cron mode refuses to install alongside a daemon it could not stop"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"
    make_stub_manager "$SB/repo" 0

    sleep 60 &
    BG_PIDS+=($!)
    echo "$!" > "$SBHOME/.claude-auto-renew-daemon.pid"

    run_setup "$SB/repo" "2"
    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "setup exits non-zero"
    assert_contains "$OUT" "still running" "the live daemon is named"
    if [ -f "$CC_TEST_CRONTAB" ]; then
        print_fail "no cron entry may be installed while the daemon runs"
    else
        print_pass "no cron entry installed while the daemon runs"
    fi
}

test_missing_manager_with_pid_file() {
    print_test "cron mode reports a PID file it cannot act on"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    sleep 60 &
    BG_PIDS+=($!)
    echo "$!" > "$SBHOME/.claude-auto-renew-daemon.pid"

    run_setup "$SB/repo" "2"
    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "setup exits non-zero"
    assert_contains "$OUT" "claude-daemon-manager.sh was not found" "missing manager is named"
    if [ -f "$CC_TEST_CRONTAB" ]; then
        print_fail "no cron entry may be installed"
    else
        print_pass "no cron entry installed"
    fi
}

test_non_executable_script() {
    print_test "cron mode rejects a renewal script cron could not execute"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"
    chmod -x "$SB/repo/claude-auto-renew.sh"

    run_setup "$SB/repo" "2"
    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "setup exits non-zero"
    assert_contains "$OUT" "not executable" "the reason is reported"
    if [ -f "$CC_TEST_CRONTAB" ]; then
        print_fail "no cron entry may be installed"
    else
        print_pass "no cron entry installed"
    fi
}

test_daemon_mode_removes_cron_entries() {
    print_test "daemon mode removes Claude cron entries and keeps unrelated jobs"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"
    make_stub_manager "$SB/repo" 0

    printf '%s\n%s\n' \
        "0 3 * * * /usr/bin/backup.sh" \
        "*/30 * * * * $SB/repo/claude-auto-renew.sh >> $SBHOME/.claude-cron.log 2>&1" \
        > "$CC_TEST_CRONTAB"

    run_setup "$SB/repo" "1
"
    assert_ok "$RC" "daemon setup exits 0"
    assert_ok "$([ "$(grep -c '^0 3 \* \* \* /usr/bin/backup\.sh$' "$CC_TEST_CRONTAB" 2>/dev/null)" = "1" ] && echo 0 || echo 1)" \
        "unrelated job survives on its own line"
    assert_not_contains "$(cat "$CC_TEST_CRONTAB" 2>/dev/null)" "claude-auto-renew" "Claude entry removed"
    if [ -f "$MARKERS/manager" ]; then
        print_pass "daemon was started"
    else
        print_fail "daemon was not started"
    fi
}

test_daemon_mode_aborts_when_cron_cleanup_fails() {
    print_test "daemon mode aborts when the leftover cron entry cannot be removed"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"
    make_stub_manager "$SB/repo" 0

    printf '%s\n' \
        "*/30 * * * * $SB/repo/claude-auto-renew.sh >> $SBHOME/.claude-cron.log 2>&1" \
        > "$CC_TEST_CRONTAB"

    OUT="$(cd "$SB/repo" && printf '1\n' | env HOME="$SBHOME" PATH="$STUBBIN:/usr/bin:/bin" CC_TEST_CRONTAB="$CC_TEST_CRONTAB" CC_TEST_CRONTAB_FAIL=1 "$SB/repo/setup-claude-cron.sh" 2>&1)"
    RC=$?

    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "setup exits non-zero"
    assert_contains "$OUT" "could not rewrite" "the crontab failure is reported"
    if [ -f "$MARKERS/manager" ]; then
        print_fail "daemon must not start while a cron entry still renews"
    else
        print_pass "daemon not started while a cron entry still renews"
    fi
}

test_daemon_start_failure() {
    print_test "a failing daemon start exits non-zero"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"
    make_stub_manager "$SB/repo" 1

    run_setup "$SB/repo" "1
"
    assert_ok "$([ "$RC" -ne 0 ] && echo 0 || echo 1)" "setup exits non-zero"
    assert_contains "$OUT" "Failed to start daemon" "failure is reported"
}

test_existing_entry_is_replaced() {
    print_test "cron mode replaces an existing entry instead of stacking a second one"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    printf '%s\n%s\n' \
        "0 3 * * * /usr/bin/backup.sh" \
        "*/30 * * * * $SB/repo/claude-auto-renew.sh" \
        > "$CC_TEST_CRONTAB"

    run_setup "$SB/repo" "2"
    assert_ok "$RC" "cron setup exits 0"

    local claude_lines
    claude_lines="$(grep -c "$CRON_MATCH" "$CC_TEST_CRONTAB")"
    assert_ok "$([ "$claude_lines" -eq 1 ] && echo 0 || echo 1)" "exactly one Claude entry remains"
    assert_ok "$([ "$(grep -c '^0 3 \* \* \* /usr/bin/backup\.sh$' "$CC_TEST_CRONTAB")" = "1" ] && echo 0 || echo 1)" \
        "unrelated job survives on its own line"
}

test_crontab_without_trailing_newline() {
    print_test "a crontab with no trailing newline does not swallow the new entry"
    new_sandbox
    write_stub crontab; write_stub ccusage; write_stub jq; write_stub claude
    make_repo "$SB/repo"

    printf '0 3 * * * /usr/bin/backup.sh' > "$CC_TEST_CRONTAB"

    run_setup "$SB/repo" "2"
    assert_ok "$RC" "cron setup exits 0"
    assert_ok "$([ "$(grep -c '^\*/30 \* \* \* \* ' "$CC_TEST_CRONTAB")" = "1" ] && echo 0 || echo 1)" \
        "the new entry starts its own line"
    assert_ok "$([ "$(grep -c '^0 3 \* \* \* /usr/bin/backup\.sh$' "$CC_TEST_CRONTAB")" = "1" ] && echo 0 || echo 1)" \
        "the existing job is intact on its own line"
}

echo -e "${BLUE}╔════════════════════════════════════════╗${NC}"
echo -e "${BLUE}║${NC}   CC AutoRenew cron setup contract     ${BLUE}║${NC}"
echo -e "${BLUE}╚════════════════════════════════════════╝${NC}"

test_help
test_unknown_option
test_invalid_choice
test_cron_entry_resolves_tools
test_cron_entry_quotes_paths
test_cron_entry_escapes_percent
test_crontab_failure_is_reported
test_daemon_still_running_aborts
test_missing_manager_with_pid_file
test_non_executable_script
test_daemon_mode_removes_cron_entries
test_daemon_mode_aborts_when_cron_cleanup_fails
test_daemon_start_failure
test_existing_entry_is_replaced
test_crontab_without_trailing_newline

echo ""
echo "Total: $TESTS_TOTAL  Passed: $TESTS_PASSED  Failed: $TESTS_FAILED"

if [ "$TESTS_FAILED" -eq 0 ]; then
    echo -e "${GREEN}All cron setup tests passed.${NC}"
    exit 0
fi

echo -e "${RED}Some cron setup tests failed.${NC}"
exit 1
