#!/data/data/com.termux/files/usr/bin/bash
# Package 008 - broker will not stay up (pkg-007: mosquitto run 0->0 despite
# sv up + restart). Get mosquitto's own error output, then escalate:
# force-restart via runsv, else a detached manual start to light the house.
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
D="$HOME/puller/diag-20261221"
mkdir -p "$D"
SVC="$SVDIR/mosquitto"
sv status "$SVC" > "$D/mqtt-status.txt" 2>&1
cat "$SVC/run" > "$D/mqtt-run.txt" 2>&1
ls -la "$SVC" >> "$D/mqtt-status.txt" 2>&1
[ -f "$LOGDIR/sv/mosquitto/current" ] && tail -c 3000 "$LOGDIR/sv/mosquitto/current" > "$D/mqtt-svlog-tail.txt"

port() { (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null && echo up || echo down; }
# foreground test: run the service's own command for 6 s, capture everything
CMD=$(grep -E 'mosquitto' "$SVC/run" | grep -v '^#' | tail -1 | sed 's/^exec //')
echo "cmd: $CMD" > "$D/mqtt-fg.txt"
timeout 6 bash -c "$CMD" >> "$D/mqtt-fg.txt" 2>&1
FG=$(grep -iE 'error|fail|unable|cannot|denied|address' "$D/mqtt-fg.txt" | head -1 | cut -c1-55)
[ -n "$FG" ] || FG="fg-clean"

VIA="none"
if [ "$(port)" = "down" ]; then sv force-restart "$SVC" 2>/dev/null; sleep 6; [ "$(port)" = "up" ] && VIA="runsv"; fi
if [ "$(port)" = "down" ]; then setsid bash -c "$CMD" > "$D/mqtt-manual.log" 2>&1 < /dev/null & sleep 5; [ "$(port)" = "up" ] && VIA="manual"; fi
P=$(port)
ZKEY=""
if [ "$P" = "up" ]; then
  sv restart "$SVDIR/z2m" 2>/dev/null; sleep 40
  ZL=$(ls -t "$PREFIX/var/lib/proot-distro/containers/debian/rootfs/opt/z2m/data/log/"*/log.txt 2>/dev/null | head -1)
  ZKEY=$(tail -30 "$ZL" 2>/dev/null | grep -iE 'mqtt.*connect|online' | tail -1 | cut -c1-60)
  [ -n "$ZKEY" ] || ZKEY=$(tail -2 "$ZL" 2>/dev/null | tail -1 | cut -c1-60)
fi
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-008-mqfix.sh" 2>/dev/null | cut -d' ' -f1)
puller_report "008-mqfix" "port=$P via=$VIA fg=[$FG] z2m=[$ZKEY]" "${SELF_SHA:-self}"
echo "package 008 done"
