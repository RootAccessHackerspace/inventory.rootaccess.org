#!/usr/bin/env bash
# Single test entry point. Run from anywhere; exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/.."

ok() { printf 'ok  %s\n' "$1"; }

# --- Task 1: bootstrap playbook
ansible-playbook --syntax-check bootstrap.yaml
if grep -q github bootstrap.yaml; then echo "FAIL bootstrap.yaml still imports github tasks"; exit 1; fi
ok "bootstrap playbook"
