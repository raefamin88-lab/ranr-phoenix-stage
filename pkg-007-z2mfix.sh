#!/data/data/com.termux/files/usr/bin/bash
# Package 007 - URGENT: MQTT/Zigbee down since 03:36 (second night running,
# the minute after the 03:35 HA backup fires and fails empty). Diagnose,
# snapshot the evidence, then conditionally recover: broker first, then Z2M.
# Radio rule honoured: no coordinator power action, no probing - Z2M is
# restarted as a service only, which is its normal recovery path.
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
D="$HOME/puller/diag-20261221"
mkdir -p "$D"

st() { sv status "$SVDIR/$1" 2>&1 | head -1 | cut -c1-60; }
echo "mosquitto: $(st mosquitto)" > "$D/status-before.txt"
echo "z2m: $(st z2m)" >> "$D/status-before.txt"
echo "ha: $(st ha)" >> "$D/status-before.txt"
echo "keeper: $(st keeper)" >> "$D/status-before.txt"
# evidence snapshot BEFORE any recovery: service logs (svlogd) + z2m app log
for s in mosquitto z2m; do
  [ -f "$LOGDIR/sv/$s/current" ] && tail -c 4000 "$LOGDIR/sv/$s/current" > "$D/$s-svlog-tail.txt"
done
ZL=$(ls -t "$PREFIX/var/lib/proot-distro/containers/debian/rootfs/opt/z2m/data/log/"*/log.txt 2>/dev/null | head -1)
[ -n "$ZL" ] && tail -40 "$ZL" > "$D/z2m-app-log-tail.txt"
BK="$PREFIX/var/lib/proot-distro/containers/debian/rootfs/opt/ha-backups/20261220"
[ -f "$BK/BACKUP-STATUS.txt" ] && BKST=$(head -c 30 "$BK/BACKUP-STATUS.txt") || BKST="ABSENT"

MBEFORE=$(sv status "$SVDIR/mosquitto" 2>/dev/null | grep -c '^run:')
ZBEFORE=$(sv status "$SVDIR/z2m" 2>/dev/null | grep -c '^run:')

ACT=""
if [ "$MBEFORE" != "1" ]; then sv up "$SVDIR/mosquitto" 2>/dev/null || sv restart "$SVDIR/mosquitto" 2>/dev/null; ACT="${ACT}mqtt-up "; sleep 5; fi
# broker port check from native termux (mosquitto binds guest loopback via proot - same net namespace)
if ! (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null; then sv restart "$SVDIR/mosquitto" 2>/dev/null; ACT="${ACT}mqtt-restart "; sleep 5; fi
sv restart "$SVDIR/z2m" 2>/dev/null; ACT="${ACT}z2m-restart "
sleep 45
ZL2=$(ls -t "$PREFIX/var/lib/proot-distro/containers/debian/rootfs/opt/z2m/data/log/"*/log.txt 2>/dev/null | head -1)
KEY=$(tail -30 "$ZL2" 2>/dev/null | grep -iE 'mqtt.*(connect|online)|bridge.*online|connected to mqtt' | tail -1 | cut -c1-70)
[ -n "$KEY" ] || KEY=$(tail -3 "$ZL2" 2>/dev/null | tail -1 | cut -c1-70)
MAFTER=$(sv status "$SVDIR/mosquitto" 2>/dev/null | grep -c '^run:')
ZAFTER=$(sv status "$SVDIR/z2m" 2>/dev/null | grep -c '^run:')

SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-007-z2mfix.sh" 2>/dev/null | cut -d' ' -f1)
puller_report "007-z2mfix" "mqtt run $MBEFORE->$MAFTER, z2m run $ZBEFORE->$ZAFTER; did: $ACT; z2m: $KEY; bkstatus=$BKST" "${SELF_SHA:-self}"
echo "package 007 done"
