#!/data/data/com.termux/files/usr/bin/bash
# Package 009 - the 18 Dec wedged-coordinator sequence, phone side.
# Phase 1: pause the keeper (sv down), stop Z2M, report READY.
# Phase 2: watch for the coordinator's power cycle at the NETWORK layer
# only (ICMP ping to 192.168.86.38 - never a socket connection to the
# serial port; Z2M must be the first and only serial client).
# Phase 3: ~10 s after the radio returns, start Z2M, verify from its log,
# restart the keeper, report what the log proves (coordinator vs MQTT).
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-009-radioseq.sh" 2>/dev/null | cut -d' ' -f1)
RADIO=192.168.86.38

sv down "$SVDIR/keeper" 2>/dev/null
for i in $(seq 1 15); do sv status "$SVDIR/keeper" 2>/dev/null | grep -q '^down:' && break; sleep 5; done
KSTAT=$(sv status "$SVDIR/keeper" 2>/dev/null | grep -c '^down:')
sv down "$SVDIR/z2m" 2>/dev/null
for i in $(seq 1 12); do sv status "$SVDIR/z2m" 2>/dev/null | grep -q '^down:' && break; sleep 5; done
ZSTAT=$(sv status "$SVDIR/z2m" 2>/dev/null | grep -c '^down:')

if [ "$KSTAT" != "1" ] || [ "$ZSTAT" != "1" ]; then
  puller_report "009-radioseq" "NOT-READY keeper-down=$KSTAT z2m-down=$ZSTAT - sequence not armed" "${SELF_SHA:-self}"
  exit 0
fi
puller_report "009-radioseq" "READY: z2m stopped, keeper paused. Power-cycle the SLZB now (USB-C out 10 s)." "${SELF_SHA:-self}"

# wait for the cycle: ping present -> absent -> present again (25 min max)
SEEN_UP=0; SEEN_DOWN=0; BACK=0
for i in $(seq 1 300); do
  if ping -c 1 -W 2 $RADIO >/dev/null 2>&1; then
    [ "$SEEN_DOWN" = "1" ] && { BACK=1; break; }
    SEEN_UP=1
  else
    [ "$SEEN_UP" = "1" ] && SEEN_DOWN=1
  fi
  sleep 5
done
if [ "$BACK" != "1" ]; then
  sv up "$SVDIR/keeper" 2>/dev/null
  puller_report "009-radioseq" "No power cycle seen in 25 min - keeper resumed (it will restart z2m by policy). Radio sequence stood down." "${SELF_SHA:-self}"
  exit 0
fi
sleep 10
sv up "$SVDIR/z2m" 2>/dev/null
sleep 60
ZL=$(ls -t "$PREFIX/var/lib/proot-distro/containers/debian/rootfs/opt/z2m/data/log/"*/log.txt 2>/dev/null | head -1)
TAILX=$(tail -40 "$ZL" 2>/dev/null)
if echo "$TAILX" | grep -qiE 'connected to mqtt|mqtt.*online|publish.*bridge/state'; then VERD="z2m+coordinator+mqtt UP"
elif echo "$TAILX" | grep -qiE 'zh:controller|adapter.*(connected|opened)|serial.*open'; then VERD="coordinator answering, MQTT still failing"
elif echo "$TAILX" | grep -qiE 'mqtt.*(error|disconnect|not connected)'; then VERD="MQTT failing (coordinator state unclear)"
else VERD="no clear z2m signal yet"; fi
LAST=$(echo "$TAILX" | tail -1 | cut -c1-60)
sv up "$SVDIR/keeper" 2>/dev/null
puller_report "009-radioseq" "Cycle done, z2m started first-client. $VERD. last: $LAST" "${SELF_SHA:-self}"
echo "package 009 done"
