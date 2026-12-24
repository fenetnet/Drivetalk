#!/usr/bin/env bash
# Puts a copy made by backup.sh into an EMPTY server that already has all
# the migrations (supabase/migrations, run in order). See docs/backup.md.
#   SUPABASE_DB_URL, BACKUP_PASSPHRASE, PG_BIN  as in backup.sh
#   usage: restore.sh drivebond-2026-12-24.dump.gpg
set -euo pipefail
: "${SUPABASE_DB_URL:?missing}" "${BACKUP_PASSPHRASE:?missing}" "${1:?which file?}"
pg="${PG_BIN:+$PG_BIN/}"
q() { "${pg}psql" "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -tA "$@"; }

people=$(q -c "select count(*) from public.profiles")
if [ "$people" -ne 0 ]; then
  echo "This server already has $people people in it. Nothing was changed." >&2
  exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '%s' "$BACKUP_PASSPHRASE" | gpg --batch --quiet --pinentry-mode loopback \
  --passphrase-fd 0 --decrypt -o "$tmp/all.dump" "$1"

# Rows only (the structure comes from the migrations). Not the lists of
# what was installed: the new server has its own.
"${pg}pg_restore" --list "$tmp/all.dump" \
  | grep "TABLE DATA\|SEQUENCE SET" \
  | grep -v " auth schema_migrations \| public drivetalk_migrations " > "$tmp/list"
{
  echo "begin;"
  # As they were: no notifications, no rules running again.
  echo "set local session_replication_role = replica;"
  # Rows the migrations themselves put in: the copy has the real ones.
  awk '/TABLE DATA public /{print "delete from public." $7 ";"}' "$tmp/list"
  "${pg}pg_restore" --data-only --use-list="$tmp/list" --file=- "$tmp/all.dump" \
    | grep -v "^SET \|^SELECT pg_catalog.set_config('search_path'\|^\\\\\(un\)\?restrict"
  echo "commit;"
} > "$tmp/all.sql"
"${pg}psql" "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -q -f "$tmp/all.sql" > /dev/null
echo "Restored: $(q -c "select count(*) from public.profiles") people, $(q -c "select count(*) from public.connections") connections"
