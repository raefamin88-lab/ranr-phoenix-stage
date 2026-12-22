#!/data/data/com.termux/files/usr/bin/bash
# Package 017 - close pkg-016's three gaps (22 Dec, main chat's reads):
# (1) 016's report was ~330 chars; the helper's max is 255 and HA silently
#     rejected the set_value - the report "posted" but never landed.
#     -> report.sh now hard-caps the report (this package installs it).
# (2) reload=skipped-no-token: no API token exists at any of the three
#     known locations, so automations were never reloaded.
#     -> token hunt first; if absent, activate by sv restart ha instead.
#     The token a human must create (HA Profile > Security > long-lived
#     token) belongs at /opt/haconfig/ranr_ha_backup/token - until it
#     exists, read-back verification rides Muse's cloud-side watch.
# (3) Proof "no verdict in 30 min": the runner's stability gate read
#     /proc/uptime, which is permission-denied in this context, so the
#     age calc broke and the runner sat in its WAITING loop past the
#     package's 30-min poll. -> gate now uses .ha_run.lock's mtime (HA
#     writes it at startup); any stale runner is killed first.
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
CFG="$ROOTFS/opt/haconfig"
RB="$CFG/ranr_ha_backup"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-017-backupfix.sh" 2>/dev/null | cut -d' ' -f1)

# ---- Phase A: diag (token hunt + runner state; existence only) ----
TOKFOUND="absent"; TOK=""
for cand in "$RB/token" "$CFG/.storage/ranr_local_token" "$HOME/ha-local-token"; do
  if [ -f "$cand" ]; then TOKFOUND="$cand"; TOK=$(cat "$cand"); break; fi
done
RSTAT=$(tail -1 "$RB/status.txt" 2>/dev/null | cut -c1-80)
RPID=$(cat "$RB/runner.pid" 2>/dev/null)
RALIVE="no"
if [ -n "$RPID" ] && tr '\0' ' ' < "/proc/$RPID/cmdline" 2>/dev/null | grep -q ha_backup_runner; then
  RALIVE="yes"; kill -TERM "$RPID" 2>/dev/null; sleep 2; kill -KILL "$RPID" 2>/dev/null
fi
RLOG=$(tail -2 "$RB/runner.log" 2>/dev/null | tr '\n' ' ' | cut -c1-90)

# ---- Phase B1: install hardened report.sh (fetched from the repo) ----
curl -fsSL "https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main/report.sh?t=$(date +%s)" -o "$HOME/puller/work/report.sh.new" 2>/dev/null
if [ -f "$HOME/puller/work/report.sh.new" ] && grep -q 'HARD CAP' "$HOME/puller/work/report.sh.new"; then
  cp "$HOME/puller/report.sh" "$HOME/puller/report.sh.pre-017" 2>/dev/null
  cp "$HOME/puller/work/report.sh.new" "$HOME/puller/report.sh"
fi

# ---- Phase B2: runner with the lock-file stability gate ----
cat > "$RB/ha_backup_runner.sh" <<'P017RUN'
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
phase "DONE OK $D $nfiles files validated"
set_helper ha_backup_latest "$D"
api_post /api/services/input_number/set_value "{\"entity_id\":\"input_number.ha_backup_count\",\"value\":$count}"
set_helper ha_backup_result "$(TZ=Australia/Sydney date '+%d/%m %H:%M') OK, $nfiles files, validated (detached runner)"
[ "$(cat $RB/last_verdict 2>/dev/null)" = "FAIL" ] && watch "BACKUP OK AGAIN $D: $nfiles files validated after the previous failure"
echo OK > $RB/last_verdict
exit 0
P017RUN
chmod 755 "$RB/ha_backup_runner.sh"

# ---- Phase C: activation ----
ACT="none"
if [ -n "$TOK" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 20 -X POST "http://127.0.0.1:8123/api/services/automation/reload" -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' -d '{}' 2>/dev/null)
  ACT="reload-api http-$code"
else
  sv restart ha 2>/dev/null
  ACT="ha-restart"
  for i in $(seq 1 24); do
    c=$(curl -s -o /dev/null -w '%{http_code}' -m 8 "http://127.0.0.1:8123/" 2>/dev/null)
    [ "$c" = "200" ] || [ "$c" = "401" ] || [ "$c" = "302" ] && { ACT="ha-restart api-up($c) after $((i * 10))s"; break; }
    sleep 10
  done
fi

# ---- Phase D: proof re-run (launcher chain, detached entry) ----
setsid nohup proot-distro login debian -- sh /config/ranr_ha_backup/ha_backup.sh >/dev/null 2>&1 < /dev/null &
PROOF="no verdict in 25 min"
for i in $(seq 1 50); do
  sleep 30
  S=$(tail -1 "$RB/status.txt" 2>/dev/null)
  case "$S" in *"DONE OK"*) PROOF="$S"; break;; *"DONE FAILED"*) PROOF="$S"; break;; esac
done

puller_report "017-backupfix" "token=$TOKFOUND; stale-runner-alive=$RALIVE (killed); activation=$ACT; proof=[$PROOF]" "$SELF_SHA"
echo "package 017 done"
