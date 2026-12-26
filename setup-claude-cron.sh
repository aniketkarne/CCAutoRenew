#!/bin/bash

# Setup script for Claude auto-renewal daemon
# This script helps users choose between daemon and cron approaches

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DAEMON_MANAGER="$SCRIPT_DIR/claude-daemon-manager.sh"
OLD_SCRIPT_PATH="$SCRIPT_DIR/claude-auto-renew.sh"
PID_FILE="$HOME/.claude-auto-renew-daemon.pid"
CRON_LOG="$HOME/.claude-cron.log"
CRON_MATCH="claude-auto-renew"

print_usage() {
    echo "Claude Auto-Renewal Setup"
    echo ""
    echo "Usage: $(basename "$0") [-h|--help]"
    echo ""
    echo "Interactive setup. Pick how CC AutoRenew should run:"
    echo "  1. DAEMON mode (recommended) - runs continuously in the background"
    echo "  2. CRON mode (legacy)        - one crontab entry, every 30 minutes"
    echo ""
    echo "Options:"
    echo "  -h, --help   Show this help and exit"
}

# Quote a value for use inside a crontab command line. cron turns an
# unescaped % into a newline before the line ever reaches the shell, so %
# is escaped here and the rest is single-quoted for /bin/sh.
cron_quote() {
    local value="$1"
    value=${value//%/\\%}
    value=${value//\'/\'\\\'\'}
    printf "'%s'" "$value"
}

# cron runs jobs with a minimal PATH (/usr/bin:/bin). ccusage, bunx and
# claude are installed by npm, bun or homebrew into directories that are not
# on it, so without an explicit PATH the job cannot see any of them: it logs
# "ccusage not found", exits 0, and never renews anything. Pin the PATH this
# shell has so the job resolves the same tools the user just ran setup with.
build_cron_path() {
    local -a entries=()
    local entry out=""

    IFS=':' read -ra entries <<< "$PATH:/usr/bin:/bin"

    for entry in "${entries[@]}"; do
        [ -n "$entry" ] || continue
        [ -d "$entry" ] || continue
        case ":$out:" in
            *":$entry:"*) continue ;;
        esac
        out="${out:+$out:}$entry"
    done

    printf '%s' "$out"
}

daemon_pid() {
    [ -f "$PID_FILE" ] || return 1
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null)"
    [ -n "$pid" ] || return 1
    printf '%s' "$pid"
}

daemon_running() {
    local pid
    pid="$(daemon_pid)" || return 1
    kill -0 "$pid" 2>/dev/null
}

# Drop every Claude entry from the crontab, leaving unrelated jobs alone.
# Returns non-zero if the crontab could not be rewritten - the caller must
# not continue, or the daemon and a leftover cron entry both renew.
remove_cron_entries() {
    local current filtered

    if ! crontab -l > /dev/null 2>&1; then
        echo "ERROR: could not read the crontab. Leaving it as it was."
        return 1
    fi

    current="$(mktemp)"
    filtered="$(mktemp)"
    crontab -l 2>/dev/null > "$current"
    grep -v "$CRON_MATCH" "$current" > "$filtered" || true

    if ! crontab "$filtered"; then
        rm -f "$current" "$filtered"
        echo "ERROR: could not rewrite the crontab. Leaving it as it was."
        return 1
    fi

    rm -f "$current" "$filtered"

    if crontab -l 2>/dev/null | grep -q "$CRON_MATCH"; then
        echo "ERROR: Claude cron entries are still installed."
        return 1
    fi

    return 0
}

case "${1:-}" in
    -h|--help)
        print_usage
        exit 0
        ;;
    "")
        ;;
    *)
        echo "ERROR: unknown option '$1'"
        print_usage
        exit 1
        ;;
esac

echo "Claude Auto-Renewal Setup"
echo "========================="
echo ""
echo "You have two options for running CC AutoRenew:"
echo ""
echo "1. 🚀 DAEMON MODE (Recommended)"
echo "   - Runs continuously in background"
echo "   - More accurate timing"
echo "   - Better monitoring and logging"
echo "   - Supports scheduled start times"
echo ""
echo "2. ⏰ CRON MODE (Legacy)"
echo "   - Uses system cron scheduler"
echo "   - Checks every 30 minutes"
echo "   - Simpler but less precise"
echo ""

read -r -p "Which mode would you prefer? (1 for Daemon, 2 for Cron): " choice

case "$choice" in
    1)
        echo ""
        echo "Setting up DAEMON mode..."

        # Check if daemon manager exists
        if [ ! -f "$DAEMON_MANAGER" ]; then
            echo "ERROR: claude-daemon-manager.sh not found at $DAEMON_MANAGER"
            exit 1
        fi

        # Ask about start time
        echo ""
        echo "Do you want to set a specific start time? (optional)"
        echo "Examples: '09:00' or '2025-01-28 14:30'"
        read -r -p "Start time (press Enter for immediate start): " start_time

        # Remove any existing cron jobs first, so the daemon and a leftover
        # cron entry never both renew.
        if crontab -l 2>/dev/null | grep -q "$CRON_MATCH"; then
            echo "Removing existing cron jobs..."
            if ! remove_cron_entries; then
                exit 1
            fi
        fi

        # Start the daemon
        if [ -n "$start_time" ]; then
            "$DAEMON_MANAGER" start --at "$start_time"
            start_rc=$?
        else
            "$DAEMON_MANAGER" start
            start_rc=$?
        fi

        if [ "$start_rc" -eq 0 ]; then
            echo ""
            echo "✅ Daemon setup complete!"
            echo ""
            echo "Useful commands:"
            echo "  Status:  $DAEMON_MANAGER status"
            echo "  Logs:    $DAEMON_MANAGER logs -f"
            echo "  Stop:    $DAEMON_MANAGER stop"
            echo "  Restart: $DAEMON_MANAGER restart"
        else
            echo "❌ Failed to start daemon"
            exit 1
        fi
        ;;

    2)
        echo ""
        echo "Setting up CRON mode..."

        # Check if old script exists and can actually be run by cron
        if [ ! -f "$OLD_SCRIPT_PATH" ]; then
            echo "ERROR: claude-auto-renew.sh not found at $OLD_SCRIPT_PATH"
            exit 1
        fi

        if [ ! -x "$OLD_SCRIPT_PATH" ]; then
            echo "ERROR: $OLD_SCRIPT_PATH is not executable."
            echo "       cron would fail with 'Permission denied' every run."
            echo "       Fix it with: chmod +x \"$OLD_SCRIPT_PATH\""
            exit 1
        fi

        if ! command -v crontab > /dev/null 2>&1; then
            echo "ERROR: crontab not found. Install cron, or use daemon mode instead."
            exit 1
        fi

        # Stop daemon if running
        if [ -f "$PID_FILE" ]; then
            echo "Stopping existing daemon..."
            if [ ! -f "$DAEMON_MANAGER" ]; then
                echo "ERROR: a daemon PID file exists ($PID_FILE) but"
                echo "       claude-daemon-manager.sh was not found at $DAEMON_MANAGER."
                echo "       Stop the daemon yourself before switching to cron mode,"
                echo "       otherwise both will try to renew."
                exit 1
            fi

            "$DAEMON_MANAGER" stop || true

            if daemon_running; then
                echo "ERROR: the daemon is still running (PID $(daemon_pid))."
                echo "       Refusing to install a cron job alongside it."
                exit 1
            fi
        fi

        # Create a temporary file for the new crontab
        TEMP_CRON="$(mktemp)"

        # Get existing crontab (if any)
        crontab -l 2>/dev/null > "$TEMP_CRON" || true

        # A crontab whose last line has no trailing newline would swallow the
        # entry appended below, so terminate it first.
        if [ -s "$TEMP_CRON" ] && [ -n "$(tail -c 1 "$TEMP_CRON")" ]; then
            echo "" >> "$TEMP_CRON"
        fi

        # Check if our cron job already exists
        if grep -q "$CRON_MATCH" "$TEMP_CRON"; then
            echo "Existing Claude cron job found. Updating..."
            # Remove existing entries
            grep -v "$CRON_MATCH" "$TEMP_CRON" > "${TEMP_CRON}.new" || true
            mv "${TEMP_CRON}.new" "$TEMP_CRON"
        fi

        # Add our cron job - run every 30 minutes. The PATH prefix is what
        # makes the job able to find ccusage/claude at all; the paths are
        # quoted so a clone directory with a space still runs.
        CRON_PATH="$(build_cron_path)"
        CRON_LINE="*/30 * * * * PATH=$(cron_quote "$CRON_PATH") $(cron_quote "$OLD_SCRIPT_PATH") >> $(cron_quote "$CRON_LOG") 2>&1"
        echo "$CRON_LINE" >> "$TEMP_CRON"

        # Install the new crontab
        if ! crontab "$TEMP_CRON"; then
            echo "ERROR: failed to install the crontab. Nothing was changed."
            rm -f "$TEMP_CRON"
            exit 1
        fi

        # Clean up
        rm -f "$TEMP_CRON"

        # Read it back: crontab can accept a file and still not have the
        # entry land (wrong user, rejected line, sandboxed cron).
        if ! crontab -l 2>/dev/null | grep -q "$CRON_MATCH"; then
            echo "ERROR: the crontab was written but the Claude entry is not in it."
            exit 1
        fi

        echo ""
        echo "✅ Cron setup complete!"
        echo ""
        echo "The script will run every 30 minutes to check for renewals."
        echo ""
        echo "Installed entry:"
        echo "  $CRON_LINE"
        echo ""
        echo "Logs will be written to:"
        echo "  - Main log: $HOME/.claude-auto-renew.log"
        echo "  - Cron log: $CRON_LOG"
        echo ""
        echo "Useful commands:"
        echo "  View cron job: crontab -l | grep claude"
        echo "  Remove cron:   crontab -l | grep -v claude-auto-renew | crontab -"
        echo "  Test script:   $OLD_SCRIPT_PATH"
        ;;

    *)
        echo "Invalid choice. Please run the script again and choose 1 or 2."
        exit 1
        ;;
esac

echo ""
echo "🎉 Setup complete! CC AutoRenew is now configured and running."
