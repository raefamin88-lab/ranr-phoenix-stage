#!/data/data/com.termux/files/usr/bin/bash
# Package 018 - READ-ONLY: why did the backup runner produce no verdict
# in either 016's or 017's proof? Capture the runner's own traces.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
CFG="$ROOTFS/opt/haconfig"
RB="$CFG/ranr_ha_backup"
DIAG="$CFG/www/ranr-diag-backup.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-018-backupdiag.sh" 2>/dev/null | cut -d' ' -f1)
{
  echo "=== 018 backup-runner diag $(date)"
  echo "-- status.txt (full) + mtime:"; ls -la "$RB/status.txt" 2>/dev/null; cat "$RB/status.txt" 2>/dev/null
  echo "-- runner.log (full):"; cat "$RB/runner.log" 2>/dev/null | head -30
  echo "-- runner.pid: $(cat "$RB/runner.pid" 2>/dev/null)"
  echo "-- processes matching runner/proot:"
  for p in /proc/[0-9]*; do
    C=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
    case "$C" in *ha_backup*|*proot-distro*) echo "${p#/proc/} ppid=$(sed -n 's/^PPid:[[:space:]]*//p' "$p/status" 2>/dev/null) $C" | cut -c1-130;; esac
  done
  echo "-- .ha_run.lock:"; ls -la "$CFG/.ha_run.lock" 2>/dev/null; stat -c '%y' "$CFG/.ha_run.lock" 2>/dev/null
  echo "-- now: $(date)"
  echo "-- token candidates (size only):"
  for cand in "$RB/token" "$CFG/.storage/ranr_local_token" "$HOME/ha-local-token"; do
    [ -f "$cand" ] && echo "$cand size=$(stat -c %s "$cand" 2>/dev/null)" || echo "$cand absent"
  done
  echo "-- installed runner/launcher shas:"
  sha256sum "$RB/ha_backup_runner.sh" "$RB/ha_backup.sh" 2>/dev/null | cut -c1-16,66-
  echo "-- last_verdict: $(cat "$RB/last_verdict" 2>/dev/null)"
  echo "-- newest backup folders + status:"
  for d in $(ls -1 "$ROOTFS/opt/ha-backups" 2>/dev/null | grep '^[0-9]' | sort -r | head -3); do
    echo "$d: $(cat "$ROOTFS/opt/ha-backups/$d/BACKUP-STATUS.txt" 2>/dev/null | head -1)"
  done
  echo "-- puller status:"; cat "$HOME/puller/status.txt" 2>/dev/null
} > "$DIAG" 2>&1
chmod 644 "$DIAG" 2>/dev/null
ST=$(tail -1 "$RB/status.txt" 2>/dev/null | cut -c1-70)
RP=$(cat "$RB/runner.pid" 2>/dev/null)
ALIVE="no"; [ -n "$RP" ] && [ -d "/proc/$RP" ] && ALIVE="yes"
puller_report "018-backupdiag" "status=[$ST] runner-pid=$RP alive=$ALIVE full=/local/ranr-diag-backup.txt" "$SELF_SHA"
echo "package 018 done"
