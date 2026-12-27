#!/data/data/com.termux/files/usr/bin/bash
# Package 082r1 - the Drive copy gets a hard time limit and a check of what Drive holds.
# Why: on 26 Dec an rclone retry hung for 2h48m after the upload had finished, and nothing checked the
# upload after rclone ended. Changes: (1) a new Drive script, ha_backup_drive_r1.sh: 240 min limit on
# the copy, then file count, every file's size and an md5 spot check against Drive; (2) the backup runner
# calls it, and writes OK only if that check passed, else FAILED. pkg-044's Drive script, the Drive key,
# ha_backup.yaml and HA itself are not touched. The old runner is kept as *.pre-082r1. Needs pkg-082.
# Notes: RANR repo, muse/workers/code/outbox/0103-pkg082r1-driveverify.md.
# In Termux on the phone:  bash ~/puller/work/pkg-082r1-driveverify.sh check
#                          bash ~/puller/work/pkg-082r1-driveverify.sh rollback   (undo)
exec < /dev/null        # the puller runs packages inside "while read": never eat its list
. "$HOME/puller/report.sh"
ID="082r1-driveverify"
SELF="$HOME/puller/work/pkg-082r1-driveverify.sh"
SELF_SHA=$(sha256sum "$SELF" 2>/dev/null | cut -d' ' -f1)
RB="$PREFIX/var/lib/proot-distro/containers/debian/rootfs/opt/haconfig/ranr_ha_backup"
RUNNER="$RB/ha_backup_runner.sh"
DRIVE044="$RB/ha_backup_drive.sh"
DRIVE="$RB/ha_backup_drive_r1.sh"
MARK="$HOME/puller/pkg-082r1.installed"
RUNNER_OLD="af53ae3bbd654af87c1b322dca51bac54f81b74b314c95f04822604c09712a28"   # pkg-082's runner
RUNNER_NEW="ddad2103e171314bf00ba85208b65520742e24898385eb01ac001edb0743d94a"
DRIVE044_SHA="b2f3ed7e2f22b2dc2245dd96ff458e791066e25cdf96acbd7a823eac28f52457"
DRIVE_NEW="e41e752d8d9779d5daa93bba04eadfdfadb842ef2a60a8e3c79eebfd41aee2f8"

say() { puller_report "$ID" "$1" "$SELF_SHA"; }
stop() { say "STOP: $1; nothing changed"; exit 0; }
sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
upload_state() {
  command -v flock >/dev/null 2>&1 || { echo unknown; return; }
  [ -f "$RB/runner.lock" ] || { echo idle; return; }
  flock -n "$RB/runner.lock" true && echo idle || echo running
}

new_runner() {
cat <<'RANR082R1RUN'
#!/bin/sh
# HA backup RUNNER (22 Dec 2026 redesign; gate fixed by pkg-017).
# Runs DETACHED from HA. Waits for HA stability, copies, validates off
# the 60 s leash, and is the single writer of the final verdict.
# Stability age = now - mtime(/config/.ha_run.lock): HA writes that lock
# at startup. (The first version read /proc/uptime for the age calc;
# /proc/uptime is permission-denied in this context and the gate broke.)
exec 9>/config/ranr_ha_backup/runner.lock
command -v flock >/dev/null 2>&1 && { flock -n 9 || exit 0; }
echo $$ > /config/ranr_ha_backup/runner.pid
RB=/config/ranr_ha_backup
STATUS=$RB/status.txt
TOK=$(cat $RB/token 2>/dev/null)
API=http://127.0.0.1:8123
D=$(TZ=Australia/Sydney date +%Y%m%d)
DST=/opt/ha-backups/$D
mkdir -p /opt/ha-backups
phase() { echo "$(TZ=Australia/Sydney date '+%F %T') $*" > $STATUS; }
api_post() { [ -n "$TOK" ] && curl -fsS -m 15 -X POST "$API$1" -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' -d "$2" >/dev/null 2>&1; }
set_helper() { api_post /api/services/input_text/set_value "{\"entity_id\":\"input_text.$1\",\"value\":\"$2\"}"; }
watch() { curl -fsS -m 15 -X POST "$API/api/webhook/ranr_puller_06d71d3a61f1c27e14a2376b" -H 'Content-Type: application/json' -d "{\"package\":\"ha-backup\",\"report\":\"$1\"}" >/dev/null 2>&1; }
fail() {
  phase "DONE FAILED $1"
  [ -d "$DST" ] && echo "FAIL $1 $(TZ=Australia/Sydney date '+%F %T')" > "$DST/BACKUP-STATUS.txt"
  set_helper ha_backup_result "$(TZ=Australia/Sydney date '+%d/%m %H:%M') FAILED: $1"
  watch "BACKUP FAILED $D: $1"
  echo FAIL > $RB/last_verdict
  exit 1
}
trap 'rc=$?; if [ $rc -ne 0 ] && ! grep -q " DONE" $STATUS 2>/dev/null; then phase "DONE FAILED runner exited early rc=$rc"; set_helper ha_backup_result "$(TZ=Australia/Sydney date "+%d/%m %H:%M") FAILED: runner exited early"; watch "BACKUP FAILED $D: runner exited early rc=$rc"; echo FAIL > $RB/last_verdict; fi' EXIT
ha_age() {
  now=$(date +%s); mt=$(stat -c %Y /config/.ha_run.lock 2>/dev/null || echo $now)
  echo $((now - mt))
}
n=0
while [ $(ha_age) -lt 900 ]; do
  n=$((n + 1)); [ $n -gt 40 ] && fail "HA never stabilised (uptime gate 80 min)"
  phase "WAITING HA stability: age $(ha_age)s < 900s (not a failure)"
  sleep 120
done
phase "COPYING to $DST"
rm -rf "$DST"; mkdir -p "$DST" || fail "mkdir $DST"
(cd /config && tar --exclude='./home-assistant_v2.db*' --exclude='./home-assistant.log*' --exclude='./__pycache__' --exclude='./deps' -cf - . | tar -xf - -C "$DST") || fail "copy"
[ -f "$DST/configuration.yaml" ] || fail "no configuration.yaml in copy"
[ -d "$DST/.storage" ] || fail "no .storage in copy"
phase "VALIDATING registries"
python3 - "$DST/.storage" > "$DST/registry-check.txt" 2>&1 <<'PYEOF'
import json, sys, os
d = sys.argv[1]; bad = 0
for name, key in [("core.area_registry","areas"),("core.device_registry","devices"),("core.entity_registry","entities"),("core.config_entries","entries")]:
    try:
        data = json.load(open(os.path.join(d, name)))
        print(f"{name}: OK, {len(data.get('data',{}).get(key, []))} {key}")
    except Exception as e:
        print(f"{name}: FAIL {e}"); bad = 1
sys.exit(bad)
PYEOF
[ $? -ne 0 ] && fail "registry parse"
phase "VALIDATING check_config (detached)"
timeout 600 /opt/havenv312/bin/hass -c "$DST" --script check_config > "$DST/check_config.log" 2>&1
[ $? -ne 0 ] && fail "check_config (see $D/check_config.log)"
nfiles=$(find "$DST" -type f | wc -l)
count=$(ls -1 /opt/ha-backups | grep -c '^[0-9]')
echo "OK $D validated $(TZ=Australia/Sydney date '+%F %T')" > "$DST/BACKUP-STATUS.txt"
phase "UPLOADING $D $nfiles files validated"
set_helper ha_backup_latest "$D"
api_post /api/services/input_number/set_value "{\"entity_id\":\"input_number.ha_backup_count\",\"value\":$count}"
PREV=$(cat $RB/last_verdict 2>/dev/null)
# pkg-082r1: no OK line until the Drive copy has finished AND been checked.
set_helper ha_backup_result "$(TZ=Australia/Sydney date '+%d/%m %H:%M') COPIED $nfiles files, validated; uploading to Drive, no verdict yet"
echo "NONE $D" > "$RB/drive-status.txt"
# --- pkg-022 Drive copy hook ---
DRIVE_SH="$(dirname "$0")/ha_backup_drive_r1.sh"
[ -x "$DRIVE_SH" ] && timeout 28800 "$DRIVE_SH" "$D" "$nfiles" >> "$(dirname "$0")/drive.log" 2>&1 || true
# --- pkg-082: the final line, written after the uploads ---
# is HA's own archive in this copy from today? (HA makes it about 05:00)
arch=$(TZ=Australia/Sydney find "$DST/backups" -maxdepth 1 -type f -name '*.tar' -printf '%TY%Tm%Td\n' 2>/dev/null | LC_ALL=C sort | tail -n 1)
case "$arch" in "$D") arch=today ;; "") arch=none ;; *) arch="old-$arch" ;; esac
dr_state= dr_day= dr_rest=
read -r dr_state dr_day dr_rest < "$RB/drive-status.txt" 2>/dev/null
[ "$dr_day" = "$D" ] || dr_state=STALE
case "$dr_state" in
  OK) drive="Drive: OK $dr_rest" ;;
  FAIL) drive="Drive: FAILED $dr_rest" ;;
  *) if [ -x /opt/ranr-tools/rclone ] && [ -f "$RB/rclone.conf" ]; then drive="Drive: NOT FINISHED (see drive.log)"
     else drive="Drive: OFF, not connected"; fi ;;
esac
drive="$drive, archive=$arch"
echo "$drive" > "$RB/drive-line.txt"
when=$(TZ=Australia/Sydney date '+%d/%m %H:%M')
if [ "$dr_state" = OK ]; then
  phase "DONE OK $D $nfiles files validated | $drive"
  set_helper ha_backup_result "$when OK, $nfiles files, validated (detached runner) | $drive"
  [ "$PREV" = "FAIL" ] && watch "BACKUP OK AGAIN $D: $nfiles files validated and on Drive after the previous failure"
  echo OK > $RB/last_verdict
  exit 0
fi
phase "DONE FAILED $D $drive | local copy OK $nfiles files"
set_helper ha_backup_result "$when FAILED: $drive | local copy OK $nfiles files"
watch "BACKUP FAILED $D: $drive (local copy OK)"
echo FAIL > $RB/last_verdict
exit 1
RANR082R1RUN
}

new_drive() {
cat <<'RANR082R1DRV'
#!/bin/bash
# pkg-082r1: upload the night's validated backup folder to Drive with a hard time limit, then check what
# Drive holds. Args: $1=YYYYMMDD. The only thing it writes for the runner is drive-status.txt:
# "OK <day> <numbers>" after every check has passed, else "FAIL <day> <reason>". It never touches the
# result helper: the runner is the only writer of the verdict. pkg-044's ha_backup_drive.sh is left in
# place, so that package's reconnect still works.
RB=/config/ranr_ha_backup
RC=/opt/ranr-tools/rclone
CONF="$RB/rclone.conf"
D="$1"
SRC="/opt/ha-backups/$D"
DST="gdrive:PhoenixBackups/$D"
COPY_LIMIT=14400   # seconds: the hard limit on the upload
LIST_LIMIT=1800
HASH_LIMIT=1800
KILL_AFTER=60      # seconds between the polite stop and the kill
SPOT=20            # random files for the md5 check, on top of the archive and the registries

log() { echo "$(date) $*" >> "$RB/drive.log"; }
fail() {
  log "Drive FAILED $D $*"
  echo "FAIL $D $*" > "$RB/drive-status.txt"
  exit 1
}
# $1 = what, $2 = exit code of a `timeout` call
bad_rc() {
  case "$2" in
    0) return 0 ;;
    124|137) fail "$1 timed out" ;;
    *) fail "$1 rc=$2" ;;
  esac
}

[ -x "$RC" ] && [ -f "$CONF" ] || { log "not configured - skipping"; exit 0; }
[ -n "$D" ] && [ -d "$SRC" ] || fail "no local folder"
W=$(mktemp -d) || fail "no temp folder"
trap 'rm -rf "$W"' EXIT

# the Drive key (rclone.conf and any kept copy of it) stays on the phone
timeout -k "$KILL_AFTER" "$COPY_LIMIT" "$RC" copy "$SRC" "$DST" --exclude '/ranr_ha_backup/rclone.conf*' --config "$CONF" --transfers 4 --checkers 8 --contimeout 30s --timeout 600s --retries 3 >> "$RB/drive.log" 2>&1
rc=$?
case "$rc" in
  0) ;;
  124|137) fail "copy timed out after $((COPY_LIMIT / 60)) min" ;;
  *) fail "copy rc=$rc" ;;
esac

# --- check 1: every local file is on Drive, at the same size ---
(cd "$SRC" && find . -type f ! -path './ranr_ha_backup/rclone.conf*' -printf '%s\t%P\n') > "$W/local.raw" || fail "local list"
LC_ALL=C sort "$W/local.raw" > "$W/local"
LOCAL_N=$(wc -l < "$W/local")
[ "$LOCAL_N" -gt 0 ] || fail "local folder is empty"
timeout -k "$KILL_AFTER" "$LIST_LIMIT" "$RC" lsf -R --files-only --format sp --separator "$(printf '\t')" \
  --exclude '/ranr_ha_backup/rclone.conf*' "$DST" --config "$CONF" > "$W/drive.raw" 2>> "$RB/drive.log"
bad_rc list $?
LC_ALL=C sort "$W/drive.raw" > "$W/drive"
cut -f2- "$W/local" | LC_ALL=C sort > "$W/local.names"
cut -f2- "$W/drive" | LC_ALL=C sort > "$W/drive.names"
MISSING=$(LC_ALL=C comm -23 "$W/local.names" "$W/drive.names" | wc -l)
UNMATCHED=$(LC_ALL=C comm -23 "$W/local" "$W/drive" | wc -l)
BADSIZE=$((UNMATCHED - MISSING))
DRIVE_N=$(wc -l < "$W/drive")
EXTRA=$((DRIVE_N - LOCAL_N + MISSING))
[ "$MISSING" -eq 0 ] && [ "$BADSIZE" -eq 0 ] || fail "count local=$LOCAL_N drive=$DRIVE_N missing=$MISSING size=$BADSIZE"
BYTES=$(awk -F'\t' '{s+=$1} END {printf "%.0f", s}' "$W/local")

# --- check 2: md5 of HA's archive, the registries and a random sample of the rest ---
MUST='^(backups/[^/]*\.tar|configuration\.yaml|\.storage/core\.(area_registry|device_registry|entity_registry|config_entries))$'
{
  grep -E "$MUST" "$W/local.names"
  grep -vE "$MUST" "$W/local.names" | shuf -n "$SPOT"
} | LC_ALL=C sort -u > "$W/sample"
SAMPLE_N=$(wc -l < "$W/sample")
[ "$SAMPLE_N" -gt 0 ] || fail "empty md5 sample"
: > "$W/md5.local"
while IFS= read -r p; do
  h=$(md5sum < "$SRC/$p") || fail "local md5"
  printf '%s  %s\n' "${h%% *}" "$p" >> "$W/md5.local"
done < "$W/sample"
timeout -k "$KILL_AFTER" "$HASH_LIMIT" "$RC" md5sum "$DST" --files-from-raw "$W/sample" --config "$CONF" > "$W/md5.drive" 2>> "$RB/drive.log"
bad_rc md5 $?
LC_ALL=C sort "$W/md5.local" > "$W/a"
LC_ALL=C sort "$W/md5.drive" > "$W/b"
GOOD=$(LC_ALL=C comm -12 "$W/a" "$W/b" | wc -l)
[ "$GOOD" -eq "$SAMPLE_N" ] || fail "md5 $GOOD/$SAMPLE_N matched"

more=""
[ "$EXTRA" -gt 0 ] && more=", extra=$EXTRA"
log "Drive OK $D files=$LOCAL_N bytes=$BYTES md5=$GOOD/$SAMPLE_N extra=$EXTRA"
echo "OK $D $LOCAL_N files, $BYTES bytes, md5 $GOOD/$SAMPLE_N$more" > "$RB/drive-status.txt"
RANR082R1DRV
}

install() {
  local r
  [ -d "$RB" ] || stop "no backup folder in the HA config"
  r=$(sum "$RUNNER")
  case "$r" in "$RUNNER_OLD"|"$RUNNER_NEW") ;; *) stop "the backup runner is not the one this package knows (${r:0:8})" ;; esac
  [ "$(sum "$DRIVE044")" = "$DRIVE044_SHA" ] || stop "the Drive script is not pkg-044's ($(sum "$DRIVE044" | cut -c1-8))"
  [ ! -e "$DRIVE" ] || [ "$(sum "$DRIVE")" = "$DRIVE_NEW" ] || stop "ha_backup_drive_r1.sh is not this package's file"

  # unpack and check both files before either is placed
  new_drive > "$DRIVE.new"
  [ "$(sum "$DRIVE.new")" = "$DRIVE_NEW" ] && bash -n "$DRIVE.new" || stop "the new Drive script did not unpack right"
  if [ "$r" = "$RUNNER_OLD" ]; then
    new_runner > "$RUNNER.new"
    [ "$(sum "$RUNNER.new")" = "$RUNNER_NEW" ] && sh -n "$RUNNER.new" || stop "the new runner did not unpack right"
    cp -p "$RUNNER" "$RUNNER.pre-082r1" || stop "cannot keep a copy of the runner"
  fi
  # the Drive script goes first: the old runner never calls it
  chmod 755 "$DRIVE.new" && mv "$DRIVE.new" "$DRIVE" || { say "FAILED: could not place the Drive script"; exit 1; }
  if [ "$r" = "$RUNNER_OLD" ]; then
    chmod 755 "$RUNNER.new" && mv "$RUNNER.new" "$RUNNER" || { say "FAILED: could not place the runner"; exit 1; }
  fi
  [ -f "$MARK" ] || touch "$MARK"
  say "OK limit=240min verify=count+size+md5 old=kept"
}

check() {
  local r=other d=other b=other v last=none
  [ "$(sum "$RUNNER")" = "$RUNNER_NEW" ] && r=new
  [ "$(sum "$RUNNER")" = "$RUNNER_OLD" ] && r=old
  [ "$(sum "$DRIVE")" = "$DRIVE_NEW" ] && d=new
  [ "$(sum "$DRIVE044")" = "$DRIVE044_SHA" ] && b=ok
  v=NOT-OK
  if [ "$r$d$b" = newnewok ]; then
    # only a run that finished after the install counts
    if [ -f "$MARK" ] && [ "$RB/drive-line.txt" -nt "$MARK" ]; then
      last=$(head -n 1 "$RB/drive-line.txt" | cut -c1-90)
      case "$last" in "Drive: OK "*", archive=today") v=OK ;; esac
    else
      v=PENDING
    fi
  fi
  say "CHECK $v runner=$r drive=$d base=$b upload=$(upload_state) last=[$last]"
}

rollback() {
  local r=other d=kept
  if [ "$(sum "$RUNNER")" = "$RUNNER_NEW" ] && [ "$(sum "$RUNNER.pre-082r1")" = "$RUNNER_OLD" ]; then
    cp -p "$RUNNER.pre-082r1" "$RUNNER.new" && mv "$RUNNER.new" "$RUNNER"; fi
  if [ "$(sum "$RUNNER")" = "$RUNNER_OLD" ]; then
    r=old
    [ "$(sum "$DRIVE")" = "$DRIVE_NEW" ] && mv "$DRIVE" "$DRIVE.off" && d=off
    [ -f "$MARK" ] && mv "$MARK" "$MARK.off"
  fi
  say "ROLLBACK runner=$r drive-r1=$d"
}

case "$1" in
  check) check ;;
  rollback) rollback ;;
  "") install ;;
  *) echo "modes: check | rollback" ;;
esac
echo "package 082r1 done"
