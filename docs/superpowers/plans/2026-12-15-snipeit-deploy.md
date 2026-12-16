# Snipe-IT Deploy Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A new repo, `~/dev/inventory`, where `invoke setup --host=<ip>` takes a fresh Ubuntu 24.04 droplet to Snipe-IT live at `https://inventory.rootaccess.org`, backed by a DO managed MySQL cluster and DO Spaces.

**Architecture:** A copy of rootaccess.org's `ops/` layout (Ansible + invoke + Vault). Three playbooks: `db.yaml` runs locally and configures the cluster with `doctl`; `bootstrap.yaml` hardens the droplet and installs Docker; `deploy.yaml` renders config and runs a two-service compose stack (Caddy + `snipe/snipe-it`). `invoke setup` chains them.

**Tech Stack:** Ansible (ansible.posix 2.2.2, community.general 13.2.0), invoke, Docker Compose, Caddy 2, `snipe/snipe-it:v8.8.6`, doctl, DO managed MySQL 8, DO Spaces.

**Spec:** `docs/superpowers/specs/2026-12-15-snipeit-deploy-design.md`

## Global Constraints

- Source to copy from: `/home/derek/dev/rootaccess.org/ops/`. Never modify anything under `/home/derek/dev/rootaccess.org/`. Never read or print its `ops/vars/prod.yaml` except through the copy script in Task 6, which must not print values.
- Image: `snipe/snipe-it:v8.8.6`, pinned. Never use `latest`.
- Domain `inventory.rootaccess.org`. Server directory `/srv/inventory`. Vault password file `~/.ansible/inventory.vault`. Deploy SSH key `~/.ssh/id_ed25519_rootaccess_inventory`.
- DB: `DB_CONNECTION=mysql`, port `25060`, private (VPC) host, `DB_SSL=true`, `DB_SSL_IS_PAAS=true`, `DB_SSL_VERIFY_SERVER=true`, `DB_SSL_CA_PATH=/etc/snipeit/db-ca.crt`. Database and user both named `snipeit`.
- DB host and password come from `doctl` at deploy time and are never written to the vault or to git. Tasks that handle them use `no_log: true`.
- Uploads: `PUBLIC_FILESYSTEM_DISK=s3_public`, `PRIVATE_FILESYSTEM_DISK=s3_private`, one dedicated bucket, roots `public` and `private`.
- Mail: `MAIL_FROM_ADDR=inventory@rootaccess.org`, `MAIL_FROM_NAME="Root Access Inventory"`, SMTP credentials copied from the website's vault.
- `APP_TIMEZONE=America/Los_Angeles`, `APP_URL=https://inventory.rootaccess.org`, `APP_ENV=production`, `APP_DEBUG=false`, `APP_TRUSTED_PROXIES=172.16.0.0/12`.
- The image runs migrations (`startup.sh`) and the scheduler (supervisord `run_schedule`) itself. Don't add either.
- Commits stay local. Don't create a GitHub repo or push; that's the user's call after review.
- Local tools missing today: `doctl` (install with `sudo pacman -S doctl`, then `doctl auth init`). Tasks 1–5 don't need it.

## Review Focus

1. **Re-running `invoke setup` on a box that's already set up** (root login is off by then): `--bootstrap-user=deploy` must work, and `db.yaml` must not create a second DB user or a duplicate firewall rule. Pinned in Task 4 (idempotence guards) and Task 7 (re-run step).
2. **`doctl` not logged in, or a wrong cluster ID:** `deploy` must stop before rendering `.env.snipeit`, never write an empty `DB_PASSWORD`. Pinned by the `assert` in Task 4 and its check in Task 5.
3. **DNS not yet pointing at the droplet:** Caddy fails to get a certificate quietly. `invoke setup` must refuse to start when `inventory.rootaccess.org` doesn't resolve to `--host`, unless `--skip-dns-check`. Pinned in Task 5.
4. **`sql_require_primary_key` left on:** migrations may fail on first boot. Task 3's smoke test runs MySQL with it on to learn whether Snipe-IT v8.8.6 actually trips it, and `db.yaml` turns it off regardless.
5. **Uploaded asset photos must load in a browser** (public-read in Spaces). Only checkable live: Task 7, step "upload a photo".

---

### Task 1: Repo scaffold and bootstrap playbook

**Files:**
- Create: `.gitignore`, `ops/ansible.cfg`, `ops/inventory.yaml`, `ops/requirements.yml`, `ops/bootstrap.yaml`
- Create (copied verbatim): `ops/tasks/{common,swap,user,ufw,docker,sshd}.yaml` from rootaccess.org
- Create: `ops/files/deploy.key.pub`
- Test: `ops/tests/check.sh`

**Interfaces:**
- Produces: `ops/tests/check.sh`, the single test entry point that later tasks add to; run from `ops/`, exits non-zero on the first failure. Host alias `inventory` in group `prod`.

- [ ] **Step 1:** `git init -b main` in `~/dev/inventory` (the `docs/` folder is already there). `.gitignore`: `*.retry`, `ops/.rendered/`, `ops/files/*.key` (private keys never committed).
- [ ] **Step 2:** Copy the six task files unchanged. Leave out `github.yaml`: there's no repo to clone on the server.
- [ ] **Step 3:** `ansible.cfg` is rootaccess.org's with `vault_password_file = ~/.ansible/inventory.vault`. `inventory.yaml`: group `prod`, host `inventory`, `ansible_host: inventory.rootaccess.org`, `ansible_user: deploy`, `ansible_ssh_private_key_file: ~/.ssh/id_ed25519_rootaccess_inventory`. `requirements.yml` is copied unchanged. `bootstrap.yaml` is rootaccess.org's with the `github.yaml` import removed and the name `Bootstrap inventory host`.
- [ ] **Step 4:** `ssh-keygen -t ed25519 -N '' -C deploy@inventory -f ~/.ssh/id_ed25519_rootaccess_inventory` (skip if it exists), then copy the `.pub` to `ops/files/deploy.key.pub`. `tasks/user.yaml` already reads `files/deploy.key.pub`.
- [ ] **Step 5: Write the test.** `ops/tests/check.sh` (bash, `set -euo pipefail`, `cd` to its parent `ops/`), first check: `ansible-playbook --syntax-check bootstrap.yaml`. Then assert `grep -q github bootstrap.yaml` is false.
- [ ] **Step 6:** Run `ansible-galaxy collection install -r requirements.yml`, then `bash tests/check.sh`. Expected: `playbook: bootstrap.yaml` and exit 0.
- [ ] **Step 7:** Commit: `chore: scaffold ops from rootaccess.org with bootstrap playbook`.

### Task 2: Stack templates and render test

**Files:**
- Create: `ops/files/docker-compose.yml.j2`, `ops/files/Caddyfile.j2`, `ops/files/env.snipeit.j2`
- Create: `ops/vars/prod.example.yaml` (unencrypted, placeholder values, every vault key)
- Create: `ops/tests/vars.yaml` (fake values, the same keys plus the doctl-sourced facts), `ops/tests/render.yaml`
- Modify: `ops/tests/check.sh`

**Interfaces:**
- Produces vault keys (exact names, used by Tasks 4–6): `snipeit_domain`, `snipeit_image`, `snipeit_app_key`, `do_db_cluster_id`, `spaces_bucket`, `spaces_region`, `spaces_access_key_id`, `spaces_secret_access_key`, `smtp_host`, `smtp_port`, `smtp_user`, `smtp_password`, `mail_from_addr`, `mail_from_name`.
- Produces facts the template expects from Task 4: `db_host`, `db_password`. Constants in the template: DB name and user `snipeit`, port `25060`.
- `tests/render.yaml`: a localhost play that loads `tests/vars.yaml` and renders both templates plus the compose file into `ops/.rendered/`.

- [ ] **Step 1: Write the test** (append to `check.sh`): run `ansible-playbook tests/render.yaml`; then
  - `docker compose -f .rendered/docker-compose.yml config -q` succeeds;
  - `docker run --rm -v "$PWD/.rendered/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2-alpine caddy validate --config /etc/caddy/Caddyfile` succeeds;
  - for each of `APP_KEY APP_URL DB_HOST DB_PASSWORD DB_SSL_CA_PATH DB_SSL_VERIFY_SERVER PUBLIC_AWS_ENDPOINT PRIVATE_AWS_BUCKET_ROOT MAIL_FROM_ADDR APP_TRUSTED_PROXIES`, `grep -q "^$k=." .rendered/.env.snipeit` (present and non-empty);
  - `grep -q 'snipe/snipe-it:v8.8.6' .rendered/docker-compose.yml`.
- [ ] **Step 2:** Run `bash tests/check.sh`. Expected: FAIL, because `tests/render.yaml` is missing.
- [ ] **Step 3: `docker-compose.yml.j2`** (rendered to `docker-compose.yml`). `caddy`: `caddy:2-alpine`, ports 80/443, `./Caddyfile` read-only, volumes `caddy_data` and `caddy_config`, `restart: unless-stopped`. `snipeit`: `image: {{ snipeit_image }}`, `env_file: .env.snipeit`, `expose: ['80']`, volumes `snipeit_data:/var/lib/snipeit` and `./db-ca.crt:/etc/snipeit/db-ca.crt:ro`, `restart: unless-stopped`.
- [ ] **Step 4: `Caddyfile.j2`.** One site block, `{{ snipeit_domain }}`, with `encode zstd gzip` and `reverse_proxy snipeit:80`.
- [ ] **Step 5: `env.snipeit.j2`.** Every value in Global Constraints, plus: `DB_DATABASE=snipeit`, `DB_USERNAME=snipeit`, `DB_PASSWORD="{{ db_password }}"`, `DB_HOST={{ db_host }}`. Spaces: endpoint `https://{{ spaces_region }}.digitaloceanspaces.com`, URL `https://{{ spaces_bucket }}.{{ spaces_region }}.digitaloceanspaces.com`, the same key, region and bucket for `PUBLIC_AWS_*` and `PRIVATE_AWS_*`, `*_AWS_PATH_STYLE=false`, roots `public` and `private`. Mail: `MAIL_MAILER=smtp` and `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD` from the smtp keys. Quote every secret.
- [ ] **Step 6:** Write `tests/vars.yaml`, `vars/prod.example.yaml` and `tests/render.yaml`. Run `bash tests/check.sh`. Expected: PASS.
- [ ] **Step 7:** Commit: `feat: compose stack, Caddyfile and Snipe-IT env templates`.

### Task 3: Local smoke test of the image against MySQL with primary keys required

Learns whether v8.8.6's migrations trip `sql_require_primary_key`, and proves the image, `APP_KEY` format and env shape boot. Local only: no SSL, local disks.

**Files:**
- Create: `ops/tests/smoke/docker-compose.yml`, `ops/tests/smoke/run.sh`

**Interfaces:**
- Consumes: the `snipeit_image` value from Task 2.

- [ ] **Step 1:** Compose with `mysql:8.4` (`command: --sql-require-primary-key=ON`, root password and a `snipeit` database/user via env, healthcheck `mysqladmin ping`) and `snipe/snipe-it:v8.8.6` (port `127.0.0.1:8099:80`, `APP_KEY` generated by `run.sh`, `DB_CONNECTION=mysql`, `DB_HOST=mysql`, `APP_URL=http://localhost:8099`, `depends_on` healthy).
- [ ] **Step 2:** `run.sh`: generate a key with `docker run --rm snipe/snipe-it:v8.8.6 php artisan key:generate --show` (if that fails, `echo "base64:$(openssl rand -base64 32)"`), `up -d`, poll `curl -fsS -o /dev/null -w '%{http_code}' http://localhost:8099/setup` for up to 180 s, print `docker compose logs snipeit | grep -iE 'primary key|SQLSTATE|Migrat' | tail -20`, then `down -v` in a `trap`.
- [ ] **Step 3:** Run `bash tests/smoke/run.sh`. Record the result in the commit message: either "PK-required migrations pass" (HTTP 200) or the SQLSTATE error (expected 3750). Either outcome is a pass for this task: the point is to know. If it fails, re-run with `--sql-require-primary-key=OFF` and confirm a 200, which proves `db.yaml` step 1 is the fix.
- [ ] **Step 4:** Commit: `test: local smoke test of snipe-it against PK-required MySQL`.

### Task 4: `db.yaml` and `deploy.yaml`

**Files:**
- Create: `ops/db.yaml`, `ops/deploy.yaml`
- Modify: `ops/tests/check.sh`

**Interfaces:**
- Consumes: the vault keys from Task 2; `tasks/` from Task 1.
- `db.yaml`: `hosts: localhost`, `connection: local`, `gather_facts: false`, `vars_files: vars/prod.yaml`, required extra var `droplet_ip`.
- `deploy.yaml`: `hosts: all`, `remote_user: deploy`, `vars_files: vars/prod.yaml`, var `project_root: /srv/inventory`, var `pull: true`.

- [ ] **Step 1: Write the test** (append to `check.sh`): `ansible-playbook --syntax-check db.yaml deploy.yaml`; `grep -c 'no_log: true' deploy.yaml` ≥ 2; `grep -q 'that:' deploy.yaml` (the assert exists). Run it. Expected: FAIL, because the files are missing.
- [ ] **Step 2: `db.yaml` tasks, in order:**
  1. `doctl databases configuration update {{ do_db_cluster_id }} --engine mysql --config-json '{"sql_require_primary_key": false}'`, guarded by first reading `doctl databases configuration get … --engine mysql -o json` and only running when the value isn't already `false`.
  2. `doctl databases db list {{ id }} --format Name --no-header`; create `snipeit` only if absent.
  3. `doctl databases user list {{ id }} --format Name --no-header`; `doctl databases user create {{ id }} snipeit` only if absent.
  4. Find the droplet ID: `doctl compute droplet list --format ID,PublicIPv4 --no-header`, pick the row whose IP equals `droplet_ip`, and `fail` with "no droplet with IP …" if none.
  5. `doctl databases firewalls list {{ id }} --format Type,Value --no-header`; `doctl databases firewalls append {{ id }} --rule droplet:<id>` only if that rule is absent.
- [ ] **Step 3: `deploy.yaml` tasks, in order:**
  1. `delegate_to: localhost`, `run_once`, `changed_when: false`, `no_log: true`: register `doctl databases connection {{ id }} --private --format Host --no-header`, `doctl databases user get {{ id }} snipeit --format Password --no-header`, and `doctl databases get-ca {{ id }} --format Certificate --no-header`.
  2. `set_fact` `db_host`, `db_password`, `db_ca` (the cert is base64: `| b64decode`; if it already starts with `-----BEGIN`, use it as is).
  3. `assert` that all three are non-empty and that `db_ca` contains `BEGIN CERTIFICATE`, with `fail_msg` "doctl returned no DB host/password/CA. Is doctl logged in, and is do_db_cluster_id right?". Uses `no_log: true`.
  4. Make sure `{{ project_root }}` exists (become, owner `deploy`, `0755`).
  5. Write `db-ca.crt` from `db_ca` (`0644`), render `.env.snipeit` (`0600`, `no_log: true`), `Caddyfile` (notify `Restart Caddy`), and `docker-compose.yml`.
  6. `docker compose pull` when `pull | bool`; then `docker compose up -d` (picks up env changes by recreating). Handler `Restart Caddy` as on rootaccess.org.
  7. Print `docker ps`, as on rootaccess.org.
- [ ] **Step 4:** Run `bash tests/check.sh`. Expected: PASS.
- [ ] **Step 5:** Commit: `feat: db and deploy playbooks`.

### Task 5: `tasks.py` (invoke entry points)

**Files:**
- Create: `ops/tasks.py`
- Modify: `ops/tests/check.sh`

**Interfaces:**
- `setup(ctx, host, bootstrap_user='root', skip_dns_check=False)`
- `db_config(ctx, host=None)`: resolves `host` (default `inventory.rootaccess.org`) to an IP with `socket.gethostbyname`, runs `ansible-playbook db.yaml -e droplet_ip=<ip>`.
- `bootstrap(ctx, host=None, user='root', limit=None)`: as rootaccess.org.
- `deploy(ctx, host=None, limit=None, pull=True)`: passes `ansible_host=<host>` when given, and `pull=true|false`.
- `kick(ctx, snipeit=False, caddy=False)`: `docker compose -f /srv/inventory/docker-compose.yml restart …`, all when neither flag is set.

- [ ] **Step 1: Write the test** (append to `check.sh`, using invoke's `--dry`, which prints commands without running them):
  - `invoke --dry setup --host=203.0.113.10 --skip-dns-check` output contains, in order, `db.yaml`, `bootstrap.yaml`, `deploy.yaml`, and contains `ansible_user=root` and `ansible_host=203.0.113.10`.
  - `invoke --dry setup --host=203.0.113.10 --skip-dns-check --bootstrap-user=deploy` contains `ansible_user=deploy`.
  - `invoke --dry setup --host=203.0.113.10` (no skip) exits non-zero with a message containing `does not resolve to 203.0.113.10`.
  - `invoke --dry deploy --no-pull` contains `pull=false`.
- [ ] **Step 2:** Run it. Expected: FAIL, because `tasks.py` is missing.
- [ ] **Step 3:** Implement. `setup` runs its DNS check first (`socket.gethostbyname('inventory.rootaccess.org') == host`, or the host's own resolution when `host` is a name; raise `invoke.Exit(msg, 1)`), then calls `db_config`, `bootstrap`, `deploy` in order with the same host. Use `pty=True` like rootaccess.org.
- [ ] **Step 4:** Run `bash tests/check.sh`. Expected: PASS.
- [ ] **Step 5:** Commit: `feat: invoke tasks with single-command setup`.

### Task 6: Vault and README

**Files:**
- Create: `ops/vars/prod.yaml` (Vault-encrypted), `ops/scripts/copy-smtp-from-rootaccess.sh`, `README.md`

- [ ] **Step 1:** Create `~/.ansible/inventory.vault` with `openssl rand -base64 32` and mode `600`, if it doesn't exist. Tell the user it must be shared with whoever else deploys (same as rootaccess.org's).
- [ ] **Step 2:** `scripts/copy-smtp-from-rootaccess.sh`: `ansible-vault view --vault-password-file ~/.ansible/rootaccess.vault <rootaccess>/ops/vars/prod.yaml`, piped to a `python3 -c` filter that keeps only `smtp_host smtp_port smtp_user smtp_password` and prints YAML to stdout, never to the terminal: the caller redirects it into the new vars file before encryption. Exit non-zero if any key is missing.
- [ ] **Step 3:** Build `vars/prod.yaml` from `prod.example.yaml` plus the SMTP block, `snipeit_app_key` from Task 3's key command (a fresh key, not the smoke test's), and placeholders `CHANGE_ME` for `do_db_cluster_id` and the four `spaces_*` keys. Then `ansible-vault encrypt vars/prod.yaml`. Verify: `head -1 vars/prod.yaml` is `$ANSIBLE_VAULT;1.1;AES256`. Add to `check.sh`: that same head check, plus `ansible-vault view vars/prod.yaml | grep -q '^snipeit_app_key: base64:'`.
- [ ] **Step 4: README**, matching rootaccess.org's Ops section in tone. Sections:
  - What this is.
  - **Before setup** (manual, once): create the MySQL 8 cluster (same region as the droplet), the droplet (Ubuntu 24.04, s5-1vcpu-1gb-30gb, monitoring on, backups off, same region and VPC, your SSH key), the Spaces bucket and a Spaces access key; add the DNS A record; install and log in to `doctl`; fill in `CHANGE_ME` with `ansible-vault edit vars/prod.yaml`.
  - **Setup:** `cd ops && invoke setup --host=<ip>`, then **open https://inventory.rootaccess.org right away and finish Snipe-IT's setup screen: until you do, anyone who finds the site can claim the admin account.**
  - **Everyday:** deploy, `--no-pull`, kick, `bootstrap --user=deploy`, re-running setup (`--bootstrap-user=deploy`).
  - **Upgrading Snipe-IT:** change `snipeit_image` in the vault, `invoke deploy`; migrations run on start.
  - **Secrets** and **Backups**, per the spec.
  - The maintenance-schedule note (use audit due dates).
- [ ] **Step 5:** Run `bash tests/check.sh`. Expected: PASS.
- [ ] **Step 6:** Commit: `docs: README, encrypted vault, SMTP copy script`.

### Task 7: Live run (the user does this with Claude watching)

Needs real DO resources, so this runs with the user. No code unless something fails.

- [ ] **Step 1:** Check the README prerequisites are done; `ansible-vault view vars/prod.yaml | grep -c CHANGE_ME` prints `0`.
- [ ] **Step 2:** `cd ops && invoke setup --host=<ip>`. Expected: three playbooks, ending with `docker ps` showing `caddy` and `snipeit` up.
- [ ] **Step 3:** `curl -sI https://inventory.rootaccess.org/setup` returns `200` with a valid certificate. The user finishes the setup screen right away.
- [ ] **Step 4:** Upload a photo to a test asset; open it in a private browser window. Expected: it loads (public-read in Spaces). Attach a file to an asset; download it while logged in. Expected: works; the direct Spaces URL is not public.
- [ ] **Step 5:** Send yourself a password reset. Expected: email from `inventory@rootaccess.org` arrives, not in spam.
- [ ] **Step 6:** Re-run `invoke setup --host=<ip> --bootstrap-user=deploy`. Expected: succeeds, and `doctl databases firewalls list <id>` still shows one droplet rule.
- [ ] **Step 7:** `ssh root@<ip>` is refused. Reboot the droplet; the site comes back without intervention.
