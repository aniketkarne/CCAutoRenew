#!/bin/bash
# Tests for get_block_end_epoch return codes in lib/ccusage-utils.sh.
# Uses a stub `ccusage` on PATH and a throwaway $HOME; touches no live state.
#   0 = active block found, 1 = ccusage failed / unusable output, 3 = valid JSON, no active block

set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
export HOME="$SB"
export PATH="$SB/bin:$PATH"

# The stub prints whatever is in $SB/ccusage-output (verbatim) and exits $SB/ccusage-rc.
cat > "$SB/bin/ccusage" <<STUB
#!/bin/bash
cat "$SB/ccusage-output" 2>/dev/null
exit \$(cat "$SB/ccusage-rc" 2>/dev/null || echo 0)
STUB
chmod +x "$SB/bin/ccusage"

# shellcheck source=lib/ccusage-utils.sh
source "$REPO/lib/ccusage-utils.sh"

check() { # name, expected_rc, output, [stub_rc]
    local name="$1" want="$2" out="$3" stub_rc="${4:-0}" got
    printf '%s' "$out" > "$SB/ccusage-output"
    echo "$stub_rc" > "$SB/ccusage-rc"
    get_block_end_epoch > /dev/null
    got=$?
    [ "$got" = "$want" ] && pass "$name (rc=$got)" || fail "$name: expected rc=$want, got rc=$got"
}

check "empty output (e.g. npx offline)"        1 ""
check "non-JSON output (npx error text)"       1 "npm ERR! network request failed"
check "ccusage exits non-zero with no output"  1 "" 1
check "valid JSON, no blocks"                  3 '{"blocks":[]}'
check "valid JSON, only inactive blocks"       3 '{"blocks":[{"isActive":false,"endTime":"2026-12-15T08:00:00.000Z"}]}'

printf '%s' '{"blocks":[{"isActive":true,"endTime":"2026-12-15T08:00:00.000Z"}]}' > "$SB/ccusage-output"
echo 0 > "$SB/ccusage-rc"
got=$(get_block_end_epoch); rc=$?
[ "$rc" = "0" ] && [ "$got" = "$(date -d 2026-12-15T08:00:00.000Z +%s)" ] \
    && pass "active block -> its end epoch" || fail "active block: rc=$rc epoch='$got'"

echo ""; echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
