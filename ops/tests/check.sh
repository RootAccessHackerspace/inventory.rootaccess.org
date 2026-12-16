#!/usr/bin/env bash
# Single test entry point. Run from anywhere; exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/.."

ok() { printf 'ok  %s\n' "$1"; }

# --- Task 1: bootstrap playbook
ansible-playbook --syntax-check bootstrap.yaml
if grep -q github bootstrap.yaml; then echo "FAIL bootstrap.yaml still imports github tasks"; exit 1; fi
for setting in 'PermitRootLogin no' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' 'PubkeyAuthentication yes'; do
  grep -q "$setting" tasks/sshd.yaml || { echo "FAIL sshd.yaml does not set: $setting"; exit 1; }
done
grep -q 'sshd_config.d/00-hardening.conf' tasks/sshd.yaml || { echo "FAIL sshd settings not in a first-sorting drop-in"; exit 1; }
ok "bootstrap playbook"

# --- Task 2: templates render and validate
ansible-playbook tests/render.yaml >/dev/null
docker compose -f .rendered/docker-compose.yml config -q
docker run --rm -v "$PWD/.rendered/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2-alpine \
  caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 || { echo "FAIL Caddyfile invalid"; exit 1; }
for k in APP_KEY APP_URL DB_HOST DB_PASSWORD DB_SSL_CA_PATH DB_SSL_VERIFY_SERVER \
         PUBLIC_AWS_ENDPOINT PRIVATE_AWS_BUCKET_ROOT MAIL_FROM_ADDR APP_TRUSTED_PROXIES; do
  grep -q "^$k=." .rendered/.env.snipeit || { echo "FAIL .env.snipeit missing $k"; exit 1; }
done
grep -q 'snipe/snipe-it:v8.8.6' .rendered/docker-compose.yml || { echo "FAIL image not pinned to v8.8.6"; exit 1; }
ok "templates render and validate"

# --- Task 4: db and deploy playbooks
ansible-playbook --syntax-check db.yaml deploy.yaml >/dev/null
[ "$(grep -c 'no_log: true' deploy.yaml)" -ge 2 ] || { echo "FAIL deploy.yaml must hide DB secrets with no_log"; exit 1; }
grep -q 'that:' deploy.yaml || { echo "FAIL deploy.yaml must assert doctl returned DB host/password/CA"; exit 1; }
grep -q 'sql_require_primary_key' db.yaml || { echo "FAIL db.yaml must turn off sql_require_primary_key"; exit 1; }
ok "db and deploy playbooks"
