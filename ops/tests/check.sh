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
grep -qE "^retries *= *[3-9]" ansible.cfg || { echo "FAIL ansible.cfg must retry dropped SSH connections"; exit 1; }
# re-runs must not disrupt a live host
grep -q 'state: reset' tasks/ufw.yaml && { echo "FAIL ufw.yaml resets the firewall on every run"; exit 1; }
grep -qE '^- name: Restart docker' tasks/docker.yaml && { echo "FAIL docker is restarted unconditionally; use the handler"; exit 1; }
grep -q 'notify: Restart docker' tasks/docker.yaml || { echo "FAIL daemon.json change must notify the docker handler"; exit 1; }
grep -q 'bootstrapped_marker.stat.exists' tasks/common.yaml || { echo "FAIL full upgrade must be first-run only"; exit 1; }
invoke --dry bootstrap --user=deploy --upgrade 2>&1 | grep -q 'upgrade=true' || { echo "FAIL --upgrade not passed"; exit 1; }
ok "bootstrap playbook"

# --- Task 2: templates render and validate
ansible-playbook tests/render.yaml >/dev/null
docker compose -f .rendered/docker-compose.yml config -q
docker run --rm -v "$PWD/.rendered/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2-alpine \
  caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 || { echo "FAIL Caddyfile invalid"; exit 1; }
for k in APP_KEY APP_URL DB_HOST DB_PASSWORD DB_SSL_CA_PATH DB_SSL_VERIFY_SERVER \
         PUBLIC_AWS_ENDPOINT PRIVATE_AWS_BUCKET_ROOT MAIL_FROM_ADDR MAIL_EHLO_DOMAIN APP_TRUSTED_PROXIES; do
  grep -q "^$k=." .rendered/.env.snipeit || { echo "FAIL .env.snipeit missing $k"; exit 1; }
done
for kv in PUBLIC_S3_PROXY=true SECURE_COOKIES=true; do
  grep -q "^$kv$" .rendered/.env.snipeit || { echo "FAIL .env.snipeit must set $kv"; exit 1; }
done
true && (cd .rendered && touch db-ca.crt && docker compose config 2>/dev/null) | grep -qF 'MAIL_PASSWORD: pa$$$$w0rd$$x' \
  || { echo "FAIL compose mangles a \$ in secrets (quote values with single quotes)"; exit 1; }
grep -q 'snipe/snipe-it:v8.8.6' .rendered/docker-compose.yml || { echo "FAIL image not rendered from snipeit_image"; exit 1; }
ok "templates render and validate"

# --- Auto-update: script and systemd units
bash -n .rendered/autoupdate.sh || { echo "FAIL rendered autoupdate.sh has a syntax error"; exit 1; }
grep -q 'flock -n' .rendered/autoupdate.sh || { echo "FAIL autoupdate.sh must take a lock"; exit 1; }
grep -q -- '--ssl-reqd' .rendered/autoupdate.sh || { echo "FAIL autoupdate.sh must require STARTTLS"; exit 1; }
grep -qF 'smtp://${host}:${port}/inventory.rootaccess.org' .rendered/autoupdate.sh || { echo "FAIL smtp URL must carry the site domain as the EHLO name"; exit 1; }
! grep -vE 'DB_USERNAME|date -u' .rendered/autoupdate.sh | grep -qE -- '(--user([=[:space:]]|$)|[[:space:]]-u([[:space:]]|"|'"'"'|\$|=))' || { echo "FAIL autoupdate.sh must not pass credentials with --user/-u"; exit 1; }
grep -q 'notify@example.com' .rendered/autoupdate.sh || { echo "FAIL autoupdate.sh must mail autoupdate_notify_email"; exit 1; }
grep -q '^autoupdate_notify_email:' vars/prod.example.yaml || { echo "FAIL prod.example.yaml missing autoupdate_notify_email"; exit 1; }
grep -q 'snipe/snipe-it:v8-latest' vars/prod.example.yaml || { echo "FAIL prod.example.yaml must track v8-latest"; exit 1; }
if command -v systemd-analyze >/dev/null 2>&1; then
  vdir="$(mktemp -d)"
  cp .rendered/inventory-autoupdate.service .rendered/inventory-autoupdate.timer "$vdir/"
  printf '#!/bin/sh\n' > "$vdir/inventory-autoupdate"; chmod +x "$vdir/inventory-autoupdate"
  sed -i "s|/usr/local/sbin/inventory-autoupdate|$vdir/inventory-autoupdate|" "$vdir/inventory-autoupdate.service"
  if verify_out="$(systemd-analyze verify "$vdir/inventory-autoupdate.service" "$vdir/inventory-autoupdate.timer" 2>&1)"; then
    ok "systemd units verify"
  elif echo "$verify_out" | grep -qiE 'failed to connect to (system )?bus|no (such )?(file or directory).*(dbus|systemd)|system has not been booted|running in a chroot|operation not permitted'; then
    echo "skip systemd-analyze verify (cannot run here)"
  else
    echo "FAIL systemd-analyze verify: $verify_out"; rm -rf "$vdir"; exit 1
  fi
  rm -rf "$vdir"
else
  echo "skip systemd-analyze verify (not installed)"
fi
ok "auto-update script and units"

# --- Maintenance page and restore/swap (local Docker)
grep -q 'maintenance:/srv/maintenance:ro' .rendered/docker-compose.yml || { echo "FAIL caddy must mount the maintenance dir"; exit 1; }
grep -q 'maintenance' deploy.yaml || { echo "FAIL deploy.yaml must create the maintenance dir"; exit 1; }
bash tests/caddy_maintenance.sh || { echo "FAIL caddy maintenance test"; exit 1; }
ok "caddy maintenance page"
bash tests/restore_swap.sh || { echo "FAIL restore/swap test"; exit 1; }
ok "database restore and swap"
bash tests/autoupdate_flow.sh || { echo "FAIL autoupdate flow scenarios"; exit 1; }
ok "auto-update flow scenarios"

# --- Task 4: db and deploy playbooks
ansible-playbook --syntax-check db.yaml deploy.yaml >/dev/null
[ "$(grep -c 'no_log: true' deploy.yaml)" -ge 2 ] || { echo "FAIL deploy.yaml must hide DB secrets with no_log"; exit 1; }
grep -q 'that:' deploy.yaml || { echo "FAIL deploy.yaml must assert doctl returned DB host/password/CA"; exit 1; }
grep -q 'sql_require_primary_key' db.yaml || { echo "FAIL db.yaml must turn off sql_require_primary_key"; exit 1; }
ansible-playbook tests/droplet_lookup.yaml >/dev/null || { echo "FAIL droplet lookup fixture (run: ansible-playbook tests/droplet_lookup.yaml)"; exit 1; }
grep -q 'migrate:status' deploy.yaml || { echo "FAIL deploy.yaml must check Snipe-IT's migrations ran"; exit 1; }
if awk '/Stop if doctl returned nothing usable/{f=1} f&&/no_log: true/{print; exit} f&&/fail_msg/{exit}' deploy.yaml | grep -q no_log; then
  echo "FAIL the doctl assert must not use no_log (it hides fail_msg)"; exit 1; fi
out="$(ansible-playbook -vvv tests/quote_guard.yaml 2>&1)" || { echo "FAIL quote guard rejected good values"; exit 1; }
! echo "$out" | grep -qE 'SECRET(KEY|DB|SPACES)VALUE|SECRET\$SMTP' || { echo "FAIL quote guard prints secret values with -vvv"; exit 1; }
out="$(ansible-playbook -vvv tests/quote_guard.yaml -e '{"bad_password": "SECRETit'"'"'s"}' 2>&1)" && { echo "FAIL quote guard accepted a single quote"; exit 1; }
echo "$out" | grep -q "smtp_password" || { echo "FAIL quote guard must name the bad key"; exit 1; }
! echo "$out" | grep -q "SECRETit" || { echo "FAIL quote guard prints the bad value"; exit 1; }
grep -q "view_credentials" deploy.yaml || { echo "FAIL deploy.yaml must reject a masked (********) DB password and name the missing scope"; exit 1; }
grep -qE "databases user get .* --show" deploy.yaml || { echo "FAIL deploy.yaml must pass --show (doctl 2.18+ masks passwords otherwise)"; exit 1; }
ok "db and deploy playbooks"

# --- Task 5: invoke entry points (--dry prints commands without running them)
out="$(invoke --dry setup --host=203.0.113.10 --skip-dns-check 2>&1)" || { echo "FAIL setup --dry: $out"; exit 1; }
out_setup="$out"
order="$(echo "$out" | grep -oE '(db|bootstrap|deploy)\.yaml' | tr '\n' ' ')"
[ "$order" = "db.yaml bootstrap.yaml deploy.yaml " ] || { echo "FAIL setup order: $order"; exit 1; }
echo "$out" | grep -q 'ansible_user=root' || { echo "FAIL setup must bootstrap as root"; exit 1; }
echo "$out" | grep -q 'ansible_host=203.0.113.10' || { echo "FAIL setup must target --host"; exit 1; }
echo "$out" | grep -q 'droplet_ip=203.0.113.10' || { echo "FAIL setup must pass droplet_ip to db.yaml"; exit 1; }
invoke --dry setup --host=203.0.113.10 --skip-dns-check --bootstrap-user=deploy 2>&1 | grep -q 'ansible_user=deploy' \
  || { echo "FAIL --bootstrap-user not passed"; exit 1; }
if out="$(invoke --dry setup --host=203.0.113.10 2>&1)"; then echo "FAIL setup must refuse when DNS doesn't match"; exit 1; fi
echo "$out" | grep -q 'does not resolve to 203.0.113.10' || { echo "FAIL DNS message: $out"; exit 1; }
echo "$out_setup" | grep -q 'ansible_ssh_private_key_file=~/.ssh/id_ed25519_rootaccess_deploy' \
  || { echo "FAIL bootstrap as root must use the DO-registered key"; exit 1; }
invoke --dry setup --host=203.0.113.10 --skip-dns-check --root-key=~/.ssh/other 2>&1 | grep -q 'ansible_ssh_private_key_file=~/.ssh/other' \
  || { echo "FAIL --root-key not passed"; exit 1; }
invoke --dry setup --host=203.0.113.10 --skip-dns-check --bootstrap-user=deploy 2>&1 | grep 'bootstrap.yaml' | grep -q 'private_key_file' \
  && { echo "FAIL bootstrap as deploy must keep the inventory key"; exit 1; }
invoke --dry deploy --no-pull 2>&1 | grep -q 'pull=false' || { echo "FAIL deploy --no-pull"; exit 1; }
invoke --dry kick --caddy 2>&1 | grep -q 'restart caddy' || { echo "FAIL kick --caddy"; exit 1; }
ok "invoke tasks"

# --- Task 6: encrypted vault
[ "$(head -1 vars/prod.yaml 2>/dev/null)" = '$ANSIBLE_VAULT;1.1;AES256' ] || { echo "FAIL vars/prod.yaml missing or not encrypted"; exit 1; }
ansible-vault view vars/prod.yaml | grep -q '^snipeit_app_key: "base64:' || { echo "FAIL vault has no snipeit_app_key"; exit 1; }
missing="$(comm -23 <(grep -oE '^[a-z_]+:' vars/prod.example.yaml | sort) <(ansible-vault view vars/prod.yaml | grep -oE '^[a-z_]+:' | sort))"
[ -z "$missing" ] || { echo "FAIL vault is missing keys: $missing"; exit 1; }
ok "vault"

