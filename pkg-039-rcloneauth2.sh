#!/data/data/com.termux/files/usr/bin/bash
# Package 039 - rclone authorize, attempt 2 (036 hit its wall: the
# binary is NOT at /opt/ranr-tools/rclone - 022 installed the Debian
# package build). Locate rclone in the guest, copy the binary to
# Termux HOME (exec-safe), start authorize DETACHED host-side with
# a 25s URL wait, open the URL in the phone browser. Same consent
# design as 036; token lands in ~/rclone-auth.log only.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
LOG="$HOME/rclone-auth.log"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-039-rcloneauth2.sh" 2>/dev/null | cut -d' ' -f1)
FOUND=""
for p in "$ROOTFS/usr/bin/rclone" "$ROOTFS/opt/ranr-tools/rclone" "$ROOTFS/usr/local/bin/rclone"; do
  [ -x "$p" ] && FOUND="$p" && break
done
if [ -z "$FOUND" ]; then
  FOUND=$(ls "$ROOTFS"/usr/bin/rclone* "$ROOTFS"/opt/*/rclone 2>/dev/null | head -1)
fi
if [ -z "$FOUND" ] || [ ! -f "$FOUND" ]; then
  puller_report "039-rcloneauth2" "WALL: no rclone binary found in guest (checked /usr/bin, /usr/local/bin, /opt/ranr-tools) - 022 install location unknown" "$SELF_SHA"; exit 0
fi
cp "$FOUND" "$HOME/rclone-bin" && chmod 700 "$HOME/rclone-bin"
if [ ! -x "$HOME/rclone-bin" ]; then
  puller_report "039-rcloneauth2" "WALL: binary found at ${FOUND#$ROOTFS} but copy to HOME failed" "$SELF_SHA"; exit 0
fi
rm -f "$LOG"
setsid nohup "$HOME/rclone-bin" authorize "drive" > "$LOG" 2>&1 < /dev/null &
URL=""
for i in $(seq 1 25); do
  sleep 1
  URL=$(grep -ao 'http://127.0.0.1:[0-9]*/auth?[^ ]*' "$LOG" 2>/dev/null | head -1)
  [ -n "$URL" ] && break
done
if [ -z "$URL" ]; then
  puller_report "039-rcloneauth2" "WALL: authorize from ${FOUND#$ROOTFS} printed no URL in 25s: $(tail -c 120 "$LOG" 2>/dev/null | tr '\n' ' ')" "$SELF_SHA"; exit 0
fi
termux-open-url "$URL" 2>/dev/null || termux-open "$URL" 2>/dev/null || true
puller_report "039-rcloneauth2" "consent page OPENED on phone browser (rclone at ${FOUND#$ROOTFS}); authorize WAITING for the Allow tap" "$SELF_SHA"
echo "package 039 done"
