#!/data/data/com.termux/files/usr/bin/bash
# Package 016 - HA backup REDESIGN (22 Dec spec, main chat).
# Why: the old design ran the whole backup (copy + a second-HA check_config)
# synchronously inside HA's 60-second shell_command window. On 20 Dec the
# backup SUCCEEDED but its report-back was killed at 60 s and recorded as
# "FAILED:" with an empty reason; on 22 Dec, after the 03:06 stack bounce,
# the 03:36 run failed for real. New design: the shell_command target only
# LAUNCHES a detached runner and returns in ~1 s; the runner waits for HA
# stability (~15 min up), copies, validates off-leash, and writes the final
# verdict itself (helpers via the local API + BACKUP-STATUS.txt + a status
# file). Failures alert the main-chat watch the same morning via the
# puller webhook (one per failure; one recovery line after).
# Phases: A forensics (03:06/03:36 window) -> B install -> C proof run ->
# D restore proof (scratch only; live config never touched).
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
CFG="$ROOTFS/opt/haconfig"
RB="$CFG/ranr_ha_backup"
BKROOT="$ROOTFS/opt/ha-backups"
DIAG="$CFG/www/ranr-diag-backup.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-016-backup.sh" 2>/dev/null | cut -d' ' -f1)
TOK=""
[ -f "$RB/token" ] && TOK=$(cat "$RB/token")
api() { curl -fsS -m 15 "http://127.0.0.1:8123$1" -H "Authorization: Bearer $TOK" ${2:-} ${3:-} ${4:-} ${5:-} 2>/dev/null; }

# ---------------- Phase A: forensics (before changing anything) ----------
{
  echo "=== 016 forensics $(date) - window 22 Dec 03:00-03:40 AEDT"
  echo "-- ha_backup_result helper now:"
  api "/api/states/input_text.ha_backup_result" | head -c 400; echo
  echo "-- backup folders:"
  ls -1 "$BKROOT" 2>/dev/null | tail -6
  echo "-- 20261222 folder + status:"
  ls -la "$BKROOT/20261222" 2>/dev/null | head -8
  cat "$BKROOT/20261222/BACKUP-STATUS.txt" 2>/dev/null || echo "(no BACKUP-STATUS.txt)"
  echo "-- HA log: start lines + 03:0x-03:4x lines (22 Dec):"
  grep -E 'Starting Home Assistant|2026-12-22 03:[0-4]' "$CFG/home-assistant.log" 2>/dev/null | head -25
  echo "-- HA log.1 (if rotated):"
  grep -E 'Starting Home Assistant' "$CFG/home-assistant.log.1" 2>/dev/null | tail -3
  echo "-- keeper log candidates:"
  for k in "$HOME/keeper.log" "$PREFIX/var/log/sv/keeper/current" "$HOME/logs/keeper.log"; do
    [ -f "$k" ] && { echo "[$k]"; grep -E '2026-12-22 03:[0-4]|Dec 22 03:[0-4]' "$k" 2>/dev/null | head -10; }
  done
  echo "-- hass processes (pid elapsed-s cmdline):"
  UP=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  for p in /proc/[0-9]*; do
    C=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
    case "$C" in *hass*) ST=$(awk '{print $22}' "$p/stat" 2>/dev/null); echo "${p#/proc/} $((UP - ST/100))s $C" | cut -c1-110;; esac
  done
  echo "-- service stats:"
  for s in "$PREFIX/var/service"/*/supervise/stat; do echo "$s: $(cat "$s" 2>/dev/null)"; done 2>/dev/null | sed "s|$PREFIX/var/service/||"
} > "$DIAG" 2>&1
chmod 644 "$DIAG" 2>/dev/null
F_STATUS=$(cat "$BKROOT/20261222/BACKUP-STATUS.txt" 2>/dev/null | head -1 | cut -c1-60)
[ -n "$F_STATUS" ] || F_STATUS="(no status file in 20261222)"

# ---------------- Phase B: install (hash-gated) --------------------------
H_SH=$(sha256sum "$RB/ha_backup.sh" 2>/dev/null | cut -d' ' -f1)
H_YAML=$(sha256sum "$CFG/packages/ha_backup.yaml" 2>/dev/null | cut -d' ' -f1)
if [ "$H_SH" != "7bccdd4e007279d668b7fe7e774a9d8a10f767464f8f02e925bcae92e676ee5e" ] || \
   [ "$H_YAML" != "b1ee8e910af89b63ff38a6497fa1e8d50e4ca6fe8684a3adaf0e1c0ce49db5c1" ]; then
  puller_report "016-backup" "ABORTED: deployed backup files differ from the known copies (sh=$H_SH yaml=$H_YAML). Nothing changed. Forensics: /local/ranr-diag-backup.txt" "$SELF_SHA"
  exit 0
fi
mkdir -p "$HOME/puller/backups-016"
cp "$RB/ha_backup.sh" "$HOME/puller/backups-016/ha_backup.sh.orig"
cp "$CFG/packages/ha_backup.yaml" "$HOME/puller/backups-016/ha_backup.yaml.orig"

# ---- new launcher (the shell_command target; returns in ~1 s) ----
cat > "$RB/ha_backup.sh" <<'P016LAUNCH'
#!/bin/sh
# HA backup LAUNCHER (22 Dec 2026 redesign). HA's shell_command window is
# 60 s; the real backup takes minutes. This only starts the detached
# runner and returns immediately. The runner writes the final verdict.
D=$(TZ=Australia/Sydney date +%Y%m%d)
setsid nohup sh /config/ranr_ha_backup/ha_backup_runner.sh >/config/ranr_ha_backup/runner.log 2>&1 < /dev/null &
echo "STARTED $D detached"
P016LAUNCH

# ---- the detached runner ----
cat > "$RB/ha_backup_runner.sh" <<'P016RUN'
#!/bin/sh
# HA backup RUNNER (22 Dec 2026 redesign) - runs DETACHED from HA.
# Waits for HA stability, copies, validates off the 60 s leash, and is the
# single writer of the final verdict: BACKUP-STATUS.txt in the folder,
# the HA helpers via the local API, status.txt beside this script, and -
# on failure, or on the first success after a failure - one line to the
# main-chat watch via the puller webhook.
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
trap 'rc=$?; if [ $rc -ne 0 ] && ! grep -q "^.* DONE" $STATUS 2>/dev/null; then phase "DONE FAILED runner exited early rc=$rc"; set_helper ha_backup_result "$(TZ=Australia/Sydney date "+%d/%m %H:%M") FAILED: runner exited early"; watch "BACKUP FAILED $D: runner exited early rc=$rc"; echo FAIL > $RB/last_verdict; fi' EXIT

# --- stability gate: HA up >= 900 s (a wait is NOT a failure) ---
ha_age() {
  up=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1); best=0
  for p in /proc/[0-9]*; do
    c=$(tr '\0' ' ' < $p/cmdline 2>/dev/null)
    case "$c" in *check_config*) continue;; *hass*) ;; *) continue;; esac
    st=$(awk '{print $22}' $p/stat 2>/dev/null) || continue
    el=$((up - st / 100)); [ $el -gt $best ] && best=$el
  done
  echo $best
}
n=0
while [ $(ha_age) -lt 900 ]; do
  n=$((n + 1)); [ $n -gt 40 ] && fail "HA never stabilised (uptime gate 80 min)"
  phase "WAITING HA stability: age $(ha_age)s < 900s (not a failure)"
  sleep 120
done

# --- copy (same excludes as the 19 Dec script) ---
phase "COPYING to $DST"
rm -rf "$DST"; mkdir -p "$DST" || fail "mkdir $DST"
(cd /config && tar --exclude='./home-assistant_v2.db*' --exclude='./home-assistant.log*' --exclude='./__pycache__' --exclude='./deps' -cf - . | tar -xf - -C "$DST") || fail "copy"
[ -f "$DST/configuration.yaml" ] || fail "no configuration.yaml in copy"
[ -d "$DST/.storage" ] || fail "no .storage in copy"

# --- registry parse ---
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

# --- full config check (detached: no 60 s leash any more) ---
phase "VALIDATING check_config (detached)"
timeout 600 /opt/havenv312/bin/hass -c "$DST" --script check_config > "$DST/check_config.log" 2>&1
[ $? -ne 0 ] && fail "check_config (see $D/check_config.log)"

# --- verdict ---
nfiles=$(find "$DST" -type f | wc -l)
count=$(ls -1 /opt/ha-backups | grep -c '^[0-9]')
echo "OK $D validated $(TZ=Australia/Sydney date '+%F %T')" > "$DST/BACKUP-STATUS.txt"
phase "DONE OK $D $nfiles files validated"
set_helper ha_backup_latest "$D"
api_post /api/services/input_number/set_value "{\"entity_id\":\"input_number.ha_backup_count\",\"value\":$count}"
set_helper ha_backup_result "$(TZ=Australia/Sydney date '+%d/%m %H:%M') OK, $nfiles files, validated (detached runner)"
[ "$(cat $RB/last_verdict 2>/dev/null)" = "FAIL" ] && watch "BACKUP OK AGAIN $D: $nfiles files validated after the previous failure"
echo OK > $RB/last_verdict
exit 0
P016RUN
chmod 755 "$RB/ha_backup.sh" "$RB/ha_backup_runner.sh"

# ---- new package YAML (helpers/sensors/shell_command unchanged;
# ---- nightly automation records the launch honestly; the runner owns
# ---- the verdict; missed-check moves to 05:00, runner-aware) ----
cat > "$CFG/packages/ha_backup.yaml" <<'P016YAML'
# 💾 HA config backup (Phoenix, 19 Dec 2026; REDESIGNED 22 Dec 2026).
# The old design ran copy + a second-HA check_config synchronously inside
# HA's 60 s shell_command window and its report-back kept dying at the
# leash (20 Dec: backup fine, recorded FAILED). Now shell_command only
# launches a DETACHED runner (ha_backup_runner.sh): it waits for HA
# stability, copies, validates off-leash, and writes the final verdict
# itself (helpers + BACKUP-STATUS.txt + status file). Failures alert the
# main-chat watch the same morning via the puller webhook.
input_text:
  ha_backup_latest:   {name: HA backup latest folder, max: 32, icon: mdi:folder-clock}
  ha_backup_result:   {name: HA backup last result, max: 255, icon: mdi:backup-restore}
input_number:
  ha_backup_count:    {name: HA backup folders kept, min: 0, max: 999, step: 1, mode: box, icon: mdi:folder-multiple}

template:
  - sensor:
      - name: HA backup latest
        unique_id: ha_backup_latest_sensor
        icon: mdi:folder-clock
        state: "{{ states('input_text.ha_backup_latest') }}"
      - name: HA backup count
        unique_id: ha_backup_count_sensor
        icon: mdi:folder-multiple
        state: "{{ states('input_number.ha_backup_count') | int(0) }}"

shell_command:
  ha_backup_now: "sh /config/ranr_ha_backup/ha_backup.sh"
  ha_backup_prune_plan: "sh /config/ranr_ha_backup/ha_prune.sh plan"
  ha_backup_prune_run: "sh /config/ranr_ha_backup/ha_prune.sh run"

automation:
  - id: ha_backup_nightly
    alias: 💾 HA backup - nightly 03:35
    mode: single
    max_exceeded: silent
    triggers: [{trigger: time, at: "03:35:00"}]
    actions:
      - action: shell_command.ha_backup_now
        response_variable: res
        continue_on_error: true
      - variables:
          line: "{{ (res.stdout | default('') | trim).split('\n')[-1] if res is defined else '' }}"
      - if: "{{ line.startswith('STARTED') }}"
        then:
          - action: input_text.set_value
            target: {entity_id: input_text.ha_backup_result}
            data: {value: "{{ now().strftime('%d/%m %H:%M') }} STARTED - detached runner working; verdict to follow"}
        else:
          - action: input_text.set_value
            target: {entity_id: input_text.ha_backup_result}
            data: {value: "{{ now().strftime('%d/%m %H:%M') }} FAILED at launch: {{ (line | default('no answer'))[:120] }}"}
          - action: script.glass_push
            data: {nid: ha.backup, who: raef, kind: bot_fail, topic: bots, urgent: false, title: "💾 HA backup: 🟡 Tonight's copy failed", message: "❓ Why: the nightly HA config copy did not launch\n👉 Do: open Home Glass", push_data: {tag: ha-backup, clickAction: /hg-me/alerts, fb_bot: ha-backup}}

  - id: ha_backup_missed_check
    alias: 💾 HA backup - missed check 05:00
    mode: single
    triggers: [{trigger: time, at: "05:00:00"}]
    conditions:
      - condition: template
        value_template: "{{ states('input_text.ha_backup_latest') != now().strftime('%Y%m%d') }}"
      - condition: template
        value_template: "{{ not (states('input_text.ha_backup_result').startswith(now().strftime('%d/%m')) and 'STARTED' in states('input_text.ha_backup_result')) }}"
    actions:
      - action: script.glass_push
        data: {nid: ha.backup, who: raef, kind: bot_fail, topic: bots, urgent: false, title: "💾 HA backup: 🟡 No copy last night", message: "❓ Why: the nightly HA config copy is missing\n👉 Do: open Home Glass", push_data: {tag: ha-backup, clickAction: /hg-me/alerts, fb_bot: ha-backup}}
P016YAML

# ---- reload automations so the new nightly shape is live tonight ----
RELOAD="skipped-no-token"
if [ -n "$TOK" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 20 -X POST "http://127.0.0.1:8123/api/services/automation/reload" -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' -d '{}' 2>/dev/null)
  RELOAD="http-$code"
fi

# ---------------- Phase C: proof run through the real chain --------------
proot-distro login debian -- sh /config/ranr_ha_backup/ha_backup.sh >/dev/null 2>&1
PROOF="no verdict in 30 min"
for i in $(seq 1 60); do
  sleep 30
  S=$(tail -1 "$RB/status.txt" 2>/dev/null)
  case "$S" in
    *"DONE OK"*) PROOF="$S"; break;;
    *"DONE FAILED"*) PROOF="$S"; break;;
  esac
done
HELPER_AFTER=$(api "/api/states/input_text.ha_backup_result" | grep -o '"state": *"[^"]*"' | head -1 | cut -c1-90)

# ---------------- Phase D: restore proof (scratch only) ------------------
GOOD=""
for d in $(ls -1 "$BKROOT" 2>/dev/null | grep '^[0-9]' | sort -r); do
  case "$(cat "$BKROOT/$d/BACKUP-STATUS.txt" 2>/dev/null)" in OK*) GOOD="$d"; break;; esac
done
RESTORE="no good backup folder found"
if [ -n "$GOOD" ]; then
  SCR="$ROOTFS/opt/ha-restore-test"
  rm -rf "$SCR"; mkdir -p "$SCR"
  cp -a "$BKROOT/$GOOD/." "$SCR/" 2>/dev/null
  NS=$(find "$BKROOT/$GOOD" -type f | wc -l); ND=$(find "$SCR" -type f | wc -l)
  REG=$(python3 -c "
import json, os
bad = 0
for name, key in [('core.area_registry','areas'),('core.device_registry','devices'),('core.entity_registry','entities'),('core.config_entries','entries')]:
    try: json.load(open(os.path.join('$SCR/.storage', name)))
    except Exception: bad += 1
print('registries-ok' if bad == 0 else 'registries-FAIL')" 2>/dev/null)
  proot-distro login debian -- timeout 600 /opt/havenv312/bin/hass -c /opt/ha-restore-test --script check_config > "$HOME/puller/restore-check-016.log" 2>&1
  CKRC=$?
  rm -rf "$SCR"
  RESTORE="folder $GOOD: files src=$NS restored=$ND, $REG, check_config exit $CKRC"
fi

puller_report "016-backup" "forensics: 20261222 status=[$F_STATUS] (full: /local/ranr-diag-backup.txt). Installed detached runner (reload=$RELOAD). Proof: [$PROOF] helper: $HELPER_AFTER. Restore: [$RESTORE]" "$SELF_SHA"
echo "package 016 done"
