#!/data/data/com.termux/files/usr/bin/bash
# Package 036 - rclone authorize, phone-side (main chat's corrected
# route, 24 Dec): the house account lives on THIS phone, so the
# consent flow runs here. Starts rclone authorize DETACHED on the
# Termux side (survives this package's session - the pkg-018
# kill-on-exit lesson), reads the local auth URL it prints, and
# opens it in the phone's own browser via termux-open-url. The flow
# then waits for the single human action in the chain: Raef's Allow
# tap on the Realme's screen. The token lands in ~/rclone-auth.log;
# a follow-up package places the config. No repo/puller path ever
# carries the token.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
RC="$ROOTFS/opt/ranr-tools/rclone"
LOG="$HOME/rclone-auth.log"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-036-rcloneauth.sh" 2>/dev/null | cut -d' ' -f1)
if [ ! -x "$RC" ]; then
  puller_report "036-rcloneauth" "FAILED: rclone binary missing at /opt/ranr-tools/rclone (022 install did not persist?)" "$SELF_SHA"; exit 0
fi
rm -f "$LOG"
setsid nohup "$RC" authorize "drive" > "$LOG" 2>&1 < /dev/null &
sleep 8
URL=$(grep -ao 'http://127.0.0.1:[0-9]*/auth?[^ ]*' "$LOG" 2>/dev/null | head -1)
if [ -z "$URL" ]; then
  puller_report "036-rcloneauth" "WALL: authorize started but printed no local URL in 8s: $(tail -c 130 "$LOG" 2>/dev/null | tr '\n' ' ')" "$SELF_SHA"; exit 0
fi
termux-open-url "$URL" 2>/dev/null || termux-open "$URL" 2>/dev/null || true
puller_report "036-rcloneauth" "consent page OPENED on the phone browser; authorize flow WAITING for the Allow tap (house account)" "$SELF_SHA"
echo "package 036 done"
