#!/bin/bash
# Backs up syncd's database to a restic repository. syncd-backup.service runs it and sets CACHE_DIRECTORY.
set -euo pipefail

usage() {
	cat <<'EOF'
Back up syncd's database to a restic repository, then delete old backups.

syncd-backup.timer runs this every 6 hours. To back up now:
  sudo systemctl start syncd-backup

Usage:
  syncd-backup
  syncd-backup -h | --help

Options:
  -h, --help               Show this help and exit

Environment:
  RESTIC_REPOSITORY        Where the backups go (required)
  RESTIC_PASSWORD          Encrypts the backups. Without it, nobody can read them (required)
  AWS_ACCESS_KEY_ID,
  AWS_SECRET_ACCESS_KEY    Keys for S3-compatible storage. Other storage needs other variables
  CACHE_DIRECTORY          Folder for the temporary copy of the database (set by the service)
  SYNC_DB                  The database (default: /var/lib/syncd/vault.db)

Files:
  /etc/syncd-backup.env    The RESTIC_ and AWS_ settings above (root only)

Backups kept: all from the last 7 days, then 4 weekly and 12 monthly.

See past runs:     journalctl -u syncd-backup
See the backups:   sudo bash -c 'set -a; . /etc/syncd-backup.env; restic snapshots'
Restore a backup:  see "Restore" in the README

Needs sqlite3 and restic 0.14 or newer.
EOF
}

fail() { echo "syncd-backup: $*" >&2; exit 1; }

case ${1:-} in
-h | --help) usage; exit ;;
-*) fail "unknown option $1. See --help" ;;
?*) fail "takes no arguments. See --help" ;;
esac
[ -n "${CACHE_DIRECTORY:-}" ] || fail "CACHE_DIRECTORY isn't set. To back up now: sudo systemctl start syncd-backup"

db=${SYNC_DB:-/var/lib/syncd/vault.db}
copy=$CACHE_DIRECTORY/vault.db # always the same path, because restic applies the keep rules per path

# sqlite3 would create a missing database, and an empty one would be backed up.
[ -f "$db" ] || fail "no database at $db"

trap 'rm -f "$copy"' EXIT
rm -f "$copy" # left by a run that was killed; VACUUM INTO refuses to overwrite
sqlite3 "$db" "VACUUM INTO '$copy'"
echo "database size: $(stat -c %s "$copy") bytes"

restic unlock # removes only stale locks, such as one left by a run that was killed
restic backup "$copy"
restic forget --keep-within 7d --keep-weekly 4 --keep-monthly 12 --prune
