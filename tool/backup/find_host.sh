#!/usr/bin/env bash
# Finds the server's "Session pooler" host, so nobody has to look for it in
# Supabase (it can't be worked out from the region: the number changes).
#   SUPABASE_REF  the project's id (public: it is in the server's address)
#   PG_BIN        folder of psql (optional)
# Asks each of Supabase's own hosts "do you know this project?" WITHOUT a
# password, and prints the one that asks for it.
set -euo pipefail
: "${SUPABASE_REF:?missing}"
pg="${PG_BIN:+$PG_BIN/}"

# Frankfurt first: that's where the project was opened (docs/setup-guide.md).
regions="eu-central-1 eu-central-2 eu-west-1 eu-west-2 eu-west-3 eu-north-1
  us-east-1 us-east-2 us-west-1 us-west-2 ca-central-1 sa-east-1
  ap-south-1 ap-southeast-1 ap-southeast-2 ap-northeast-1 ap-northeast-2"
for region in $regions; do
  for n in 0 1 2 3; do
    host="aws-$n-$region.pooler.supabase.com"
    said=$(env -u PGPASSWORD PGPASSFILE=/dev/null PGCONNECT_TIMEOUT=8 "${pg}psql" -w -tA -c "select 1" \
      "host=$host port=5432 user=postgres.$SUPABASE_REF dbname=postgres sslmode=require" 2>&1 || true)
    if [[ "$said" == *"no password supplied"* ]]; then
      echo "$host"
      exit 0
    fi
    echo "$host: $(tail -n 1 <<<"$said" | cut -c1-160)" >&2
  done
done
echo "::error::None of Supabase's hosts knows this project." >&2
exit 1
