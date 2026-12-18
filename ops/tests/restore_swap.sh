#!/usr/bin/env bash
# Exercises dump -> verify -> restore_swap from the rendered autoupdate script against a throwaway MySQL 8.4,
# using the snipe-it image's own MariaDB client (the same one that runs in production).
set -euo pipefail
cd "$(dirname "$0")/.."
net="inv-restore-test-$$"; work="$(mktemp -d)"
cleanup() { docker rm -f "$net-db" "$net-cli" >/dev/null 2>&1 || true; docker network rm "$net" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
docker network create "$net" >/dev/null
docker run -d --rm --name "$net-db" --network "$net" -e MYSQL_ROOT_PASSWORD=rootpw -e MYSQL_DATABASE=app mysql:8.4 >/dev/null
docker run -d --rm --name "$net-cli" --network "$net" --entrypoint sleep \
  -e DB_HOST="$net-db" -e DB_PORT=3306 -e DB_DATABASE=app -e DB_USERNAME=root -e DB_PASSWORD=rootpw \
  snipe/snipe-it:v8.8.6 infinity >/dev/null
for _ in $(seq 1 60); do
  docker exec "$net-cli" sh -c 'MYSQL_PWD=rootpw mysql --skip-ssl -h "$DB_HOST" -u root -e "select 1"' >/dev/null 2>&1 && break
  sleep 2
done
# shellcheck disable=SC1091
(
  export INVENTORY_AUTOUPDATE_LIB=1
  source .rendered/autoupdate.sh
  set +e
  SNIPEIT_EXEC=(docker exec -i "$net-cli")
  fail() { echo "FAIL restore_swap: $1"; exit 1; }
  q() { echo "$1" | sql; }

  q 'CREATE TABLE app.parent (id INT PRIMARY KEY, name VARCHAR(20)) ENGINE=InnoDB;
     CREATE TABLE app.child (id INT PRIMARY KEY, parent_id INT, b BLOB, FOREIGN KEY (parent_id) REFERENCES app.parent(id)) ENGINE=InnoDB;
     INSERT INTO app.parent VALUES (1,"alpha"),(2,"beta");
     INSERT INTO app.child VALUES (10,1,0x00ff10),(11,2,NULL);' || fail "seed"

  dump_db "$work/d.sql.gz" || fail "dump_db"
  verify_dump "$work/d.sql.gz" || fail "verify_dump"
  printf 'not a dump' | gzip > "$work/bad.sql.gz"
  verify_dump "$work/bad.sql.gz" && fail "verify_dump accepted a bad dump"

  # simulate a migration gone wrong
  q 'CREATE TABLE app.newtable (id INT PRIMARY KEY);
     INSERT INTO app.parent VALUES (3,"gamma"); UPDATE app.parent SET name="CHANGED" WHERE id=1;
     ALTER TABLE app.child ADD COLUMN extra INT;' || fail "mutate"

  restore_swap "$work/d.sql.gz" || fail "restore_swap returned non-zero"

  [ "$(q 'SELECT GROUP_CONCAT(name ORDER BY id) FROM app.parent')" = "alpha,beta" ] || fail "parent rows not restored"
  [ "$(q 'SELECT HEX(b) FROM app.child WHERE id=10')" = "00FF10" ] || fail "blob not restored"
  [ "$(q 'SELECT COUNT(*) FROM information_schema.columns WHERE table_schema="app" AND table_name="child"')" = 3 ] || fail "child schema not restored"
  [ "$(q 'SELECT COUNT(*) FROM information_schema.tables WHERE table_schema="app" AND table_name="newtable"')" = 0 ] || fail "newtable still in app"
  [ "$(q 'SELECT GROUP_CONCAT(table_name ORDER BY table_name) FROM information_schema.tables WHERE table_schema="app_failed"')" = "child,newtable,parent" ] || fail "app_failed does not hold the old tables"
  [ "$(q 'SELECT name FROM app_failed.parent WHERE id=1')" = "CHANGED" ] || fail "app_failed lost the changed row"
  [ "$(q 'SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name="app_restore"')" = 0 ] || fail "app_restore not dropped"
  # the foreign key must still work in the swapped-in schema
  q 'INSERT INTO app.child (id,parent_id) VALUES (99,12345)' 2>/dev/null && fail "foreign key lost in restored schema"

  # a failing import must not touch the live database
  printf 'garbage;;' | gzip > "$work/broken.sql.gz"
  restore_swap "$work/broken.sql.gz" 2>/dev/null && fail "restore_swap accepted a broken dump"
  [ "$(q 'SELECT GROUP_CONCAT(name ORDER BY id) FROM app.parent')" = "alpha,beta" ] || fail "live DB changed by a failed restore"
  exit 0
)
