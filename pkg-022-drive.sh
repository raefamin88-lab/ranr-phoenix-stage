#!/data/data/com.termux/files/usr/bin/bash
# Package 022 - Drive copy for the nightly HA backup (Raef's tap
# "Copy to Drive too", 22 Dec). Local backup stays PRIMARY: this
# package only adds, after a validated local verdict, an upload of
# the dated folder to the house Google account's Drive (rclone,
# remote "gdrive", folder PhoenixBackups/<YYYYMMDD>), verified by
# LISTING the remote folder and comparing file counts - never by
# the upload's exit word. The Drive outcome is appended to the same
# helper the local verdict uses (input_text.ha_backup_result,
# prefix preserved, total <255). A Drive failure never changes the
# local verdict. NO credentials in this package: the rclone config
# (OAuth token) is placed on the phone by a separate setup step;
# until it exists the hook no-ops and this package reports
# AWAITING-SETUP. Nothing is restarted.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-022-drive.sh" 2>/dev/null | cut -d' ' -f1)
OUT=$(proot-distro login debian -- bash -s <<'P022E' 2>&1
set -u
RB=/config/ranr_ha_backup
# ---------- Phase A: rclone in the guest ----------
RC=/opt/ranr-tools/rclone
VER=""
if [ -x "$RC" ]; then
  VER=$($RC version 2>/dev/null | head -1)
else
  mkdir -p /opt/ranr-tools
  if apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq rclone >/dev/null 2>&1 && command -v rclone >/dev/null; then
    cp "$(command -v rclone)" "$RC"; VER=$($RC version 2>/dev/null | head -1)
  else
    cd /tmp && curl -fsSL -o rclone.zip "https://downloads.rclone.org/v1.68.2/rclone-v1.68.2-linux-arm64.zip" \
      && python3 -c "import zipfile; zipfile.ZipFile('rclone.zip').extractall('/tmp/rclone-x')" \
      && cp /tmp/rclone-x/rclone-v1.68.2-linux-arm64/rclone "$RC" && chmod +x "$RC" \
      && VER=$($RC version 2>/dev/null | head -1)
  fi
fi
if [ -z "$VER" ]; then echo "RESULT: FAILED rclone install (apt and zip routes both failed)"; exit 0; fi
echo "rclone: $VER"
# ---------- Phase B: the drive script ----------
cat > "$RB/ha_backup_drive.sh" <<'DRIVEEOF'
#!/bin/bash
# pkg-022: upload last night's validated backup folder to Drive and
# append the outcome to input_text.ha_backup_result. Args: $1=YYYYMMDD $2=local file count.
# No-ops silently while the rclone config is absent (setup step owed).
RB=/config/ranr_ha_backup
RC=/opt/ranr-tools/rclone
CONF="$RB/rclone.conf"
D="$1"; LOCAL_N="$2"
[ -x "$RC" ] && [ -f "$CONF" ] || { echo "$(date) not configured - skipping" >> "$RB/drive.log"; exit 0; }
SRC="/opt/ha-backups/$D"
DST="gdrive:PhoenixBackups/$D"
TOK=$(cat "$RB/token" 2>/dev/null)
set_helper() {
  curl -s -m 20 -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
    -d "{\"entity_id\":\"input_text.ha_backup_result\",\"value\":\"$1\"}" \
    http://127.0.0.1:8123/api/services/input_text/set_value >/dev/null 2>&1
}
append_outcome() {
  CUR=$(curl -s -m 15 -H "Authorization: Bearer $TOK" http://127.0.0.1:8123/api/states/input_text.ha_backup_result 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin).get('state',''))" 2>/dev/null)
  case "$CUR" in *"Drive:"*) return 0;; esac
  case "$CUR" in *"OK, "*"validated"*) set_helper "$(echo "$CUR | $1" | cut -c1-250)";; esac
}
"$RC" copy "$SRC" "$DST" --config "$CONF" --transfers 4 --checkers 8 --contimeout 30s --timeout 600s --retries 3 >> "$RB/drive.log" 2>&1
RC_RC=$?
REMOTE_N=$("$RC" lsf -R "$DST" --config "$CONF" 2>/dev/null | wc -l)
if [ "$RC_RC" -eq 0 ] && [ "$REMOTE_N" = "$LOCAL_N" ]; then
  echo "$(date) Drive OK $D files=$REMOTE_N" >> "$RB/drive.log"
  echo "OK $D $REMOTE_N" > "$RB/drive-status.txt"
  append_outcome "Drive: OK $REMOTE_N files listed"
else
  echo "$(date) Drive FAILED $D rc=$RC_RC local=$LOCAL_N remote=$REMOTE_N" >> "$RB/drive.log"
  echo "FAIL $D rc=$RC_RC local=$LOCAL_N remote=$REMOTE_N" > "$RB/drive-status.txt"
  append_outcome "Drive: FAILED rc=$RC_RC local=$LOCAL_N remote=$REMOTE_N"
fi
DRIVEEOF
chmod +x "$RB/ha_backup_drive.sh"
# ---------- Phase C: hook the runner (anchor-checked, idempotent) ----------
python3 - "$RB/ha_backup_runner.sh" <<'PATCHPY'
import sys, shutil, pathlib
p = pathlib.Path(sys.argv[1])
t = p.read_text()
if "pkg-022 Drive copy hook" in t:
    print("runner hook: already present"); sys.exit(0)
anchor = "echo OK > $RB/last_verdict"
if t.count(anchor) != 1:
    print(f"runner hook: REFUSED (anchor found {t.count(anchor)}x, need exactly 1)"); sys.exit(0)
shutil.copy2(p, p.with_name("ha_backup_runner.sh.bak-022"))
hook = anchor + '\n# --- pkg-022 Drive copy hook ---\nDRIVE_SH="$(dirname "$0")/ha_backup_drive.sh"\n[ -x "$DRIVE_SH" ] && "$DRIVE_SH" "$D" "$nfiles" >> "$(dirname "$0")/drive.log" 2>&1 || true'
p.write_text(t.replace(anchor, hook))
print("runner hook: installed (backup ha_backup_runner.sh.bak-022)")
PATCHPY
# ---------- Phase D: is the Drive remote configured? ----------
if [ -f "$RB/rclone.conf" ] && /opt/ranr-tools/rclone lsd gdrive: --config "$RB/rclone.conf" >/dev/null 2>&1; then
  echo "RESULT: READY - rclone in, hook in, Drive remote CONFIGURED (copy live tonight)"
else
  echo "RESULT: STAGED - rclone in, hook in; Drive remote NOT configured (setup step: rclone authorize token -> $RB/rclone.conf)"
fi
P022E
)
echo "$OUT"
SUM=$(echo "$OUT" | grep -a '^RESULT' | cut -c1-150)
RCV=$(echo "$OUT" | grep -a '^rclone:' | cut -c1-40)
puller_report "022-drive" "$RCV $SUM" "$SELF_SHA"
echo "package 022 done"
