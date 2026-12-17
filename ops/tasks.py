import ipaddress
import socket

import invoke

DOMAIN = 'inventory.rootaccess.org'
PROJECT_ROOT = '/srv/inventory'
# The key DO puts on new droplets for root (the team's key, shared with rootaccess.org).
# The deploy user gets its own key (inventory.yaml) during bootstrap.
ROOT_KEY = '~/.ssh/id_ed25519_rootaccess_deploy'


def _resolve(name):
    try:
        return socket.gethostbyname(name)
    except socket.gaierror:
        return None


def _ip_for(host):
    """The IP for --host: itself if it's already an IP, else its DNS answer."""
    try:
        return str(ipaddress.ip_address(host))
    except ValueError:
        ip = _resolve(host)
        if not ip:
            raise invoke.Exit(f'{host} does not resolve.', 1)
        return ip


@invoke.task(help={
    'host': 'The droplet IP (or hostname)',
    'bootstrap_user': 'User bootstrap logs in as: root on a fresh droplet, deploy once root login is off',
    'skip_dns_check': f'Run even if {DOMAIN} does not point at --host yet (Caddy will fail to get a certificate)',
    'root_key': f'SSH key root accepts on a fresh droplet (default {ROOT_KEY})',
})
def setup(ctx, host, bootstrap_user='root', skip_dns_check=False, root_key=ROOT_KEY):
    """From a fresh droplet to Snipe-IT running: db-config, then bootstrap, then deploy."""
    ip = _ip_for(host)
    if not skip_dns_check:
        actual = _resolve(DOMAIN)
        if actual != ip:
            raise invoke.Exit(
                f'{DOMAIN} does not resolve to {ip} (it resolves to {actual or "nothing"}). '
                f'Point its A record at the droplet first, or pass --skip-dns-check.', 1)
    db_config(ctx, host=ip)
    bootstrap(ctx, host=ip, user=bootstrap_user, root_key=root_key)
    deploy(ctx, host=ip)


@invoke.task(help={'host': f'The droplet IP or hostname (default {DOMAIN})'})
def db_config(ctx, host=None):
    """Configure the managed MySQL cluster with doctl (runs locally)."""
    ip = _ip_for(host or DOMAIN)
    ctx.run(f'ansible-playbook db.yaml -e droplet_ip={ip}', pty=True)


@invoke.task(help={
    'root_key': f'SSH key for root (default {ROOT_KEY}); ignored with --user=deploy',
    'upgrade': 'Upgrade all system packages (always done on the first bootstrap)',
})
def bootstrap(ctx, host=None, user='root', limit=None, root_key=ROOT_KEY, upgrade=False):
    """Bootstrap a fresh server. Use --user=deploy if root login is already disabled."""
    limit_flag = f'-l {limit}' if limit else ''
    extra_vars = f'ansible_user={user} upgrade={str(upgrade).lower()}'
    if user == 'root':
        extra_vars += f' ansible_ssh_private_key_file={root_key}'
    if host:
        extra_vars += f' ansible_host={host}'
    ctx.run(f'ansible-playbook -i inventory.yaml {limit_flag} -e "{extra_vars}" bootstrap.yaml', pty=True)


@invoke.task(help={'pull': 'Pull images before starting (default on; --no-pull skips it)'})
def deploy(ctx, host=None, limit=None, pull=True):
    """Render config and (re)start Snipe-IT."""
    limit_flag = f'-l {limit}' if limit else ''
    extra_vars = ' '.join(filter(None, [
        f'ansible_host={host}' if host else '',
        f'pull={str(pull).lower()}',
    ]))
    ctx.run(f'ansible-playbook -i inventory.yaml {limit_flag} -e "{extra_vars}" deploy.yaml', pty=True)


@invoke.task(help={'snipeit': 'Restart the snipeit container', 'caddy': 'Restart the caddy container'})
def kick(ctx, snipeit=False, caddy=False):
    """Restart containers on the server. Restarts all if no flags given."""
    services = ' '.join(s for s, flag in [('snipeit', snipeit), ('caddy', caddy)] if flag)
    ctx.run(
        f'ansible all -i inventory.yaml -m command '
        f'-a "docker compose -f {PROJECT_ROOT}/docker-compose.yml restart {services}"',
        pty=True,
    )
