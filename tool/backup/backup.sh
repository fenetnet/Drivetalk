#!/usr/bin/env bash
# One encrypted copy of the server's data (D-183).
#   SUPABASE_DB_URL    the database address (Supabase → Connect → Session pooler)
#   BACKUP_PASSPHRASE  at least 24 characters; without it the file can't be opened
#   PG_BIN             folder of pg_dump / pg_restore 17 (optional)
# Writes drivebond-<day>.dump.gpg into the current folder.
set -euo pipefail
: "${SUPABASE_DB_URL:?missing}" "${BACKUP_PASSPHRASE:?missing}"
pg="${PG_BIN:+$PG_BIN/}"

# Names and phone numbers are inside: a short passphrase can be guessed.
if [ "${#BACKUP_PASSPHRASE}" -lt 24 ]; then
  echo "::error::BACKUP_PASSPHRASE is too short: at least 24 characters." >&2
  exit 1
fi

# A password with symbols breaks the address, and the database tools then
# print pieces of it. Said here, without printing anything.
rest="${SUPABASE_DB_URL#*://}"
if [[ "$SUPABASE_DB_URL" != postgres*://* || "${rest//[^@]/}" != "@" || "${rest%%@*}" =~ [][/?#[:space:]] ]]; then
  echo "::error::SUPABASE_DB_URL is not a valid address. The database password should have only letters and digits (Supabase → Project Settings → Database → Reset password), without [ ]." >&2
  exit 1
fi

day=$(date -u +%Y-%m-%d)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Accounts (auth), the app's data (public) and private helpers.
"${pg}pg_dump" "$SUPABASE_DB_URL" --format=custom --compress=9 \
  --schema=public --schema=private --schema=auth \
  --no-owner --no-privileges --file="$tmp/all.dump"

# A copy without the people in it is not a copy.
for table in "auth users" "public profiles" "public connections"; do
  set -- $table
  rows=$("${pg}pg_restore" --data-only --schema="$1" --table="$2" --file=- "$tmp/all.dump" \
    | awk '/^COPY /{on=1; next} /^\\\.$/{on=0} on{n++} END{print n+0}')
  echo "$1.$2: $rows rows"
  if [ "$rows" -eq 0 ]; then
    echo "::error::The copy has no $1.$2 — not saved." >&2
    exit 1
  fi
done

out="drivebond-$day.dump.gpg"
printf '%s' "$BACKUP_PASSPHRASE" | gpg --batch --yes --quiet --pinentry-mode loopback \
  --passphrase-fd 0 --symmetric --cipher-algo AES256 \
  --s2k-mode 3 --s2k-digest-algo SHA512 --s2k-count 65011712 \
  -o "$out" "$tmp/all.dump"

# And it opens again.
printf '%s' "$BACKUP_PASSPHRASE" | gpg --batch --quiet --pinentry-mode loopback \
  --passphrase-fd 0 --decrypt "$out" 2>/dev/null | cmp - "$tmp/all.dump"
echo "Saved $out ($(stat -c %s "$out") bytes)"
