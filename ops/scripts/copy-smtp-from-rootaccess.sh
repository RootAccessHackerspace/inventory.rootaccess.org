#!/usr/bin/env bash
# Prints the website's SMTP settings (smtp_host, smtp_port, smtp_user, smtp_password) as YAML on stdout,
# read from rootaccess.org's vault. Redirect it into a file; never run it bare in a shared terminal.
# Usage: scripts/copy-smtp-from-rootaccess.sh [path/to/rootaccess.org] > smtp.yaml
set -euo pipefail
ROOTACCESS="${1:-$HOME/dev/rootaccess.org}"
ansible-vault view --vault-password-file ~/.ansible/rootaccess.vault "$ROOTACCESS/ops/vars/prod.yaml" \
  | python3 -I -c '
import sys, yaml
keys = ["smtp_host", "smtp_port", "smtp_user", "smtp_password"]
data = yaml.safe_load(sys.stdin) or {}
missing = [k for k in keys if k not in data]
if missing:
    sys.exit("rootaccess.org vault is missing: " + ", ".join(missing))
yaml.safe_dump({k: data[k] for k in keys}, sys.stdout, default_flow_style=False, sort_keys=False)
'
