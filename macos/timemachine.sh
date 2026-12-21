#!/usr/bin/env bash
set -euo pipefail

# Turn Time Machine automatic backups off.
#
# This is a separate script because `defaults.sh --dump` rewrites
# defaults-dump.sh and would delete the step. AutoBackup is a system-domain
# setting, so `tmutil disable` needs sudo. The script skips sudo when
# AutoBackup already reads 0.
#
# Usage:
#   ./timemachine.sh              # apply
#   ./timemachine.sh --dry-run    # print the command, change nothing

PREFS=/Library/Preferences/com.apple.TimeMachine

case "${1:-}" in
    --dry-run)
        echo "sudo tmutil disable"
        exit 0
        ;;
    "") ;;
    *)
        echo "Usage: $0 [--dry-run]" >&2
        exit 1
        ;;
esac

if [[ "$(defaults read "$PREFS" AutoBackup 2>/dev/null)" == "0" ]]; then
    echo "==> Time Machine: already off"
    exit 0
fi

echo "==> Time Machine: turning automatic backups off (sudo prompt incoming)"
sudo tmutil disable
