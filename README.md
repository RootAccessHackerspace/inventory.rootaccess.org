# inventory.rootaccess.org

Root Access Hackerspace's inventory: the library (books, video games, movies), tools, consumables, and their upkeep. It's [Snipe-IT](https://snipeitapp.com/), run unmodified from its official Docker image (`snipe/snipe-it`), behind Caddy, on a DigitalOcean droplet. The database is a DO managed MySQL cluster, and uploaded files live in DO Spaces, so the droplet itself holds nothing that can't be rebuilt.

Deployment copies the [rootaccess.org](https://github.com/RootAccessHackerspace/rootaccess.org) pattern: Ansible playbooks run through `invoke`, with secrets in Ansible Vault. The difference: one command takes a fresh droplet all the way to a running site.

**Maintenance schedules:** Snipe-IT records maintenance after it happens, but it can't schedule "oil the lathe every 3 months". Use audit due dates for that: set an audit interval on the asset, and Snipe-IT emails reminders when one is due.

## Ops

Everything runs from the `ops/` directory, so that `ansible.cfg` is picked up automatically.

```bash
cd ops
```

### Prerequisites (once per machine)

```bash
ansible-galaxy collection install -r requirements.yml
```

- **Vault password:** get it from a team member.
  ```bash
  echo 'the-password' > ~/.ansible/inventory.vault && chmod 600 ~/.ansible/inventory.vault
  ```
- **Root SSH key:** `~/.ssh/id_ed25519_rootaccess_deploy`, the team key DO adds to new droplets (the same one rootaccess.org uses). Bootstrap logs in as root with it once; `--root-key=<path>` overrides it.
- **Deploy SSH key:** `~/.ssh/id_ed25519_rootaccess_inventory`. Its public half is `ops/files/deploy.key.pub`. Get the private half from a team member.
- **doctl:** setup and every deploy read the database host, password and CA certificate from DigitalOcean with `doctl`. Install it (`sudo pacman -S doctl`, `brew install doctl`, …), then run `doctl auth init` with a token for the Root Access team. Custom scopes: **account** read; **database** create, read, update and **view_credentials** (without it DO returns `********` for passwords and deploy stops); **droplet** read.

### Before setup (by hand, once)

1. **MySQL cluster:** in the DO panel, create a MySQL 8 cluster. It's only for Snipe-IT. Put its ID (`doctl databases list`) in the vault as `do_db_cluster_id`.
2. **Droplet:** Ubuntu 26.04, `s5-1vcpu-1gb-30gb`, in the **same region and VPC as the cluster**, with the team's SSH key added (the rootaccess.org deploy key), public IPv4 on, IPv6 off, monitoring on, backups off.
3. **Spaces:** create a **private** bucket for Snipe-IT (not the website's) and a Spaces access key. It never needs to be public: Snipe-IT serves photos and logos itself, at `/storage-proxy`. Put the bucket name, its region (e.g. `sfo3`) and the key in the vault as `spaces_*`.
4. **DNS:** add an A record pointing `inventory.rootaccess.org` at the droplet.
5. **Vault:** `ansible-vault edit vars/prod.yaml` and replace every `CHANGE_ME`.

### Setup

```bash
invoke setup --host=<droplet-ip>
```

It runs, in order:

1. `db-config`, on your machine: uses `doctl` to turn off `sql_require_primary_key` (Snipe-IT's migrations fail with it on), create the `snipeit` database and user, and let the droplet connect.
2. `bootstrap`, as root: system packages, swap, the deploy user, UFW, Docker, and SSH hardening. Root login is off when it finishes.
3. `deploy`, as `deploy`: renders the config and starts Caddy and Snipe-IT. Snipe-IT runs its migrations on start.

It refuses to start if `inventory.rootaccess.org` doesn't resolve to the droplet yet, since Caddy can't get a certificate without that. `--skip-dns-check` overrides this.

> **Then open https://inventory.rootaccess.org right away and finish Snipe-IT's setup screen.** Until you do, anyone who finds the site can claim the first admin account.

Every step is safe to re-run. To re-run setup on a box that's already set up, where root login is off:

```bash
invoke setup --host=<droplet-ip> --bootstrap-user=deploy
```

### Everyday commands

```bash
invoke deploy              # re-render config, pull images, restart what changed
invoke deploy --no-pull    # config change only
invoke kick                # restart everything (--snipeit or --caddy for one)
invoke db-config           # re-check the cluster settings
invoke bootstrap --user=deploy   # re-apply server setup (no downtime; add --upgrade for a full package upgrade)
```

### Upgrading Snipe-IT

The server follows `snipe/snipe-it:v8-latest` (and `caddy:2-alpine`) automatically. A systemd timer on the droplet runs nightly at about 4am Pacific: it pulls the images and, only if one changed, recreates the stack, runs migrations, checks the site, and emails `autoupdate_notify_email` once (success or failure). If nothing changed, it does nothing and sends nothing. Pull errors with nothing changed go to the journal only. There is no automatic rollback; migrations are one-way, and DO keeps 7 days of DB backups.

Major versions (v9) are manual: change `snipeit_image` in the vault (e.g. `snipe/snipe-it:v9-latest`), read the release notes, then `invoke deploy`.

- **Pin a version:** set `snipeit_image` in the vault to an exact tag (e.g. `snipe/snipe-it:v8.9.0`), then `invoke deploy`. Caddy still follows `2-alpine`.
- **Pause updates:** `sudo systemctl disable --now inventory-autoupdate.timer` (`invoke deploy` re-enables it).
- **See runs:** `systemctl list-timers inventory-autoupdate.timer` and `journalctl -u inventory-autoupdate`.
- **Run now:** `sudo systemctl start inventory-autoupdate`.
- **Test the email:** `sudo inventory-autoupdate --test-email`.

#### Maintenance mode, backups and rollback

When Snipe-IT itself changed, the update runs like this: maintenance page on, database dump, recreate, migrate, health check, maintenance off. A Caddy-only update skips the maintenance page and the dump.

- **Maintenance flag:** the site shows a 503 "updating" page while `/srv/inventory/maintenance/on` exists. Caddy checks per request, so no restart is needed. By hand: `sudo inventory-autoupdate --maintenance on` / `off` (or `touch` / `rm` that file).
- **Dumps:** `/var/backups/inventory/snipeit-<UTC time>-<old version>.sql.gz` on the droplet (root only), taken after maintenance is on. The newest 14 are kept. If the dump fails, nothing is changed and you get "Update skipped: backup failed".
- **"Update to X FAILED, rolled back to Y":** the new release failed (the email names the step and has the log tail), and the droplet restored the dump and restarted the previous image. The site is back on the old version. Nothing to do urgently; read the logs and wait for a fixed release. The failed schema is kept as `<db>_failed` until the next successful update.
- **"Update FAILED and rollback FAILED":** the site stays in maintenance mode. Restore by hand from the dump named in the email (import into the database, restart snipeit), then `sudo inventory-autoupdate --maintenance off` **and delete `/var/lib/inventory-autoupdate/needs-attention`**. Until both the maintenance flag and `needs-attention` are gone, nightly runs exit 1 without touching anything (no pull, no email); `--maintenance off` and a successful run never remove `needs-attention`.
- **"Update ABORTED at line N":** the script died unexpectedly while the site was in maintenance mode. Same handling as a failed rollback: check the dump and the container state, fix, then clear the flag and `needs-attention`.
- **Stopped stack:** if the caddy or snipeit container is not running, the nightly run logs it and exits 1 without starting anything.
- **Skipped releases:** a release that failed is recorded (image ID) in `/var/lib/inventory-autoupdate/skip-snipeit` and skipped silently on later nights until a different image appears. Delete its line to retry. A manual `invoke deploy` deploys whatever `v8-latest` points to, skipped or not.

### Moving to a new droplet

The droplet stores nothing, so to resize, change Ubuntu versions, or recover a broken box:

1. Create a new droplet, as in "Before setup".
2. `invoke setup --host=<new-ip> --skip-dns-check`
3. Point DNS at the new droplet, then delete the old one.

### Secrets

Everything is in `ops/vars/prod.yaml`, encrypted with Ansible Vault (`ops/vars/prod.example.yaml` lists the keys):

```bash
ansible-vault edit vars/prod.yaml
```

Commit the vault file after editing; the encrypted file is the source of truth. The database host and password are not in it: DO generates them, and `deploy` reads them with `doctl` each time.

### Backups

- **Database:** DO managed MySQL's daily backups (7 days by default).
- **Files:** DO Spaces.
- **The droplet:** nothing to back up. `invoke setup` rebuilds it.

### Tests

```bash
bash tests/check.sh          # syntax, rendered templates, invoke commands, vault
bash tests/smoke/run.sh      # boots Snipe-IT locally against MySQL with primary keys required (expect a failure; OFF passes)
```
