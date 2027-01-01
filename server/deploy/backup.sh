#!/bin/bash
# Backs up syncd's database to a restic repository. syncd-backup.service runs it and sets CACHE_DIRECTORY.
set -euo pipefail

db=${SYNC_DB:-/var/lib/syncd/vault.db}
copy=${CACHE_DIRECTORY:?}/vault.db # always the same path, because restic applies the keep rules per path

# sqlite3 would create a missing database, and an empty one would be backed up.
[ -f "$db" ] || { echo "no database at $db" >&2; exit 1; }

trap 'rm -f "$copy"' EXIT
rm -f "$copy" # left by a run that was killed; VACUUM INTO refuses to overwrite
sqlite3 "$db" "VACUUM INTO '$copy'"
echo "database size: $(stat -c %s "$copy") bytes"

restic unlock # removes only stale locks, such as one left by a run that was killed
restic backup "$copy"
restic forget --keep-within 7d --keep-weekly 4 --keep-monthly 12 --prune
