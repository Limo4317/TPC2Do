#!/usr/bin/env bash
# TPC2Do self-hosting: official Supabase (Docker) + schema.sql + the web app behind HTTPS (Caddy).
# Usage:  ./setup.sh my-nas.local
set -euo pipefail
HOST="${1:?Usage: ./setup.sh <hostname or IP of this machine>}"
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(dirname "$HERE")"; SB="$HERE/supabase"
for c in git docker; do command -v "$c" >/dev/null || { echo "Please install $c first."; exit 1; }; done

if [ ! -d "$SB" ]; then
  git clone --depth 1 https://github.com/supabase/supabase "$HERE/.supabase-src"
  cp -r "$HERE/.supabase-src/docker" "$SB"; rm -rf "$HERE/.supabase-src"
  cp "$SB/.env.example" "$SB/.env"
  chmod 600 "$SB/.env"
  cat <<MSG

STOP: open $SB/.env and replace ALL example passwords and keys
(see https://supabase.com/docs/guides/self-hosting/docker). Also set:
  SITE_URL=https://$HOST
  API_EXTERNAL_URL=https://$HOST
  SUPABASE_PUBLIC_URL=https://$HOST
  ENABLE_EMAIL_AUTOCONFIRM=true     (no mail server needed)
Then run this script again.
MSG
  exit 0
fi
if [ "$(grep '^ANON_KEY=' "$SB/.env")" = "$(grep '^ANON_KEY=' "$SB/.env.example")" ] || [ "$(grep '^POSTGRES_PASSWORD=' "$SB/.env")" = "$(grep '^POSTGRES_PASSWORD=' "$SB/.env.example")" ]; then
  echo "The .env still contains the public example keys or password. Change them first."; exit 1
fi

( cd "$SB" && docker compose up -d )
echo "Waiting for the database and the auth tables ..."
for i in $(seq 1 60); do
  docker exec supabase-db psql -U postgres -d postgres -tAc "select to_regclass('auth.users')" 2>/dev/null | grep -q users && break
  sleep 3
done
docker exec -i supabase-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 < "$ROOT/schema.sql"

"$ROOT/scripts/collect.sh" "$HERE/www"
ANON="$(grep '^ANON_KEY=' "$SB/.env" | cut -d= -f2-)"
printf "window.TPC2DO_CONFIG = { SUPABASE_URL: 'https://%s', SUPABASE_ANON_KEY: '%s' };\n" "$HOST" "$ANON" > "$HERE/www/config.js"
( cd "$HERE" && TPC_HOST="$HOST" docker compose -f web.yml up -d )
echo "Done: https://$HOST"
