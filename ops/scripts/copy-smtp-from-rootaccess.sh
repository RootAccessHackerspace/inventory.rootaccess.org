#!/usr/bin/env bash
# Copies the website's SMTP settings (smtp_host, smtp_port, smtp_user, smtp_password) from
# rootaccess.org's vault into this repo's vault (vars/prod.yaml), replacing any smtp_ lines.
# Plaintext only ever passes through pipes: nothing is printed or written unencrypted to disk.
# Usage (from ops/): scripts/copy-smtp-from-rootaccess.sh [path/to/rootaccess.org]
set -euo pipefail
cd "$(dirname "$0")/.."
ROOTACCESS="${1:-$HOME/dev/rootaccess.org}"
SMTP="$(ansible-vault view --vault-password-file ~/.ansible/rootaccess.vault "$ROOTACCESS/ops/vars/prod.yaml" \
  | python3 -I -c '
import sys, yaml
keys = ["smtp_host", "smtp_port", "smtp_user", "smtp_password"]
data = yaml.safe_load(sys.stdin) or {}
missing = [k for k in keys if k not in data]
if missing:
    sys.exit("rootaccess.org vault is missing: " + ", ".join(missing))
yaml.safe_dump({k: data[k] for k in keys}, sys.stdout, default_flow_style=False, sort_keys=False)
')"
{ ansible-vault view vars/prod.yaml | grep -v '^smtp_'; printf '%s\n' "$SMTP"; } \
  | ansible-vault encrypt --output vars/prod.yaml.new - >/dev/null 2>&1
mv vars/prod.yaml.new vars/prod.yaml
