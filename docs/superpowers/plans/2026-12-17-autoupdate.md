# Nightly auto-update — implementation plan

**Goal:** every night the droplet pulls `snipe/snipe-it:v8-latest` and `caddy:2-alpine`. If neither image changed, it does nothing and sends nothing. If one changed, it recreates the stack, runs migrations, checks the site, and emails one message: success or failure.

**Decisions (made in the main chat; do not change them, stop and ask instead):**
- Track `snipe/snipe-it:v8-latest` (newest v8 release). Majors (v9) stay manual.
- Runs on the droplet as a systemd timer, not from a laptop. No Watchtower.
- Email **only** when an image changed (success or failure). Pull errors with nothing changed: log to the journal, exit non-zero, no email.
- No automatic rollback (migrations are one-way; DO keeps 7 days of DB backups).
- Mail goes through the same SMTP relay as Snipe-IT, sent with `curl` from the host (no new packages, no MTA). Credentials are read from the existing `/srv/inventory/.env.snipeit`; nothing new is stored on the host.
- Recipient: new vault key `autoupdate_notify_email: derek@rootaccess.org`.

## Global constraints

- Never print a secret: not in Ansible output, not in the script's output or journal, not in process arguments (`ps`). Pass the SMTP password to curl through `--config <(...)`, never `--user` on the command line.
- Gmail's relay rejects EHLO with a non-FQDN hostname (`421 4.7.0`). Set curl's EHLO name to the site domain by putting it in the URL path: `smtp://HOST:PORT/{{ snipeit_domain }}`. Use `--ssl-reqd` (STARTTLS on 587).
- The vault (`ops/vars/prod.yaml`) is edited only through pipes: `ansible-vault view vars/prod.yaml | <edit> | ansible-vault encrypt --output vars/prod.yaml.new - && mv vars/prod.yaml.new vars/prod.yaml`. Never write it decrypted to disk. Never print its contents. The vault password file is configured in `ansible.cfg`.
- Do not deploy, SSH to the server, or run playbooks against it. The main chat deploys.
- Commit to `main` with conventional-commit messages; do not push.

## Task 1: script and systemd units

Files:
- Create `ops/files/autoupdate.sh.j2` → rendered to `/usr/local/sbin/inventory-autoupdate` (root, 0755).
- Create `ops/files/inventory-autoupdate.service.j2` and `ops/files/inventory-autoupdate.timer.j2` → `/etc/systemd/system/`.

Script (`bash`, `set -euo pipefail`), in order:
1. `exec 9>/run/inventory-autoupdate.lock; flock -n 9 || exit 0`. `cd {{ project_root }}`.
2. Flag `--test-email`: send a test message ("[inventory] auto-update test") and exit. Used once after deploy to prove mail works.
3. For each service (`caddy`, `snipeit`): record the running container's image ID (`docker inspect -f '{{ "{{" }}.Image{{ "}}" }}' "$(docker compose ps -q SVC)"`) and, for snipeit, the running Snipe-IT version (`docker compose exec -T snipeit php -r 'echo (include "config/version.php")["app_version"];'`, tolerate failure as `unknown`).
4. `docker compose pull --quiet`. On failure: message to stderr, exit 1, no email.
5. For each service, compare the running image ID to the pulled one (`docker image inspect -f ... "$(docker compose config --images SVC)"` or equivalent). If none differ: exit 0 silently (no output at all).
6. `docker compose up -d`.
7. Migrations, same as `deploy.yaml`: retry `docker compose exec -T snipeit php artisan migrate --force --no-interaction` up to 20 times, 6 s apart; then `migrate:status --no-ansi` must not contain `Pending`.
8. Health: `curl -s -o /dev/null -w '%{http_code}' https://{{ snipeit_domain }}/login` until `200`, up to 5 minutes.
9. On success: `docker image prune -f`, read the new Snipe-IT version, email subject `[inventory] Updated: Snipe-IT OLD -> NEW` (or `[inventory] Updated: caddy` when only Caddy changed); body lists each changed service with old/new image IDs (short) and versions.
10. On any failure in steps 6–8: email subject `[inventory] Update FAILED at <step>`; body: changed services, the failing step, and the last 60 lines of `docker compose logs --no-color snipeit`. Exit 1. Use a trap or explicit checks so the failure email is always attempted.

Email function: parse `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD`, `MAIL_FROM_ADDR`, `MAIL_FROM_NAME` from `.env.snipeit` (values may be single-quoted: strip one pair of surrounding single quotes; the deploy's quote guard guarantees no single quotes inside). Build an RFC 5322 message (From, To, Subject, Date, Message-ID, plain-text body) in a temp file. Escape `\` and `"` in the password for curl's config syntax. Recipient is `{{ autoupdate_notify_email }}`.

Service: `Type=oneshot`, `ExecStart=/usr/local/sbin/inventory-autoupdate`, `TimeoutStartSec=30min`.
Timer: `OnCalendar=*-*-* 04:00:00 America/Los_Angeles`, `RandomizedDelaySec=15min`, `Persistent=true`, `WantedBy=timers.target`.

## Task 2: wire into deploy, vault, docs, tests

- `ops/deploy.yaml`: after "Start services" and the migration checks, add tasks (with `become: true`) that render the script and both units, then `systemd` with `daemon_reload: true`, `enabled: true`, `state: started` for `inventory-autoupdate.timer`. Rendering must not need `no_log` (the script holds no secrets).
- Vault: set `snipeit_image: snipe/snipe-it:v8-latest`; add `autoupdate_notify_email: derek@rootaccess.org`. Mirror both in `ops/vars/prod.example.yaml` (comment: v8-latest = newest v8 release, updated nightly).
- `README.md`: replace the "never `latest`" rule in the upgrade section with: the server follows `v8-latest` nightly at ~4am Pacific and emails only when it updated; majors are manual; how to pin (set an exact tag, `invoke deploy`); how to pause (`sudo systemctl disable --now inventory-autoupdate.timer`); how to see runs (`systemctl list-timers inventory-autoupdate.timer`, `journalctl -u inventory-autoupdate`); how to run now (`sudo systemctl start inventory-autoupdate`); test mail (`sudo inventory-autoupdate --test-email`).
- `ops/tests/check.sh`: render the three templates the same way the other templates are rendered there; `bash -n` the rendered script; `systemd-analyze verify` the rendered units if available (skip cleanly if it can't run in this environment); grep checks: script contains `flock -n`, `--ssl-reqd`, the EHLO domain in the smtp URL, never `--user`/`-u` with the password; `autoupdate_notify_email` present in the example vars (the existing vault-keys check then enforces the vault).
- Run `bash ops/tests/check.sh` from `ops/`; all `ok`. Commit.

Report back: files changed, test output, and anything you were unsure about.

---

# Round 2: maintenance page, backup, automatic rollback, skip bad releases

Builds on Round 1 (`ops/files/autoupdate.sh.j2` etc.). Same global constraints apply.

**Decisions (main chat; stop and ask rather than change):**
- Maintenance is done in **Caddy**, keyed on a flag file on the host: `/srv/inventory/maintenance/on`. Not Laravel's `artisan down` (it lives inside the container, which the update replaces).
- Maintenance, backup and rollback apply only when **snipeit** changed. A Caddy-only update: `up -d caddy`, public check, email; no maintenance, no dump.
- Backup = logical dump taken *after* maintenance is on (so nothing changes between dump and restore). Dumps are kept on the droplet, last 14.
- Restore = import into a **fresh database**, then swap it in with **one** `RENAME TABLE` statement (atomic in MySQL 8.4). The broken schema is kept as `<db>_failed` for inspection and dropped on the next successful update. The `snipeit` DB user has CREATE/DROP on `*.*` (checked).
- A release that failed is recorded and skipped on later nights until a different image appears. Skipping is silent (no email).
- If rollback itself fails, **maintenance stays on** and the email says so.
- No DB password on the host's process arguments: run `mysqldump`/`mysql` **inside the snipeit container** via `docker compose exec -T snipeit sh -c '...'`, using the container's own env (`DB_HOST`, `DB_PORT`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD`, `DB_SSL_CA_PATH`), with `MYSQL_PWD="$DB_PASSWORD"` set inside that shell. Stream dump/restore through stdin/stdout to/from host files.

## Task 3: Caddy maintenance page

- `ops/files/docker-compose.yml.j2`: mount `./maintenance:/srv/maintenance:ro` into `caddy`.
- `ops/files/Caddyfile.j2`: inside the site block, a `file` matcher on `/srv/maintenance/on` (use the block form with `root /srv/maintenance` and `try_files on`, or whatever `caddy validate` accepts that actually works). When it matches: `Retry-After: 300` header and a short plain HTML 503 page ("Root Access Inventory is updating. Back in a few minutes."). Otherwise `reverse_proxy snipeit:80` as now. Use `handle` blocks so the order is explicit. Keep `encode`.
- `ops/deploy.yaml`: ensure `{{ project_root }}/maintenance` exists (deploy:deploy 0755) before compose up. Do not create `on`.
- Test (in `check.sh`, using Docker locally like the existing Caddyfile validation): render a test Caddyfile for `:8080` (or a test site address that needs no TLS) whose upstream is a trivial container or `respond`, run `caddy:2-alpine` with a temp maintenance dir mounted, and assert: no flag → not 503; `touch on` → 503 with `Retry-After`; remove → not 503, **without restarting Caddy**. If this is too awkward with the real template, factor the maintenance matcher into a snippet both can import. Clean up containers.

## Task 4: backup, rollback, skip, in the script

New flow when snipeit changed (Caddy changes go along with it):
1. Pull (as now). Compute changed services. If snipeit's new image ID is listed in `/var/lib/inventory-autoupdate/skip-snipeit` → treat snipeit as unchanged. If nothing changed → exit 0 silently.
2. `docker tag <old snipeit image id> inventory/snipeit:rollback`.
3. Maintenance on: `touch {{ project_root }}/maintenance/on`.
4. Dump from the **still-running old** container: `mysqldump --single-transaction --no-tablespaces --routines --triggers --hex-blob --ssl-ca="$DB_SSL_CA_PATH" ...` (the client in the image is MariaDB's `mysqldump`; do not pass MySQL-only flags like `--set-gtid-purged`; check what it supports, e.g. `--skip-column-statistics` if needed) piped through `gzip` to `/var/backups/inventory/snipeit-<UTC timestamp>-<old version>.sql.gz` (dir root 0700, file 0600). Verify: `gzip -t` passes and the decompressed tail contains `-- Dump completed`. Prune to the newest 14. If the dump fails: maintenance off, email `[inventory] Update skipped: backup failed`, exit 1 (nothing was changed yet).
5. `up -d`, migrations, then the **internal** health check (the public URL shows the maintenance page now): from the caddy container, `wget` `http://snipeit/login` with `Host: {{ snipeit_domain }}` and `X-Forwarded-Proto: https` headers, no redirects followed, expect `200`, retry up to 5 min. (The main chat will confirm the headers produce a 200 on the live server; make the URL/headers easy to adjust in one place.)
6. Success: maintenance off; public `/login` 200 check (as Round 1); drop `<db>_failed` if it exists; `docker image prune -f` (after `docker rmi inventory/snipeit:rollback`); email "Updated".
7. Failure at step 5 (or the public check in 6) → rollback, maintenance stays on throughout:
   a. `docker tag inventory/snipeit:rollback <snipeit image ref>`; `docker compose up -d --no-deps --force-recreate snipeit`.
   b. Restore: drop `<db>_restore` if it exists, create it, import the dump into it (`gunzip -c dump | docker compose exec -T snipeit sh -c 'MYSQL_PWD=... mysql ... <db>_restore'`). If the import fails, stop here (no swap).
   c. Swap: build one statement `RENAME TABLE <db>.t1 TO <db>_failed.t1, ..., <db>_restore.t1 TO <db>.t1, ...` (create `<db>_failed` first, dropping an old one; tables in `<db>` that aren't in the dump also move to `<db>_failed`). Then drop the empty `<db>_restore`.
   d. `docker compose restart snipeit`; internal health check.
   e. Record the failed new image ID in `/var/lib/inventory-autoupdate/skip-snipeit` (dir root 0700).
   f. If a–d all succeeded: maintenance off, public check, email `[inventory] Update to <new version> FAILED, rolled back to <old version>` (failing step + log tail). If any of a–d failed: leave maintenance ON, email `[inventory] Update FAILED and rollback FAILED: site is in maintenance mode` with the step, log tail, and the dump path.
8. `--test-email` stays. Add `--maintenance on|off` as a convenience (just touches/removes the flag).

Tests (local, no server):
- Extend `check.sh` with the restore/swap logic against a throwaway `mysql:8.4` container if the repo's existing local MySQL smoke test pattern makes that practical: create a DB with two tables + rows, dump it with the same flags (using a MariaDB-client container or the snipe-it image's client), add a third table and change a row (simulating a migration), run the restore+swap function, assert the DB matches the dump and `<db>_failed` holds the changed tables. Factor the restore/swap into a function the test can call. If impractical, say so in your report and test the generated SQL text instead.
- Keep all existing checks green.

README: maintenance flag (on/off by hand), where dumps live and how many, what a "FAILED, rolled back" email means and what to do, what "rollback FAILED" means (site stays in maintenance; restore by hand from the named dump; turn maintenance off), that a skipped release is listed in `/var/lib/inventory-autoupdate/skip-snipeit` (delete the line to retry), and that a manual `invoke deploy` would deploy whatever `v8-latest` points to, skipped or not.

---

# Round 3: review fixes (`ops/files/autoupdate.sh.j2`, tests, units)

1. Latch: a normal run exits 1 (no pull, no email) if `maintenance/on` or `/var/lib/inventory-autoupdate/needs-attention` exists. Failed image ID goes in the skip list before rollback is attempted; a failed rollback writes `needs-attention` (time, step, dump path). Only the operator removes it.
2. Image refs from `docker compose config --images "$svc"`; a stopped container, or an undeterminable pulled image ID, is an error (exit 1, no changes, no email).
3. Internal health check runs curl inside the snipeit container (first response must be 200). Caddy is updated after the snipeit flow; a Caddy failure is reported in the same email and never triggers a DB rollback.
4. EXIT/ERR trap: if the script dies while it holds maintenance mode, send "Update ABORTED at line N" and write `needs-attention`. Backup prune is `|| true`. `TimeoutStartSec=60min`.
5. Timeouts: SMTP `--connect-timeout 10 --max-time 60`; public check `--max-time 15`.
6. `--maintenance` works without the lock; `--test-email` takes it or says "an update is running" and exits 1.
7. A skipped release re-tags the running image ID onto the ref.
8. Jinja values assigned in bash use `| quote`.
9. `restore_swap`: `SET SESSION lock_wait_timeout=60`, consistent backtick quoting, line-by-line table lists.
10. `--ssl-verify-server-cert` with `--ssl-ca`.
11. Emails read the new version only after a successful recreate, else "image <short id>".
12. Log tails: strip `\r`, cut lines to 900 chars.
13. Rollback after a failed public check says edits made on the new version were discarded.
14. `check.sh`: stricter credential-flag guard; `systemd-analyze` skips only when it can't run here.
Tests: `ops/tests/autoupdate_flow.sh` runs the rendered script against stub `docker`/`curl` (scenarios a-i).
