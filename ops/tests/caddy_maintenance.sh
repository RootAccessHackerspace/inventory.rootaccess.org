#!/usr/bin/env bash
# Runs the real Caddyfile template (site address :8080, no TLS) in front of a stub "snipeit" upstream and
# checks the maintenance flag: absent -> proxied, present -> 503 + Retry-After, removed -> proxied again,
# all without restarting Caddy. Needs Docker and the caddy:2-alpine image.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"; net="inv-maint-test-$$"
cleanup() { docker rm -f "$net-up" "$net-caddy" >/dev/null 2>&1 || true; docker network rm "$net" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
ansible-playbook tests/render.yaml -e "out=$work" -e snipeit_domain=:8080 >/dev/null
mkdir "$work/maintenance"
chmod -R a+rX "$work"
docker network create "$net" >/dev/null
docker run -d --rm --name "$net-up" --network "$net" --network-alias snipeit caddy:2-alpine caddy respond --listen :80 "upstream-ok" >/dev/null
docker run -d --rm --name "$net-caddy" --network "$net" -p 127.0.0.1::8080 \
  -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$work/maintenance:/srv/maintenance:ro" caddy:2-alpine >/dev/null
port="$(docker port "$net-caddy" 8080/tcp | head -n1 | sed 's/.*://')"
req() { curl -s -i "http://127.0.0.1:$port/" || true; }
for _ in $(seq 1 20); do req | grep -q 'upstream-ok' && break; sleep 1; done
out="$(req)"; echo "$out" | grep -q 'upstream-ok' || { echo "FAIL no flag: expected the upstream response: $out"; exit 1; }
touch "$work/maintenance/on"
out="$(req)"
echo "$out" | grep -q 'HTTP/1.1 503' || { echo "FAIL flag set: expected 503: $out"; exit 1; }
echo "$out" | grep -qi 'Retry-After: 300' || { echo "FAIL flag set: expected Retry-After: $out"; exit 1; }
echo "$out" | grep -q 'is updating' || { echo "FAIL flag set: expected the maintenance text: $out"; exit 1; }
rm "$work/maintenance/on"
out="$(req)"; echo "$out" | grep -q 'upstream-ok' || { echo "FAIL flag removed: expected the upstream again: $out"; exit 1; }
