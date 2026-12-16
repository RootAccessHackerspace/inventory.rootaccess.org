#!/usr/bin/env bash
# Boots snipe/snipe-it against MySQL with sql_require_primary_key (default ON) and waits for /setup.
# Usage: tests/smoke/run.sh [ON|OFF]. Exits 0 only when /setup answers 200 AND migrations logged no SQL error
# (/setup still answers 200 over a half-migrated database, so the status alone proves nothing).
set -uo pipefail
cd "$(dirname "$0")"
export PK_REQUIRED="${1:-ON}"
export APP_KEY
APP_KEY="$(docker run --rm snipe/snipe-it:v8.8.6 php artisan key:generate --show 2>/dev/null | grep -o 'base64:.*' || true)"
[ -n "$APP_KEY" ] || APP_KEY="base64:$(openssl rand -base64 32)"
trap 'docker compose down -v >/dev/null 2>&1' EXIT
docker compose up -d --quiet-pull >/dev/null 2>&1 || { echo "compose up failed"; exit 1; }
code=000
for _ in $(seq 1 60); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8099/setup || true)"
  [ "$code" = 200 ] && break
  sleep 3
done
echo "sql_require_primary_key=$PK_REQUIRED -> /setup HTTP $code"
errors="$(docker compose logs snipeit 2>&1 | grep -E 'SQLSTATE' | sort -u | cut -c1-220)"
[ -n "$errors" ] && { echo "migration errors:"; echo "$errors" | tail -5; }
[ "$code" = 200 ] && [ -z "$errors" ]
