#!/data/data/com.termux/files/usr/bin/bash
# Package 012 - runsv/supervise repair for the mosquitto service.
# Evidence (main chat phone-side diag + pkg-010): run script is correct, no
# down file, finish script is a one-line echo, but supervise/stat has read
# "finish" since 22:52 - runsv is wedged in its finish phase. Working
# hypothesis the package tests as it goes: the service's log pipe is
# blocked (svlogd gone), so any supervised write - the finish echo, and
# mosquitto's own startup logging - blocks forever, while a detached
# broker writing to a file works fine. Heal the log side first, then the
# stuck runsv, then prove supervised ownership + a restart, with the
# detached-manual fallback keeping the house lit on any failure.
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
SVC="$SVDIR/mosquitto"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
DIAG="$ROOTFS/opt/haconfig/www/ranr-diag-mqtt.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-012-runsvfix.sh" 2>/dev/null | cut -d' ' -f1)
LOG="$HOME/puller/diag-20261221/repair-012.log"
mkdir -p "$HOME/puller/diag-20261221"
note() { echo "$(date +%T) $*" >> "$LOG"; }
port() { (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null && echo up || echo down; }
stat_of() { cat "$1/supervise/stat" 2>/dev/null || echo "?"; }
find_runsv() { # $1 = service name; prints pid whose cmdline is runsv for it
  for p in /proc/[0-9]*; do
    [ -r "$p/cmdline" ] || continue
    if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q "runsv.*\b$1\b"; then basename "$p"; return; fi
  done
  echo ""
}
listener_pid() {
  local ino
  ino=$(awk 'NR>1 {split($2,a,":"); if (strtonum("0x" a[2])==1883 && $4=="0A") print $10}' /proc/net/tcp 2>/dev/null | head -1)
  [ -n "$ino" ] || { echo ""; return; }
  for p in /proc/[0-9]*; do
    if ls -l "$p/fd" 2>/dev/null | grep -q "socket:\[$ino\]"; then basename "$p"; return; fi
  done
  echo ""
}
ppid_of() { awk '{print $4}' "/proc/$1/stat" 2>/dev/null; }
has_svlogd() { # any svlogd process tied to the mosquitto log dir
  for p in /proc/[0-9]*; do
    [ -r "$p/cmdline" ] || continue
    if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q "svlogd.*mosquitto"; then echo 1; return; fi
  done
  echo 0
}

# ---------- capture ----------
{
  echo "=== 012 capture $(date)"
  echo "sv status: $(sv status "$SVC" 2>&1 | head -1)"
  echo "stat: $(stat_of "$SVC")  log stat: $(stat_of "$SVC/log")"
  echo "runsv pid: $(find_runsv mosquitto)  svlogd: $(has_svlogd)"
  echo "listener: $(listener_pid) ppid: $(ppid_of "$(listener_pid)")"
  echo "run script:"; cat "$SVC/run" 2>&1
  echo "finish script:"; cat "$SVC/finish" 2>&1
  echo "svlog tail:"; tail -c 1500 "$LOGDIR/sv/mosquitto/current" 2>&1
} > "$DIAG" 2>&1
chmod 644 "$DIAG" 2>/dev/null
R0=$(find_runsv mosquitto); ST0=$(stat_of "$SVC"); LG0=$(stat_of "$SVC/log"); SL0=$(has_svlogd)
note "capture runsv=$R0 stat=$ST0 logstat=$LG0 svlogd=$SL0 listener=$(listener_pid)"

# ---------- heal the log side if the logger is gone ----------
if [ "$SL0" != "1" ]; then
  note "healing log side"
  sv exit "$SVC/log" 2>/dev/null; sleep 6
  if [ "$(has_svlogd)" != "1" ]; then
    LR=$(find_runsv log)
    [ -n "$LR" ] && kill -TERM "$LR" 2>/dev/null
    sleep 6
  fi
  note "log side after: svlogd=$(has_svlogd) logstat=$(stat_of "$SVC/log")"
fi

# ---------- free the port (kill the detached broker) ----------
MANPID=$(listener_pid)
[ -n "$MANPID" ] && kill -TERM "$MANPID" 2>/dev/null
for i in $(seq 1 8); do [ "$(port)" = "down" ] && break; sleep 2; done
note "port after manual kill: $(port)"

# ---------- heal runsv ----------
if [ "$(stat_of "$SVC")" != "run" ] || [ -z "$(find_runsv mosquitto)" ]; then
  sv exit mosquitto 2>/dev/null; sleep 8
  R1=$(find_runsv mosquitto)
  if [ "$R1" = "$R0" ] && [ -n "$R1" ]; then
    note "sv exit did not move runsv $R1 - TERM"
    kill -TERM "$R1" 2>/dev/null; sleep 5
    [ -d "/proc/$R1" ] && kill -KILL "$R1" 2>/dev/null
    sleep 2
  fi
fi
# wait for a healthy runsv + its own mosquitto on the port
OK=0
for i in $(seq 1 15); do
  RN=$(find_runsv mosquitto); LP=$(listener_pid)
  if [ "$(port)" = "up" ] && [ -n "$RN" ] && [ -n "$LP" ] && [ "$(ppid_of "$LP")" = "$RN" ]; then OK=1; break; fi
  sleep 3
done
note "supervised check ok=$OK runsv=$RN listener=$LP ppid=$(ppid_of "$LP" 2>/dev/null)"

# ---------- survival test ----------
SURV=""
if [ "$OK" = "1" ]; then
  sv restart mosquitto 2>/dev/null
  for i in $(seq 1 15); do
    LP2=$(listener_pid); RN2=$(find_runsv mosquitto)
    if [ "$(port)" = "up" ] && [ -n "$LP2" ] && [ "$LP2" != "$LP" ] && [ "$(ppid_of "$LP2")" = "$RN2" ]; then SURV="survived pid $LP->$LP2"; break; fi
    sleep 3
  done
  [ -n "$SURV" ] || SURV="restart-unproven"
fi

if [ "$OK" = "1" ] && [ "${SURV#survived}" != "$SURV" ]; then
  puller_report "012-runsvfix" "OK: runsv $R0->$RN (stat $ST0->run, svlogd $SL0->$(has_svlogd)); broker supervised, $SURV. Hand-back complete." "$SELF_SHA"
else
  CMD=$(grep -E 'mosquitto' "$SVC/run" | grep -v '^#' | tail -1 | sed 's/^exec //')
  setsid bash -c "$CMD" > "$HOME/puller/mqtt-manual.log" 2>&1 < /dev/null &
  sleep 5
  puller_report "012-runsvfix" "FAILED: runsv=$R0->$RN stat=$ST0->$(stat_of "$SVC") svlogd=$SL0 surv=[$SURV]. Manual broker restored port=$(port). Full log /local/ranr-diag-mqtt.txt" "$SELF_SHA"
fi
note "done ok=$OK surv=$SURV"
echo "package 012 done"
