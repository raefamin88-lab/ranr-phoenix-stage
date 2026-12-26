#!/data/data/com.termux/files/usr/bin/bash
# Package 082 - the nightly Drive copy runs after HA's own backup, and its status line tells the truth.
# Why: the copy ran at 03:35, before HA makes its own backup (about 05:00, at a random minute), so it
# always took yesterday's archive. And the OK line was written before the uploads had finished.
# Changes, nothing else: (1) copy 03:35 -> 06:00; (2) "no copy" check 05:00 -> 07:30 (left at 05:00 it
# would cry wolf every morning); (3) the backup runner writes its OK line after the Drive upload, with
# file count, total bytes and whether today's HA archive is in the copy. The Drive script and the Drive
# key are not touched. Old files are kept as *.pre-082. No HA restart (automations are reloaded).
# Notes: RANR repo, muse/workers/code/outbox/0088-build-first.md.
# In Termux on the phone:  bash ~/puller/work/pkg-082-drivetime.sh check
#                          bash ~/puller/work/pkg-082-drivetime.sh rollback   (undo)
exec < /dev/null        # the puller runs packages inside "while read": never eat its list
. "$HOME/puller/report.sh"
ID="082-drivetime"
SELF="$HOME/puller/work/pkg-082-drivetime.sh"
SELF_SHA=$(sha256sum "$SELF" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
CFG="$ROOTFS/opt/haconfig"
RB="$CFG/ranr_ha_backup"
RUNNER="$RB/ha_backup_runner.sh"
DRIVE="$RB/ha_backup_drive.sh"
YAML="$CFG/packages/ha_backup.yaml"
HALOG="$CFG/home-assistant.log"
MARK="$HOME/puller/pkg-082.installed"
API=http://127.0.0.1:8123
RUNNER_OLD="caf3039ef06cab05ba3903995302fcf1df7a98429d2b2ee3c0f07a713c5f3939"
RUNNER_NEW="af53ae3bbd654af87c1b322dca51bac54f81b74b314c95f04822604c09712a28"
YAML_OLD="3286ea246e18c1419b16ddacd5676de9f295dd82609d8ebda1bfaa8209df9393"
YAML_NEW="f245a45f17fbfdf82823626ab8760571304124868e447dd66146af0b248f45d3"
DRIVE_SHA="b2f3ed7e2f22b2dc2245dd96ff458e791066e25cdf96acbd7a823eac28f52457"   # pkg-044's script

say() { puller_report "$ID" "$1" "$SELF_SHA"; }
stop() { say "STOP: $1; nothing changed"; exit 0; }
sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
TOK=$(cat "$RB/token" 2>/dev/null)
ha() { curl -fsS -m 90 -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' "$@" 2>/dev/null; }

config_ok() { ha -X POST "$API/api/config/core/check_config" -d '{}' | grep -Eq '"result": ?"valid"'; }
reload() { ha -X POST "$API/api/services/automation/reload" -d '{}' >/dev/null; }
# $1 = copy time, $2 = check time: both automations show the new name and are switched on
loaded() {
  local e t j
  for e in "nightly_03_35 $1" "missed_check_04_05 $2"; do
    t=${e#* }
    j=$(ha "$API/api/states/automation.ha_backup_${e% *}") || return 1
    echo "$j" | grep -Eq "\"friendly_name\": ?\"[^\"]*HA backup - [a-z ]+ $t\"" || return 1
    echo "$j" | grep -Eq '"state": ?"on"' || return 1
  done
}
wait_loaded() { local i; for i in 1 2 3 4 5 6; do loaded "$1" "$2" && return 0; sleep "${PKG082_WAIT:-5}"; done; return 1; }
log_size() { wc -c < "$HALOG" 2>/dev/null | tr -d ' '; }
log_errors() {   # $1 = log size before; ERROR lines since then that name these backup automations
  local now; now=$(log_size)
  [ -n "$1" ] && [ -n "$now" ] && [ "$now" -ge "$1" ] || { echo unread; return; }
  tail -c +$(($1 + 1)) "$HALOG" | grep -E ' (ERROR|CRITICAL) ' | grep -ciE 'ha_backup|HA backup'
}
upload_state() {
  command -v flock >/dev/null 2>&1 || { echo unknown; return; }
  [ -f "$RB/runner.lock" ] || { echo idle; return; }
  flock -n "$RB/runner.lock" true && echo idle || echo running
}
put() {   # $1 = new file (already checked), $2 = target
  chmod --reference="$2" "$1" 2>/dev/null
  mv "$1" "$2"
}
restore() {   # put back whatever this package changed, only if it is still this package's file
  if [ "$(sum "$RUNNER")" = "$RUNNER_NEW" ] && [ "$(sum "$RUNNER.pre-082")" = "$RUNNER_OLD" ]; then
    cp -p "$RUNNER.pre-082" "$RUNNER.new" && mv "$RUNNER.new" "$RUNNER"; fi
  if [ "$(sum "$YAML")" = "$YAML_NEW" ] && [ "$(sum "$YAML.pre-082")" = "$YAML_OLD" ]; then
    cp -p "$YAML.pre-082" "$YAML.new" && mv "$YAML.new" "$YAML"; fi
}

new_runner() {
cat <<'RANR082RUN'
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
[ "$(cat $RB/last_verdict 2>/dev/null)" = "FAIL" ] && watch "BACKUP OK AGAIN $D: $nfiles files validated after the previous failure"
# pkg-082: no OK line until the Drive copy has finished.
set_helper ha_backup_result "$(TZ=Australia/Sydney date '+%d/%m %H:%M') COPIED $nfiles files, validated; uploading to Drive, no verdict yet"
echo "NONE $D" > "$RB/drive-status.txt"
echo OK > $RB/last_verdict
# --- pkg-022 Drive copy hook ---
DRIVE_SH="$(dirname "$0")/ha_backup_drive.sh"
[ -x "$DRIVE_SH" ] && timeout 28800 "$DRIVE_SH" "$D" "$nfiles" >> "$(dirname "$0")/drive.log" 2>&1 || true
# --- pkg-082: the final line, written after the uploads ---
# bytes of the same set of files the Drive script sends and checks
bytes=$(cd "$DST" && find . -type f ! -path './ranr_ha_backup/rclone.conf*' -printf '%s\n' | awk '{s+=$1} END {printf "%.0f", s}')
# is HA's own archive in this copy from today? (HA makes it about 05:00)
arch=$(TZ=Australia/Sydney find "$DST/backups" -maxdepth 1 -type f -name '*.tar' -printf '%TY%Tm%Td\n' 2>/dev/null | LC_ALL=C sort | tail -n 1)
case "$arch" in "$D") arch=today ;; "") arch=none ;; *) arch="old-$arch" ;; esac
dr_state= dr_day= dr_rest=
read -r dr_state dr_day dr_rest < "$RB/drive-status.txt" 2>/dev/null
[ "$dr_day" = "$D" ] || dr_state=STALE
case "$dr_state" in
  OK) drive="Drive: OK $dr_rest files, $bytes bytes" ;;
  FAIL) drive="Drive: FAILED $dr_rest" ;;
  *) if [ -x /opt/ranr-tools/rclone ] && [ -f "$RB/rclone.conf" ]; then drive="Drive: NOT FINISHED (see drive.log)"
     else drive="Drive: OFF, not connected"; fi ;;
esac
drive="$drive, archive=$arch"
echo "$drive" > "$RB/drive-line.txt"
phase "DONE OK $D $nfiles files validated | $drive"
set_helper ha_backup_result "$(TZ=Australia/Sydney date '+%d/%m %H:%M') OK, $nfiles files, validated (detached runner) | $drive"
exit 0
RANR082RUN
}

# only these four lines of the package file change
new_yaml() {
  sed -e 's/^    alias: \(.*\)HA backup - nightly 03:35$/    alias: \1HA backup - nightly 06:00/' \
      -e 's/^    triggers: \[{trigger: time, at: "03:35:00"}\]$/    triggers: [{trigger: time, at: "06:00:00"}]/' \
      -e 's/^    alias: \(.*\)HA backup - missed check 05:00$/    alias: \1HA backup - missed check 07:30/' \
      -e 's/^    triggers: \[{trigger: time, at: "05:00:00"}\]$/    triggers: [{trigger: time, at: "07:30:00"}]/' "$1"
}

install() {
  local r y before err
  [ -d "$RB" ] || stop "no backup folder in the HA config"
  r=$(sum "$RUNNER"); y=$(sum "$YAML")
  case "$r" in "$RUNNER_OLD"|"$RUNNER_NEW") ;; *) stop "the backup runner is not the one this package knows (${r:0:8})" ;; esac
  case "$y" in "$YAML_OLD"|"$YAML_NEW") ;; *) stop "ha_backup.yaml is not the one this package knows (${y:0:8})" ;; esac
  [ "$(sum "$DRIVE")" = "$DRIVE_SHA" ] || stop "the Drive script is not pkg-044's ($(sum "$DRIVE" | cut -c1-8))"
  [ -n "$TOK" ] || stop "no HA token on the phone"
  ha "$API/api/" >/dev/null || stop "HA does not answer"
  config_ok || stop "HA config check already fails before any change"

  if [ "$r" = "$RUNNER_OLD" ]; then
    cp -p "$RUNNER" "$RUNNER.pre-082" || stop "cannot keep a copy of the runner"
    new_runner > "$RUNNER.new"
    [ "$(sum "$RUNNER.new")" = "$RUNNER_NEW" ] && sh -n "$RUNNER.new" || stop "the new runner did not unpack right"
  fi
  if [ "$y" = "$YAML_OLD" ]; then
    cp -p "$YAML" "$YAML.pre-082" || stop "cannot keep a copy of ha_backup.yaml"
    new_yaml "$YAML" > "$YAML.new"
    [ "$(sum "$YAML.new")" = "$YAML_NEW" ] || stop "the new ha_backup.yaml did not come out right"
  fi
  before=$(log_size)
  if [ "$r" = "$RUNNER_OLD" ]; then put "$RUNNER.new" "$RUNNER" || { say "FAILED: could not place the runner"; exit 1; }; fi
  if [ "$y" = "$YAML_OLD" ]; then put "$YAML.new" "$YAML" || { restore; say "FAILED: could not place ha_backup.yaml; put back"; exit 1; }; fi
  [ -f "$MARK" ] || touch "$MARK"

  if ! config_ok; then restore; say "STOP: HA config check failed with the change; put back"; exit 0; fi
  reload
  if ! wait_loaded 06:00 07:30; then
    restore; reload
    say "STOP: HA did not load the new times; put back"; exit 0
  fi
  err=$(log_errors "$before")
  local word=OK; [ "$err" = 0 ] || word=CHECK
  say "$word copy=06:00 nocopy-check=07:30 line-after-upload=yes chk=OK loaded=yes LOGERR=$err old=kept"
}

check() {
  local r=other y=other d=other l=no v last=none
  [ "$(sum "$RUNNER")" = "$RUNNER_NEW" ] && r=new
  [ "$(sum "$RUNNER")" = "$RUNNER_OLD" ] && r=old
  [ "$(sum "$YAML")" = "$YAML_NEW" ] && y=new
  [ "$(sum "$YAML")" = "$YAML_OLD" ] && y=old
  [ "$(sum "$DRIVE")" = "$DRIVE_SHA" ] && d=ok
  loaded 06:00 07:30 && l=yes
  v=NOT-OK
  if [ "$r$y$d$l" = newnewokyes ]; then
    # only a run that finished after the install counts
    if [ -f "$MARK" ] && [ "$RB/drive-line.txt" -nt "$MARK" ]; then
      last=$(head -n 1 "$RB/drive-line.txt" | cut -c1-90)
      case "$last" in "Drive: OK "*", archive=today") v=OK ;; esac
    else
      v=PENDING
    fi
  fi
  say "CHECK $v runner=$r yaml=$y drive=$d loaded=$l upload=$(upload_state) last=[$last]"
}

rollback() {
  restore
  local r=other y=other l=no
  [ "$(sum "$RUNNER")" = "$RUNNER_OLD" ] && r=old
  [ "$(sum "$YAML")" = "$YAML_OLD" ] && y=old
  reload; wait_loaded 03:35 05:00 && l=yes
  say "ROLLBACK runner=$r yaml=$y loaded=$l"
}

case "$1" in
  check) check ;;
  rollback) rollback ;;
  "") install ;;
  *) echo "modes: check | rollback" ;;
esac
echo "package 082 done"
