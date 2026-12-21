#!/data/data/com.termux/files/usr/bin/bash
# Package 010 - broker hand-back: mosquitto has run as a detached manual
# process since pkg-008 (21 Dec 06:19). Return it to runit supervision and
# prove it: kill the manual (listening) process, sv up under runsv, then a
# full sv restart survival test. If runsv still will not hold the broker,
# fall back to the manual start so the house stays lit, and say so.
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
SVC="$SVDIR/mosquitto"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-010-mqtthandback.sh" 2>/dev/null | cut -d' ' -f1)
port() { (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null && echo up || echo down; }
svpid() { sv status "$SVC" 2>/dev/null | sed -n 's/^run: .*pid \([0-9]*\).*/\1/p'; }
listener_pid() {
  # pid holding the 1883 listen socket, via /proc/net/tcp inode -> fd scan
  local ino
  ino=$(awk 'NR>1 {split($2,a,":"); if (strtonum("0x" a[2])==1883 && $4=="0A") print $10}' /proc/net/tcp 2>/dev/null | head -1)
  [ -n "$ino" ] || { echo ""; return; }
  for p in /proc/[0-9]*; do
    if ls -l "$p/fd" 2>/dev/null | grep -q "socket:\[$ino\]"; then basename "$p"; return; fi
  done
  echo ""
}

MANPID=$(listener_pid)
sv down "$SVC" 2>/dev/null; sleep 3
if [ -n "$MANPID" ]; then kill -TERM "$MANPID" 2>/dev/null; fi
for i in $(seq 1 10); do [ "$(port)" = "down" ] && break; sleep 2; done
FREED=$(port)
sv up "$SVC" 2>/dev/null
for i in $(seq 1 10); do [ "$(port)" = "up" ] && break; sleep 2; done
PID1=$(svpid); PORT1=$(port)
# survival proof: a full supervisor restart
sv restart "$SVC" 2>/dev/null
for i in $(seq 1 12); do [ "$(port)" = "up" ] && break; sleep 2; done
PID2=$(svpid); PORT2=$(port)

if [ "$PORT2" = "up" ] && [ -n "$PID2" ]; then
  puller_report "010-handback" "OK: manual pid $MANPID killed (port freed=$FREED); runsv pid $PID1 -> restart -> pid $PID2, port up. Broker is supervised again." "$SELF_SHA"
else
  # fall back: keep the house lit the 008 way, and say so plainly
  CMD=$(grep -E 'mosquitto' "$SVC/run" | grep -v '^#' | tail -1 | sed 's/^exec //')
  setsid bash -c "$CMD" > "$HOME/puller/mqtt-manual.log" 2>&1 < /dev/null &
  sleep 5
  puller_report "010-handback" "FAILED: runsv would not hold the broker (pid1=$PID1 port=$PORT2). Manual start restored, port=$(port). House lit, hand-back still owed." "$SELF_SHA"
fi
echo "package 010 done"
