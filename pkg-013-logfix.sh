#!/data/data/com.termux/files/usr/bin/bash
# Package 013 - repair the mosquitto LOG service, then run the CORRECTED
# supervision proof. Facts in hand (pkg-012 capture 08:48 + main chat /proc
# read 09:00): broker pid 21923 IS supervised (runsv 17039) since the 03:09
# respawn; the only fault is the log service: "down: log: 0s, normally up,
# want up", svlogd absent, svlog current stale since 19 Dec 03:23. The
# broker logs to its own file per its config, so this is runit health, not
# broker logging. NOTE: no gawk strtonum anywhere - the phone awk lacks
# it, which silently emptied pkg-010/012's listener reads. Port match is
# by hex string (:075B = 1883).
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
SVC="$SVDIR/mosquitto"
LOGDIR_M="$LOGDIR/sv/mosquitto"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
DIAG="$ROOTFS/opt/haconfig/www/ranr-diag-mqtt.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-013-logfix.sh" 2>/dev/null | cut -d' ' -f1)
port() { (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null && echo up || echo down; }
stat_of() { cat "$1/supervise/stat" 2>/dev/null || echo "?"; }
cmdline() { tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null; }
find_broker() { # mosquitto binary process pid
  for p in /proc/[0-9]*; do
    case "$(cmdline "${p#/proc/}")" in *mosquitto\ -c*) basename "$p"; return;; esac
  done
  echo ""
}
find_svlogd() {
  for p in /proc/[0-9]*; do
    case "$(cmdline "${p#/proc/}")" in *svlogd*mosquitto*) basename "$p"; return;; esac
  done
  echo ""
}
find_log_runsv() { # runsv whose cwd is the mosquitto service dir and is not the main runsv
  local main_rv="$1"
  for p in /proc/[0-9]*; do
    local pid="${p#/proc/}"
    [ "$pid" = "$main_rv" ] && continue
    case "$(cmdline "$pid")" in *runsv*log*)
      if [ "$(readlink "$p/cwd" 2>/dev/null)" = "$SVC" ]; then echo "$pid"; return; fi;;
    esac
  done
  echo ""
}
ppid_of() { sed -n 's/^PPid:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null; }

# ---------- capture ----------
{
  echo "=== 013 capture $(date)"
  echo "sv status: $(sv status "$SVC" 2>&1 | head -1)"
  echo "log/run:"; cat "$SVC/log/run" 2>&1
  echo "log dir listing:"; ls -la "$SVC/log" 2>&1 | head -12
  echo "sv log dir listing:"; ls -la "$LOGDIR_M" 2>&1 | head -12
  echo "log config (if any):"; cat "$LOGDIR_M/config" 2>&1 | head -10
} >> "$DIAG" 2>&1
chmod 644 "$DIAG" 2>/dev/null

# ---------- foreground test of log/run (says why it dies) ----------
FGTEST=$( (echo "ranr-logfix-test $(date +%T)" | timeout 4 sh "$SVC/log/run") 2>&1 | head -3 | tr '\n' ' ' | cut -c1-110 )
[ -n "$FGTEST" ] || FGTEST="no-error-output"

# ---------- repair attempts, verify after each ----------
sv restart mosquitto/log 2>/dev/null; sleep 5
SL=$(find_svlogd)
if [ -z "$SL" ]; then
  MAIN_RV=$(for p in /proc/[0-9]*; do case "$(cmdline "${p#/proc/}")" in *runsv*mosquitto*) basename "$p"; break;; esac; done)
  LR=$(find_log_runsv "$MAIN_RV")
  if [ -n "$LR" ]; then kill -TERM "$LR" 2>/dev/null; sleep 6; SL=$(find_svlogd); fi
fi
if [ -z "$SL" ]; then sv up mosquitto/log 2>/dev/null; sleep 5; SL=$(find_svlogd); fi
LOGSTAT=$(stat_of "$SVC/log")

# ---------- corrected supervision proof ----------
B1=$(find_broker); BP1=$(ppid_of "$B1")
sv restart mosquitto 2>/dev/null
B2=""; for i in $(seq 1 12); do
  B2=$(find_broker)
  [ "$(port)" = "up" ] && [ -n "$B2" ] && [ "$B2" != "$B1" ] && break
  sleep 3
done
BP2=$(ppid_of "$B2")
if [ -n "$SL" ] && [ -n "$B2" ] && [ "$B2" != "$B1" ] && [ "$BP2" = "$BP1" ] && [ "$(port)" = "up" ]; then
  puller_report "013-logfix" "OK: svlogd up pid $SL (log stat $LOGSTAT); fg=[$FGTEST]; proof: broker child $B1->$B2 under same runsv $BP1, port up. Supervision fully proven." "$SELF_SHA"
elif [ -n "$SL" ]; then
  puller_report "013-logfix" "PARTIAL: svlogd up pid $SL (log stat $LOGSTAT) but proof incomplete: broker $B1->$B2 ppid $BP1->$BP2 port=$(port). fg=[$FGTEST]" "$SELF_SHA"
else
  puller_report "013-logfix" "FAILED: logger still down (log stat $LOGSTAT). fg test said: [$FGTEST]. Broker untouched this run except proof restart: $B1->$B2 port=$(port). See /local/ranr-diag-mqtt.txt" "$SELF_SHA"
fi
echo "package 013 done"
