#!/data/data/com.termux/files/usr/bin/bash
# Package 014 - THE root-cause fix, in the main chat's order (22 Dec).
# Cause (verified by main chat's file reads): mosquitto/log/run execs
# termux-services' svlogger, which does mkdir -p "$LOGDIR/sv/mosquitto"
# then exec svlogd there. 00-supervisor.sh never exports LOGDIR (the F2
# fault), so under runsv the logger dies instantly on mkdir "/sv/...".
# No logger -> the finish script's echo blocks on the unread pipe ->
# runsv wedges in "finish" -> the broker can never respawn supervised.
# That loop is 008/010/012/013. Fix order: patch log/run (LOGDIR default,
# main chat's staged content verbatim) -> logger verified up -> ONLY THEN
# kill the detached broker -> unstick runsv if still wedged -> proof by
# Duet's rule: broker CHILD pid changes across sv restart, parent = the
# runsv pid throughout; runsv's own pid is never the test.
export SVDIR=$PREFIX/var/service
. "$HOME/puller/report.sh"
SVC="$SVDIR/mosquitto"
LOGD="$PREFIX/var/log/sv/mosquitto"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
DIAG="$ROOTFS/opt/haconfig/www/ranr-diag-mqtt.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-014-logdirfix.sh" 2>/dev/null | cut -d' ' -f1)
: > "$DIAG"
step() { echo "$(date +%T) $*" >> "$DIAG"; }
port() { (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null && echo up || echo down; }
cmdline() { tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null; }
ppid_of() { sed -n 's/^PPid:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null; }
find_runsv() { for p in /proc/[0-9]*; do local pid="${p#/proc/}";
  case "$(cmdline "$pid")" in *runsv*mosquitto*) echo "$pid"; return;; esac; done; echo ""; }
find_broker() { for p in /proc/[0-9]*; do local pid="${p#/proc/}";
  case "$(cmdline "$pid")" in *mosquitto\ -c*) echo "$pid"; return;; esac; done; echo ""; }
find_svlogd() { for p in /proc/[0-9]*; do local pid="${p#/proc/}";
  case "$(cmdline "$pid")" in *svlogd*) echo "$pid"; return;; esac; done; echo ""; }

RV0=$(find_runsv); BK0=$(find_broker)
step "start: runsv=$RV0 broker=$BK0 broker-ppid=$(ppid_of "$BK0") stat=$(cat "$SVC/supervise/stat" 2>/dev/null)"

# ---- step 1: patch log/run (backup first; skip if already patched) ----
if grep -q 'Patched 22 Dec 2026' "$SVC/log/run" 2>/dev/null; then
  step "log/run already patched - skipped"
else
  cp "$SVC/log/run" "$SVC/log/run.bak-20261222" || { step "BACKUP FAILED - aborting"; puller_report "014-logdirfix" "ABORTED: could not back up log/run. Nothing changed." "$SELF_SHA"; exit 0; }
  cat > "$SVC/log/run" <<'P014EOF'
#!/data/data/com.termux/files/usr/bin/sh
# Patched 22 Dec 2026 (main chat, Raef's three-way fix order): svlogger needs
# LOGDIR in its environment; the supervisor script does not export it, so the
# logger died instantly and runsv wedged in finish on a blocked log pipe.
# Default LOGDIR here until F2 lands the export in the supervisor script.
LOGDIR=${LOGDIR:-/data/data/com.termux/files/usr/var/log}
export LOGDIR
svlogger="/data/data/com.termux/files/usr/share/termux-services/svlogger"
exec "${svlogger}" "$@"
P014EOF
  chmod 700 "$SVC/log/run"
  step "log/run patched, backup at log/run.bak-20261222"
fi

# ---- step 2: restart the log service only; verify svlogd ----
sv restart "$SVC/log" 2>/dev/null
for i in $(seq 1 5); do [ -n "$(find_svlogd)" ] && break; sleep 2; done
SL=$(find_svlogd)
step "after sv restart log: svlogd=$SL logstat=$(cat "$SVC/log/supervise/stat" 2>/dev/null) logdir=$([ -d "$LOGD" ] && echo exists || echo MISSING)"

# ---- if the logger is still down: unstick runsv, then re-verify ----
if [ -z "$SL" ]; then
  FGERR=$(env -i PATH="$PREFIX/bin:/system/bin" timeout 4 sh "$SVC/log/run" </dev/null 2>&1 | head -3 | tr '\n' ' ' | cut -c1-120)
  step "fg test of patched log/run (clean env): [$FGERR]"
  sv exit mosquitto 2>/dev/null; sleep 8
  RV1=$(find_runsv)
  if [ "$RV1" = "$RV0" ] && [ -n "$RV1" ]; then
    kill -TERM "$RV1" 2>/dev/null; sleep 6
  fi
  for i in $(seq 1 6); do [ -n "$(find_svlogd)" ] && break; sleep 2; done
  SL=$(find_svlogd)
  step "after runsv unstick: runsv $(find_runsv) svlogd=$SL logstat=$(cat "$SVC/log/supervise/stat" 2>/dev/null)"
fi

# ---- STOP RULE: logger must be verified before the broker is touched ----
if [ -z "$SL" ]; then
  FGERR2=$(env -i PATH="$PREFIX/bin:/system/bin" timeout 4 sh "$SVC/log/run" </dev/null 2>&1 | head -3 | tr '\n' ' ' | cut -c1-120)
  step "STOP: logger never verified. fg stderr: [$FGERR2]"
  puller_report "014-logdirfix" "STOPPED at step 2: logger would not stay up; broker NOT touched (detached pid $BK0 still serving). fg stderr: [$FGERR2]. Full steps /local/ranr-diag-mqtt.txt" "$SELF_SHA"
  exit 0
fi

# ---- step 3: kill the detached broker (parent 1), re-read first ----
BK=$(find_broker); BPP=$(ppid_of "$BK")
if [ "$BPP" = "1" ] && [ -n "$BK" ]; then kill -TERM "$BK" 2>/dev/null; step "killed detached broker $BK"; else step "broker $BK ppid=$BPP - not detached, no kill"; fi
for i in $(seq 1 8); do [ "$(port)" = "down" ] && break; sleep 2; done

# ---- step 4: ensure runsv is fresh/healthy (unstick if still finish) ----
RV=$(find_runsv)
if [ "$(cat "$SVC/supervise/stat" 2>/dev/null)" = "finish" ]; then
  sv exit mosquitto 2>/dev/null; sleep 8
  RVN=$(find_runsv)
  if [ "$RVN" = "$RV" ] && [ -n "$RV" ]; then kill -TERM "$RV" 2>/dev/null; sleep 6; fi
fi

# ---- step 5: the correct proof ----
OK=0; B1=""; RVF=""
for i in $(seq 1 15); do
  RVF=$(find_runsv); B1=$(find_broker)
  if [ "$(port)" = "up" ] && [ -n "$B1" ] && [ "$(ppid_of "$B1")" = "$RVF" ]; then OK=1; break; fi
  sleep 3
done
step "supervised broker check: ok=$OK broker=$B1 ppid=$(ppid_of "$B1") runsv=$RVF port=$(port)"
PROOF=""
if [ "$OK" = "1" ]; then
  sv restart mosquitto 2>/dev/null
  for i in $(seq 1 15); do
    B2=$(find_broker)
    if [ "$(port)" = "up" ] && [ -n "$B2" ] && [ "$B2" != "$B1" ] && [ "$(ppid_of "$B2")" = "$RVF" ]; then PROOF="restart proof: child $B1->$B2, parent runsv $RVF, port up"; break; fi
    sleep 3
  done
  [ -n "$PROOF" ] || PROOF="restart proof INCOMPLETE (broker=$B2 ppid=$(ppid_of "$B2"))"
fi
step "final: svlogd=$SL logstat=$(cat "$SVC/log/supervise/stat" 2>/dev/null) stat=$(cat "$SVC/supervise/stat" 2>/dev/null) $PROOF"
if [ "$OK" = "1" ] && [ "${PROOF#restart proof:}" != "$PROOF" ]; then
  puller_report "014-logdirfix" "OK: LOGDIR patched into log/run; svlogd up pid $SL; broker supervised (child $B1, parent runsv $RVF); $PROOF. Hand-back COMPLETE." "$SELF_SHA"
else
  puller_report "014-logdirfix" "PARTIAL/FAILED: svlogd=$SL broker=$B1 ppid=$(ppid_of "$B1") runsv=$RVF port=$(port) proof=[$PROOF]. Steps: /local/ranr-diag-mqtt.txt" "$SELF_SHA"
fi
echo "package 014 done"
