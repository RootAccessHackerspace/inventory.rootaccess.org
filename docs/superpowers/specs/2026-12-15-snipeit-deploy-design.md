# Snipe-IT for Root Access: deploy design

Date: 2026-12-15

## Intent

Root Access Hackerspace needs one place to track everything it owns: the
library (books, video games, movies), tools, consumables, and the upkeep
those things need. Leadership, leads, and other trusted members will use it.

We're using Snipe-IT (open source, self-hosted), run in Docker on a
DigitalOcean droplet, with a DigitalOcean managed MySQL database. The deploy
copies the pattern of the rootaccess.org website (`rootaccess.org/ops/`):
Ansible playbooks run through `invoke`, with secrets in Ansible Vault. The
difference: **one command takes a freshly created Ubuntu droplet all the way
to a running Snipe-IT.**

## Goals

- `invoke setup --host=<droplet-ip>` on a fresh Ubuntu 26.04 droplet (root SSH
  access) ends with Snipe-IT live at `https://inventory.rootaccess.org`.
- Re-running it is safe: every step is idempotent.
- Day-to-day commands match rootaccess.org: `invoke deploy`, `invoke kick`,
  `invoke bootstrap`, and `ansible-vault edit vars/prod.yaml`.
- Losing the droplet loses nothing: the data lives in the managed database and
  in DO Spaces, so a new droplet plus `invoke setup` restores the service.

## Non-goals

- Recurring maintenance schedules. Snipe-IT records maintenance after it
  happens, and its recurring audit due dates (with email reminders) can stand
  in for "check this every N months". A real scheduler would be a separate tool.
- Discord or Google sign-in. People use local Snipe-IT accounts for now.
- Creating the droplet or the database cluster. Both are made by hand in the
  DO control panel (or with `doctl`) before running setup. The cluster is
  dedicated to Snipe-IT, so cluster-wide settings changed by setup affect
  nothing else.
- Customizing Snipe-IT's code. We run the official image unmodified.
- Setting up categories, models, or importing data. That happens later in
  the Snipe-IT UI.

## Anti-goals

- Anything that touches the rootaccess.org website's server, repo, or Vault.
  The two deployments stay fully independent.
- Uploaded files kept only on the droplet, where a rebuilt droplet would lose
  them.
- Database traffic over the public internet without SSL.

## Constraints

- **Snipe-IT supports MySQL/MariaDB only.** DO managed MySQL 8 is fine.
- **DO managed MySQL has `sql_require_primary_key` on by default.** Snipe-IT's
  migrations have created tables without primary keys, so migrations can fail.
  The setting can only be changed through the DO API (`doctl databases
  configuration update <cluster-id> --engine mysql --config-json
  '{"sql_require_primary_key": false}'`), not with SQL as the app user.
- **DO managed MySQL requires SSL**, on port 25060. Use the cluster's private
  (VPC) hostname, with the droplet in the same region and VPC.
- The droplet should be 1 GB of RAM (`s5-1vcpu-1gb-30gb`; no DB or image builds on the box, resize in the panel if it gets tight). Bootstrap also
  adds 2 GB of swap, as on rootaccess.org.
- Secrets never go in git unencrypted. `vars/prod.yaml` is Vault-encrypted
  and committed. The vault password lives in `~/.ansible/inventory.vault`.

## Approaches considered

- **A. Separate repo, a copy of the rootaccess.org `ops/` layout. (Chosen.)**
  A new repo `RootAccessHackerspace/inventory` with the same Ansible tasks
  copied in, plus the Snipe-IT pieces and its own Vault. The two servers stay
  independent, and anyone who can deploy inventory doesn't also get the
  website's secrets. Cost: the shared tasks (hardening, Docker) exist in two
  repos, so a fix to them has to be made twice.
- **B. Inside rootaccess.org's `ops/`.** No duplicated tasks, but the website
  repo would carry a second app, and the website's Vault password would also
  unlock the inventory secrets. Rejected.
- **C. Cloud-init plus `doctl` that creates and configures the droplet.**
  Truly one command, but it doesn't follow the existing pattern, and re-running
  it to change config is awkward. Rejected.

## Design

### Repo layout

```
inventory/
  README.md              setup, everyday commands, secrets
  ops/
    ansible.cfg          as rootaccess.org, vault file ~/.ansible/inventory.vault
    inventory.yaml       prod: host inventory.rootaccess.org, user deploy
    requirements.yml     ansible.posix, community.general (same pins)
    tasks.py             invoke: setup, bootstrap, deploy, kick, db-config
    bootstrap.yaml       common, swap, user, ufw, docker, sshd
    deploy.yaml          renders config, pulls images, starts the stack
    tasks/               copied from rootaccess.org, minus github.yaml
    files/
      docker-compose.yml
      Caddyfile.j2
      env.snipeit.j2
      deploy.key.pub     public key for the deploy user (private key stays local)
    vars/prod.yaml       Vault-encrypted
```

Unlike rootaccess.org, the server never clones a repo: there's no app code,
only a compose file and templates, which Ansible copies over. So
`tasks/github.yaml` and the GitHub deploy key go away. The SSH key the
deploy user logs in with is still installed by `tasks/user.yaml`.

### The single command

`invoke setup --host=<ip>` runs, in order:

1. **`db-config`** (runs locally): calls `doctl` to turn off
   `sql_require_primary_key` on the cluster, create the `snipeit` database and
   user if missing, and add the droplet to the cluster's trusted sources. It
   needs `doctl` authenticated on the operator's machine, plus the cluster ID
   from the vault. Also available on its own.

   **Database host and password are never stored in the vault.** DO generates
   the user's password, so `deploy` looks up the private host and the
   `snipeit` user's password with `doctl` (a task delegated to localhost) on
   every run and passes them into the template. The vault holds only the
   cluster ID. This means `deploy` also needs `doctl` authenticated, which the
   README lists as a prerequisite. *(Builder-check call.)*
2. **`bootstrap`** as root: the same as rootaccess.org, so root login is off
   when it finishes.
3. **`deploy`** as `deploy`: see below.

`bootstrap` and `deploy` keep their rootaccess.org flags (`--user=deploy`,
`--host`, `--limit`).

### The stack (`docker-compose.yml`, in `/srv/inventory` on the server)

- **`caddy`** (`caddy:2-alpine`): ports 80/443, automatic HTTPS for
  `inventory.rootaccess.org`, reverse proxy to `snipeit:80`.
- **`snipeit`** (`snipe/snipe-it`, pinned to a specific release tag):
  `env_file: .env.snipeit`, with a small volume for anything Snipe-IT still
  writes locally (logs, cached backups).

There's no database container; the managed cluster replaces it.

### Snipe-IT config (`env.snipeit.j2`, from the vault)

- `APP_URL=https://inventory.rootaccess.org`, `APP_ENV=production`,
  `APP_DEBUG=false`, `APP_KEY` (generated once, kept in the vault),
  `APP_TIMEZONE=America/Los_Angeles`, `APP_TRUSTED_PROXIES` set so it trusts Caddy.
- `DB_CONNECTION=mysql`, the private host, port 25060, database, user,
  password, plus SSL on with DO's CA certificate, which Ansible copies to the
  server and mounts into the container.
- Uploads in DO Spaces: `PUBLIC_FILESYSTEM_DISK=s3_public`,
  `PRIVATE_FILESYSTEM_DISK=s3_private`, using a **new, dedicated Spaces
  bucket** with its own access key, both made by hand in the DO panel before
  setup (a README prerequisite). Nothing is shared with the website's bucket.
  *(Builder-check call.)*
- Mail uses the **same SMTP server and credentials as rootaccess.org**, copied
  into this repo's vault (the website's vault isn't touched). From address
  `inventory@rootaccess.org`, name "Root Access Inventory". Used for password
  resets and audit and checkout reminders.

### `deploy.yaml`

1. Make sure `/srv/inventory` exists, owned by `deploy`.
2. Copy `docker-compose.yml`, render `.env.snipeit` (mode 0600) and the
   `Caddyfile`, and copy the DB CA certificate.
3. `docker compose pull`, then `docker compose up -d`.
4. Run Snipe-IT's migrations (`php artisan migrate --force`) inside the
   container, if the image doesn't already run them on start.
5. Restart Caddy when the Caddyfile changes (a handler, as on rootaccess.org).
6. Print `docker ps`.

### First run

When setup finishes, the first person to visit
`https://inventory.rootaccess.org` goes through Snipe-IT's setup screen
and creates the first admin account. Until then, anyone who reaches the site
could claim it; that risk was accepted. The README says to open the site and
finish the setup screen as soon as `invoke setup` ends.

### Backups

- Database: DO managed MySQL's daily backups (7 days by default).
- Files: DO Spaces.
- The droplet itself holds nothing that can't be rebuilt with `invoke setup`.

### DNS

`inventory.rootaccess.org` gets an A record pointing to the droplet. That's
added by hand, before setup, so Caddy can get its certificate.

## Calls I made (correct any of these)

- Hostname `inventory.rootaccess.org`; repo name `RootAccessHackerspace/inventory`.
- Uploads in DO Spaces, not on the droplet.
- Local Snipe-IT accounts; no single sign-on.
- From address `inventory@rootaccess.org` (same domain the website already
  sends from, so the existing SPF/DKIM should cover it).
- The droplet, DB cluster, and Spaces bucket and key are created by hand;
  setup configures the cluster but doesn't create it.
- DB host and password come from `doctl` on every deploy, not from the vault.
- Timezone America/Los_Angeles (matches the website).

## Left to the builder

- The exact Snipe-IT image tag (the latest stable at build time), and how
  the image handles migrations and its scheduler (`schedule:run`). Check the
  image docs; if it doesn't run the scheduler, add a cron job or a scheduler
  service so audit reminders go out.
- The exact Snipe-IT env var names for DB SSL and S3 (check against the image's
  `.env.example` for the pinned version).
- Whether the private key that `deploy.key.pub` pairs with is reused from
  rootaccess.org or newly generated (new is better; see the README).
- README wording.
