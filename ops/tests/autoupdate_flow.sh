#!/usr/bin/env bash
# Runs the rendered autoupdate script end to end against stub `docker` and `curl` (no Docker, no network),
# recording every call and every "sent" email. Scenarios are driven by environment variables read by the stubs.
set -uo pipefail
cd "$(dirname "$0")/.."
script="$PWD/.rendered/autoupdate.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
bin="$root/bin"; mkdir -p "$bin"

cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
# Stub docker. State lives in $S. Knobs: CHANGED_SVCS, NOT_RUNNING, SKIP_NOID, DUMP_FAIL, INTERNAL_FAIL,
# ROLLBACK_FAIL, RESTORE_FAIL, PUBLIC_FAIL.
echo "docker $*" >> "$S/calls"
case "$1 $2" in
  "compose config") for a in "$@"; do last="$a"; done
    case " $* " in
      *" --format json "*) echo '{"services":{"caddy":{"image":"caddy:2-alpine"},"snipeit":{"image":"snipe/snipe-it:v8-latest"}}}' ;;
      *) # like real Compose: --images lists the service's dependencies too (caddy depends_on snipeit)
         case "$last" in snipeit) echo snipe/snipe-it:v8-latest ;; caddy) echo snipe/snipe-it:v8-latest; echo caddy:2-alpine ;; esac ;;
    esac; exit 0 ;;
  "compose ps") for a in "$@"; do last="$a"; done
    case " $NOT_RUNNING " in *" $last "*) exit 0 ;; esac; echo "cid-$last"; exit 0 ;;
  "inspect -f") case "$4" in cid-snipeit) echo sha256:oldsnipeit000000 ;; *) echo sha256:oldcaddy00000000 ;; esac; exit 0 ;;
  "image inspect") ref="$5"
    [ -z "${NOID:-}" ] || exit 1
    case "$ref" in *snipe*) svc=snipeit ;; *) svc=caddy ;; esac
    case " $CHANGED_SVCS " in *" $svc "*) echo "sha256:new${svc}0000000" ;; *) echo "sha256:old${svc}0000000" | sed 's/oldsnipeit0000000/oldsnipeit000000/;s/oldcaddy0000000/oldcaddy00000000/' ;; esac; exit 0 ;;
  "compose pull") exit 0 ;;
  "compose up")
    case " $* " in *" --force-recreate "*) [ -z "${ROLLBACK_FAIL:-}" ] || exit 1; touch "$S/rolled" ;; esac
    case " $* " in *" snipeit"*) touch "$S/recreated"; [ ! -e "$AUTOUPDATE_PROJECT/maintenance/on" ] || echo "$*" >> "$S/up_in_maint" ;; esac
    case " $* " in *" caddy"*) touch "$S/caddy_up" ;; esac
    exit 0 ;;
  "compose restart") exit 0 ;;
  "compose logs") printf 'log line one\r\nlog line two\n'; exit 0 ;;
  "compose exec")
    shift 3  # compose exec -T
    [ "$1" = "-T" ] && shift
    shift    # service
    case "$1" in
      php) if [ "$2" = "-r" ]; then [ -e "$S/recreated" ] && printf 8.1.0 || printf 8.0.0; exit 0
           elif [ "$3" = "migrate:status" ]; then echo "Ran"; exit 0; else exit 0; fi ;;
      curl) if [ -n "${INTERNAL_FAIL:-}" ] && [ ! -e "$S/rolled" ]; then printf 500; else printf 200; fi; exit 0 ;;
      sh) script="$3"
        case "$script" in
          *mysqldump*) [ -z "${DUMP_FAIL:-}" ] || exit 1; echo "-- Dump completed on now"; exit 0 ;;
          *'printf %s "$DB_DATABASE"'*) printf app; exit 0 ;;
          *'exec mysql $ARGS "$1"'*) cat >/dev/null; [ -z "${RESTORE_FAIL:-}" ] || exit 1; echo import >> "$S/restore_calls"; exit 0 ;;
          *) in="$(cat)"; echo "$in" >> "$S/sql"; case "$in" in *information_schema*) echo t1 ;; esac; exit 0 ;;
        esac ;;
    esac ;;
  "tag inventory/snipeit:rollback") [ -z "${TAG_KILL:-}" ] || kill -9 "$PPID"; exit 0 ;;
  "tag "*|"rmi "*|"image prune") exit 0 ;;
esac
exit 0
STUB
cat > "$bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$S/calls"
case " $* " in
  *" --mail-rcpt "*)
    prev=""; for a in "$@"; do [ "$prev" = "--upload-file" ] && cp "$a" "$S/mail.$(ls "$S" | grep -c '^mail\.')"; prev="$a"; done
    exit 0 ;;
  *) if [ -n "${PUBLIC_FAIL:-}" ] || { [ -n "${STUB_CADDY_FAIL:-}" ] && [ -e "$S/caddy_up" ]; }; then printf 500; else printf 200; fi; exit 0 ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' > "$bin/sleep"
chmod +x "$bin"/*

fails=0
n=0
# run NAME [VAR=val ...]: fresh project/state dirs, run the script, set $rc, $S, $P
run() {
  name="$1"; shift
  n=$((n+1)); S="$root/s$n"; P="$root/p$n"; mkdir -p "$S" "$P"
  printf "MAIL_HOST=smtp.test\nMAIL_PORT=587\nMAIL_USERNAME='u'\nMAIL_PASSWORD='p'\nMAIL_FROM_ADDR=a@test\nMAIL_FROM_NAME='A'\n" > "$P/.env.snipeit"
  [ -z "${PRE:-}" ] || eval "$PRE"
  ( env S="$S" PATH="$bin:$PATH" AUTOUPDATE_HEALTH_TIMEOUT=0 AUTOUPDATE_PROJECT="$P" AUTOUPDATE_STATE_DIR="$S/state" AUTOUPDATE_BACKUP_DIR="${BACKUP_OVERRIDE:-$S/backups}" \
      AUTOUPDATE_LOCK_FILE="$S/lock" CHANGED_SVCS="" NOT_RUNNING="" "$@" bash "$script" > "$S/out" 2> "$S/err" ) 2>/dev/null
  rc=$?
  mails="$(cat "$S"/mail.* 2>/dev/null | grep -a '^Subject:' | tr -d '\r' || true)"
}
check() { # DESC CONDITION-EXIT
  if [ "$2" -ne 0 ]; then echo "FAIL autoupdate_flow: [$name] $1"; sed 's/^/    err: /' "$S/err" | head -5; fails=$((fails+1)); fi
}
called() { grep -q -- "$1" "$S/calls" 2>/dev/null; }
mail_count() { ls "$S"/mail.* 2>/dev/null | wc -l; }
none() { ! "$@"; }

# a. nothing changed
PRE= run "nothing changed"
check "exit 0" $((rc != 0)); check "no email" $(( $(mail_count) != 0 ))
called 'compose up' && check "no up" 1
[ ! -e "$P/maintenance/on" ]; check "no maintenance flag" $?
[ ! -s "$S/out" ] && [ ! -s "$S/err" ]; check "silent" $?

# b. container not running
run "not running" NOT_RUNNING=caddy CHANGED_SVCS="snipeit"
check "exit 1" $((rc != 1)); called 'compose up' && check "no up" 1; called 'compose pull' && check "no pull" 1; check "no email" $(( $(mail_count) != 0 ))

# c. skip-list hit
PRE='mkdir -p "$S/state"; echo sha256:newsnipeit0000000 > "$S/state/skip-snipeit"' run "skip hit" CHANGED_SVCS="snipeit"
check "exit 0" $((rc != 0)); called 'compose up' && check "no up" 1; check "no email" $(( $(mail_count) != 0 ))
called 'docker tag sha256:oldsnipeit000000 snipe/snipe-it:v8-latest'; check "re-tag issued" $?
[ ! -s "$S/out" ]; check "silent" $?

# d. latch
PRE='mkdir -p "$P/maintenance"; touch "$P/maintenance/on"' run "latch maintenance" CHANGED_SVCS="snipeit"
check "exit 1" $((rc != 1)); called 'compose pull' && check "no pull" 1; check "no email" $(( $(mail_count) != 0 ))
PRE='mkdir -p "$S/state"; echo x > "$S/state/needs-attention"' run "latch needs-attention" CHANGED_SVCS="snipeit"
check "exit 1" $((rc != 1)); called 'compose pull' && check "no pull" 1; check "no email" $(( $(mail_count) != 0 ))

# e. snipeit changed, healthy
PRE= run "snipeit healthy" CHANGED_SVCS="snipeit"
check "exit 0" $((rc != 0))
[ ! -e "$P/maintenance/on" ]; check "maintenance off at the end" $?
ls "$S"/backups/snipeit-*-8.0.0.sql.gz >/dev/null 2>&1; check "dump file written" $?
called 'mysqldump'; check "dump called" $?
# maintenance on must come before 'compose up'; the stub can't see the flag, so check the call order via the dump
grep -q 'snipeit' "$S/up_in_maint" 2>/dev/null; check "maintenance flag existed when snipeit was recreated" $?
echo "$mails" | grep -q 'Updated: Snipe-IT 8.0.0 -> 8.1.0'; check "Updated email" $?
[ "$(mail_count)" = 1 ]; check "one email" $?
called 'compose up -d --no-deps caddy' && check "caddy untouched" 1

# f. internal check fails, rollback succeeds
PRE= run "rollback ok" CHANGED_SVCS="snipeit" INTERNAL_FAIL=1
check "exit 1" $((rc != 1))
grep -qx 'sha256:newsnipeit0000000' "$S/state/skip-snipeit"; check "skip entry" $?
[ -s "$S/restore_calls" ]; check "restore called" $?
grep -q RENAME "$S/sql"; check "swap issued" $?
[ ! -e "$P/maintenance/on" ]; check "maintenance off" $?
[ ! -e "$S/state/needs-attention" ]; check "no needs-attention" $?
echo "$mails" | grep -q 'FAILED, rolled back to 8.0.0'; check "rolled back email" $?
echo "$mails" | grep -q 'Update to Snipe-IT 8.1.0 FAILED'; check "email names new version" $?
grep -aq 'log line one' "$S"/mail.0 && ! grep -aq $'log line one\r\r' "$S"/mail.0; check "log tail in email, CRs normalised" $?

# f2. public check fails after maintenance off -> rollback, email mentions discarded edits
PRE= run "rollback after public fail" CHANGED_SVCS="snipeit" PUBLIC_FAIL=1
check "exit 1" $((rc != 1)); grep -aqi 'edits made in that time were discarded' "$S"/mail.0; check "discarded-edits note" $?

# g. rollback fails
PRE= run "rollback fails" CHANGED_SVCS="snipeit" INTERNAL_FAIL=1 ROLLBACK_FAIL=1
check "exit 1" $((rc != 1))
grep -qx 'sha256:newsnipeit0000000' "$S/state/skip-snipeit"; check "skip entry" $?
[ -s "$S/state/needs-attention" ]; check "needs-attention written" $?
[ -e "$P/maintenance/on" ]; check "maintenance stays on" $?
echo "$mails" | grep -q 'rollback FAILED'; check "rollback FAILED email" $?
[ "$(mail_count)" = 1 ]; check "one email" $?

# h. unexpected failure while in maintenance (backup dir can't be created)
PRE= BACKUP_OVERRIDE=/dev/null/nope run "abort trap" CHANGED_SVCS="snipeit"
check "exit nonzero" $((rc == 0))
[ -e "$P/maintenance/on" ]; check "maintenance stays on" $?
[ -s "$S/state/needs-attention" ]; check "needs-attention written" $?
echo "$mails" | grep -q 'Update ABORTED at line [0-9]*: site left in maintenance mode'; check "ABORTED email" $?
[ "$(mail_count)" = 1 ]; check "one email" $?
grep -aq 'maintenance --off\|--maintenance off' "$S"/mail.0; check "ABORTED email says how to turn maintenance off" $?
unset BACKUP_OVERRIDE

# i. caddy only
PRE= run "caddy only" CHANGED_SVCS="caddy"
check "exit 0" $((rc != 0))
called 'compose up -d --no-deps caddy'; check "up caddy" $?
called 'mysqldump' && check "no dump" 1
[ ! -e "$P/maintenance/on" ]; check "no maintenance flag" $?
called 'compose up -d --no-deps snipeit' && check "snipeit untouched" 1
echo "$mails" | grep -q 'Updated: caddy'; check "email" $?

# j. both changed: snipeit first, then caddy, one email; caddy failure never rolls back
PRE= run "both" CHANGED_SVCS="snipeit caddy"
check "exit 0" $((rc != 0))
[ "$(grep -n 'compose up' "$S/calls" | head -1 | grep -c snipeit)" = 1 ]; check "snipeit before caddy" $?
[ "$(mail_count)" = 1 ]; check "one email" $?

su="$(grep -n 'compose up -d --no-deps snipeit' "$S/calls" | head -1 | cut -d: -f1)"
cu="$(grep -n 'compose up -d --no-deps caddy' "$S/calls" | head -1 | cut -d: -f1)"
[ -n "$su" ] && [ -n "$cu" ] && [ "$su" -lt "$cu" ]; check "caddy up called after snipeit up" $?

# j2. snipeit and caddy changed; the public check fails only after caddy is recreated: reported, never a DB rollback
PRE= run "caddy fails" CHANGED_SVCS="snipeit caddy" STUB_CADDY_FAIL=1
check "exit 1" $((rc != 1)); [ "$(mail_count)" = 1 ]; check "one email" $?
echo "$mails" | grep -q '(Caddy update FAILED)'; check "caddy failure in the email" $?
[ ! -e "$S/restore_calls" ] && [ ! -e "$S/state/skip-snipeit" ]; check "no rollback, no skip entry" $?

# j3. rollback is killed partway: the skip entry was already written
PRE= run "killed in rollback" CHANGED_SVCS="snipeit" INTERNAL_FAIL=1 TAG_KILL=1 2>/dev/null
check "killed" $((rc != 137)); grep -qx 'sha256:newsnipeit0000000' "$S/state/skip-snipeit"; check "skip entry written before rollback work" $?

# j4. snipeit rolled back while caddy was also pending: email says caddy was not applied
PRE= run "rollback with caddy pending" CHANGED_SVCS="snipeit caddy" INTERNAL_FAIL=1
check "exit 1" $((rc != 1)); grep -aq 'Caddy update was not applied' "$S"/mail.0; check "caddy note" $?
grep -aq 'caddy: ' "$S"/mail.0 && check "caddy not listed as changed" 1

# k. --maintenance without the lock; --test-email refuses while locked
PRE= run "maint arg" CHANGED_SVCS="" 
env S="$S" PATH="$bin:$PATH" AUTOUPDATE_PROJECT="$P" AUTOUPDATE_STATE_DIR="$S/state" AUTOUPDATE_LOCK_FILE="$S/lock" bash "$script" --maintenance on >/dev/null 2>&1
[ -e "$P/maintenance/on" ]; check "--maintenance on" $?
env S="$S" PATH="$bin:$PATH" AUTOUPDATE_PROJECT="$P" AUTOUPDATE_STATE_DIR="$S/state" AUTOUPDATE_LOCK_FILE="$S/lock" bash "$script" --maintenance off >/dev/null 2>&1
[ ! -e "$P/maintenance/on" ]; check "--maintenance off" $?
mkdir -p "$P/maintenance"; touch "$P/maintenance/on"
( exec 8>"$S/lock"; flock -n 8; env S="$S" PATH="$bin:$PATH" AUTOUPDATE_PROJECT="$P" AUTOUPDATE_LOCK_FILE="$S/lock" bash "$script" --maintenance off >/dev/null 2>&1 )
[ ! -e "$P/maintenance/on" ]; check "--maintenance off works while the lock is held" $?
( exec 8>"$S/lock"; flock -n 8; env S="$S" PATH="$bin:$PATH" AUTOUPDATE_PROJECT="$P" AUTOUPDATE_LOCK_FILE="$S/lock" bash "$script" --test-email 2>"$S/err2" >/dev/null; echo $? > "$S/rc2" )
[ "$(cat "$S/rc2")" = 1 ] && grep -q 'an update is running' "$S/err2"; check "--test-email refuses while locked" $?

[ "$fails" = 0 ]
