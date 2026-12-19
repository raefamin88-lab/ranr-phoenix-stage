#!/data/data/com.termux/files/usr/bin/bash
# f1-proof.sh - proof battery for Phoenix fix F1 (kill -9 rung), Z2M side.
# Run on the phone, in Termux, AFTER install-f1.py:   bash f1-proof.sh
#
# Phase A  clean stop    : sv down z2m -> the guest pid must be GONE within grace+margin
# Phase B  orphan guard  : kill -9 the guest's tracer only -> the guard must clear the stray
#                          and runsv must start exactly ONE new guest
# Phase C  restore       : z2m verified running again, closing chain printed
#
# Evidence rule (check-10 item 4): pid absence + ppid chain. A port check alone is never
# evidence; the port is used only to know when Z2M is ready.
#
# SAFETY - the service is restored to running on EVERY exit path:
#   * all output goes straight to $EVID/proof.log (no pipe, no tee in the script's path); the
#     terminal only sees a read-only mirror (tail), so a dropped session cannot make the script
#     die on a write;
#   * SIGPIPE is ignored; HUP, INT and TERM are trapped -> exit -> EXIT trap -> restore;
#   * the restore ignores every further signal while it runs;
#   * the park file this script creates carries a marker, so a LATER run (or --restore) can
#     tell a stranded park from an operator's and clear it.
# Only an uncatchable kill (SIGKILL, power loss) can still strand it; then run:
#     bash f1-proof.sh --restore
#
# Usage:   bash f1-proof.sh            full battery
#          bash f1-proof.sh --restore  recovery only: clear OUR park file, sv up, wait until verified.
#                                      If a down file is there that this script did NOT create (no marker),
#                                      the service is parked by an operator: nothing is started or killed,
#                                      exit 4.
# Needs: the F1 patch installed, and the running Z2M started AFTER the patch (a run script
# started before the patch still has the old trap). If it is stale the script stops with
# instructions; it will not restart Z2M for you.
#
# Exit codes: 0 all phases PASS (or --restore done) | 1 a phase FAILED (or --restore incomplete)
#             2 preconditions not met (nothing changed)
#             4 a down file this script did not create exists: parked by an operator, NOT touched
#             3 no FAIL, but a phase was INCONCLUSIVE (e.g. the orphan never formed)
#             129/130/143 interrupted (HUP/INT/TERM) - service restored, battery incomplete
#
# Env overrides (defaults are the phone's real values; the overrides exist for rig testing):
#   F1P_SVDIR F1P_SVC F1P_PATTERN F1P_PORT F1P_LOG F1P_A_MAX F1P_B_MAX F1P_START_MAX F1P_EVID

PREFIX=${PREFIX:-/data/data/com.termux/files/usr}
SVDIR=${F1P_SVDIR:-$PREFIX/var/service}
SVC=${F1P_SVC:-z2m}
PATTERN=${F1P_PATTERN:-^node index.js\$}
PORT=${F1P_PORT:-8099}
LOGCUR=${F1P_LOG:-${LOGDIR:-$PREFIX/var/log}/sv/$SVC/current}
SVPATH=$SVDIR/$SVC
# TERM grace as installed (F1_GRACE_S in the run file; z2m = 30)
GRACE=$(sed -n 's/^[ \t]*F1_GRACE_S=\([0-9][0-9]*\).*$/\1/p' "$SVPATH/run" 2>/dev/null | head -n 1)
GRACE=${GRACE:-30}
A_MAX=${F1P_A_MAX:-$(( GRACE + 15 ))}              # grace + 15 s margin (the -9 rung is at GRACE, reaped within ~10 s)
B_MAX=${F1P_B_MAX:-$(( GRACE + 10 + 30 + 60 ))}    # TERM grace + -9 wait + port wait + restart/margin
START_MAX=${F1P_START_MAX:-150}                    # Z2M cold start to guest + port
EVID=${F1P_EVID:-$HOME/f1proof/$(date +%Y%m%d-%H%M%S)}
LOG=$EVID/proof.log
PARK_MARK="f1-proof park file"
SETTLE_MAX=${F1P_SETTLE_MAX:-60}   # restore: how long to wait for a stop in flight before the -9 fallback

MODE=full
case "${1:-}" in
  --restore) MODE=restore ;;
  "") ;;
  *) echo "usage: bash f1-proof.sh [--restore]"; exit 2 ;;
esac

# --- logging: straight to the file; the terminal gets a mirror that nothing depends on -------
trap '' PIPE
mkdir -p "$EVID" 2>/dev/null; : >> "$LOG"
MIRROR=""
if tail --help 2>&1 | grep -q -- '--pid'; then
  ( trap '' PIPE; exec tail --pid=$$ -n +1 -f "$LOG" ) 2>/dev/null &
  MIRROR=$!
else
  ( trap '' PIPE; exec tail -n +1 -f "$LOG" ) 2>/dev/null &
  MIRROR=$!
fi
exec >> "$LOG" 2>&1

RES_A=NOTRUN; RES_B=NOTRUN; RES_C=NOTRUN
CREATED_DOWN=0
RESTORED=0
RUNNING_CLEANUP=0

now()  { date '+%F %T'; }
say()  { echo "[$(now)] $*"; }
hr()   { echo "------------------------------------------------------------"; }

guests()  { pgrep -f "$PATTERN" 2>/dev/null; }
nguests() { guests | wc -l | tr -d ' '; }
pstate()    { sed 's/^.*) \([A-Za-z]\) .*$/\1/' "/proc/$1/stat" 2>/dev/null; }
# alive = exists and is not a zombie (an orphan killed under a slow-reaping init is a zombie for a moment)
pid_alive() { local st; st=$(pstate "$1"); [ -n "$st" ] && [ "$st" != Z ] && [ "$st" != X ]; }
ppid_of() { sed 's/^.*) [A-Za-z] \([0-9][0-9]*\) .*$/\1/' "/proc/$1/stat" 2>/dev/null; }
cmd_of()  { tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | cut -c1-110; }
tcp_ok()  { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
svstat()  { sv status "$SVPATH" 2>&1; }
svrunning() { svstat | grep -q '^run:'; }
# settled = running AND not mid-stop (runsv prints "want down" / "got TERM" while a stop is in flight)
svsettled() { local x; x=$(svstat | head -n 1); case "$x" in run:*) ;; *) return 1;; esac; case "$x" in *"want down"*|*"got "*|*paused*) return 1;; esac; return 0; }
svdown()    { svstat | grep -q '^down:'; }

proc_start_epoch() {
  local st clk bt
  st=$(sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}')
  clk=$(getconf CLK_TCK 2>/dev/null || echo 100)
  bt=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null)
  [ -n "$st" ] && [ -n "$bt" ] && echo $(( bt + st / clk ))
}

chain() {   # print pid -> ppid chain upward
  local p=$1 n=0
  while [ -n "$p" ] && [ "$p" -ge 1 ] 2>/dev/null && [ $n -lt 12 ] && [ -d "/proc/$p" ]; do
    echo "    pid=$p ppid=$(ppid_of "$p") cmd=$(cmd_of "$p")"
    [ "$p" = 1 ] && break
    p=$(ppid_of "$p"); n=$((n+1))
  done
}

find_runscript() {   # the run script = the ancestor of $1 whose parent is "runsv $SVC"
  local p=$1 n=0 pp
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ $n -lt 12 ]; do
    pp=$(ppid_of "$p")
    case "$(cmd_of "$pp")" in "runsv $SVC "*|*"/runsv $SVC "*) echo "$p"; return 0;; esac
    p=$pp; n=$((n+1))
  done
  return 1
}

log_mark() { [ -f "$LOGCUR" ] && wc -l < "$LOGCUR" | tr -d ' ' || echo 0; }
log_since() {  # $1 = mark
  [ -f "$LOGCUR" ] || { echo "(no service log at $LOGCUR)"; return; }
  local total; total=$(wc -l < "$LOGCUR" | tr -d ' ')
  if [ "$total" -lt "$1" ]; then echo "(log rotated; showing last 400 lines)"; tail -n 400 "$LOGCUR"
  else tail -n +$(( $1 + 1 )) "$LOGCUR"; fi
}

wait_ready() {   # settled + exactly one guest, ATTACHED to this service's run script/runsv, + port answering, within $1 s
  local t=0 g           # (an orphan reparented to init is never "ready": it is about to be cleared by the guard)
  while [ $t -lt "$1" ]; do
    if svsettled && [ "$(nguests)" = 1 ]; then
      g=$(guests)
      if [ -n "$g" ] && find_runscript "$g" >/dev/null && tcp_ok "$PORT"; then return 0; fi
    fi
    sleep 2; t=$((t+2))
  done
  return 1
}

# ---------------------------------------------------------------- restore
clear_own_park() {
  [ -e "$SVPATH/down" ] || return 0
  if grep -q "^$PARK_MARK" "$SVPATH/down" 2>/dev/null; then
    rm -f "$SVPATH/down"; CREATED_DOWN=0; say "removed the park file this script created"
  else
    say "NOTE: $SVPATH/down exists but is not ours (no marker) - left in place"
  fi
}
RESTORE_OK=n/a
restore() {
  trap '' INT TERM HUP                      # nothing interrupts a restore
  [ "$RUNNING_CLEANUP" = 1 ] && return 0
  RUNNING_CLEANUP=1
  hr; say "RESTORE: return $SVC to a running state"
  clear_own_park
  if [ -e "$SVPATH/down" ]; then
    # Still there after clearing OUR marker file => it is not ours: the service is parked by an operator.
    RESTORE_OK=PARKED
    say "NOT RESTORING: $SVPATH/down exists and this script did not create it (no marker) - the service appears PARKED BY AN OPERATOR."
    say "Nothing was started, stopped or killed. If it is a leftover of the revision-1 script, remove the file by hand and re-run --restore."
    return 0
  fi
  if ! svrunning && [ "$(nguests)" -ge 1 ]; then
    # Service is wanted down/hung but a guest is alive. We only get here after a failed stop;
    # the TERM grace is long over, so (as in the 19 Dec manual recovery) -9 loses nothing.
    say "service not running but guest(s) $(guests | tr '\n' ' ') alive - waiting 20 s, then kill -9 (manual-recovery rung)"
    local t=0; while [ $t -lt 20 ] && [ "$(nguests)" -ge 1 ]; do sleep 2; t=$((t+2)); done
    if [ "$(nguests)" -ge 1 ]; then kill -9 $(guests) 2>/dev/null; sleep 3; fi
  fi
  sv up "$SVPATH" >/dev/null 2>&1
  if ! wait_ready "$SETTLE_MAX" && ! svsettled && [ "$(nguests)" -ge 1 ]; then
    say "still mid-stop after 60 s with guest(s) $(guests | tr '\n' ' ') alive (a stop path that cannot finish) - kill -9 (manual-recovery rung)"
    kill -9 $(guests) 2>/dev/null
  fi
  if wait_ready "$START_MAX"; then RESTORE_OK=yes; say "restore: running, one guest attached to runsv, port $PORT answering"
  else RESTORE_OK=NO; say "RESTORE INCOMPLETE: guests=$(nguests) port=$(tcp_ok "$PORT" && echo up || echo DOWN) status: $(svstat)"; fi
}

RESULT_PRINTED=0
on_exit() {
  rc=$?
  trap '' INT TERM HUP
  if [ "$RESTORED" != 1 ]; then restore; RESTORED=1; fi
  if [ "$RESULT_PRINTED" != 1 ]; then
    hr; echo "RESULT (battery NOT complete, exit $rc)  A: $RES_A | B: $RES_B | C: $RES_C | service restored: $RESTORE_OK"
    echo "evidence: $LOG"
  fi
  if [ -n "$MIRROR" ]; then sleep 2; kill "$MIRROR" 2>/dev/null; fi
  exit $rc
}
trap on_exit EXIT
trap 'say "received SIGHUP (session dropped?) - restoring"; exit 129' HUP
trap 'say "received SIGINT - restoring"; exit 130' INT
trap 'say "received SIGTERM - restoring"; exit 143' TERM

# ---------------------------------------------------------------- --restore (recovery only)
if [ "$MODE" = restore ]; then
  hr; say "f1-proof --restore (recovery only) - service=$SVC"
  command -v sv >/dev/null 2>&1 || { say "sv not found"; RESTORED=1; RESULT_PRINTED=1; exit 2; }
  restore; RESTORED=1; RESULT_PRINTED=1
  echo "closing state: guests=$(nguests) pid=$(guests | tr '\n' ' ') status: $(svstat)"
  case "$RESTORE_OK" in
    yes)    echo "RESULT: restored"; exit 0 ;;
    PARKED) echo "RESULT: NOT restored - service parked by an operator (down file without this script's marker); left untouched"; exit 4 ;;
    *)      echo "RESULT: NOT restored"; exit 1 ;;
  esac
fi

# ---------------------------------------------------------------- phase 0
hr; say "F1 proof - service=$SVC svdir=$SVDIR evidence=$EVID grace=${GRACE}s A_MAX=${A_MAX}s B_MAX=${B_MAX}s"
echo "host: $(uname -a 2>/dev/null | cut -c1-100)"
pre_fail() { say "PRECONDITION FAILED: $*"; RESTORED=1; RES_A=SKIPPED; RES_B=SKIPPED; RES_C=SKIPPED; exit 2; }

command -v sv >/dev/null 2>&1 || pre_fail "sv not found"
[ -d "$SVPATH" ] || pre_fail "$SVPATH not found"
[ -f "$SVPATH/run" ] || pre_fail "$SVPATH/run not found"
grep -q 'F1 (phoenix f1f2) guard -9 rung' "$SVPATH/run" && grep -q 'F1 (phoenix f1f2) shim -9 rung' "$SVPATH/run" \
  || pre_fail "F1 patch is not installed in $SVPATH/run (run install-f1.py first)"
if [ -e "$SVPATH/down" ]; then
  if grep -q "^$PARK_MARK" "$SVPATH/down" 2>/dev/null; then
    say "stale park file from an earlier interrupted run of this script found ($(cat "$SVPATH/down" | head -c 100)) - clearing it"
    rm -f "$SVPATH/down"
  else
    pre_fail "$SVPATH/down exists and is not ours - the service is parked on purpose; not touching it"
  fi
fi

if ! svrunning; then
  say "service not running at start; sv up"
  sv up "$SVPATH" >/dev/null 2>&1
  wait_ready "$START_MAX" || pre_fail "could not bring $SVC up to a ready state (status: $(svstat))"
fi
[ "$(nguests)" = 1 ] || pre_fail "expected exactly 1 guest at start, found $(nguests): $(guests | tr '\n' ' ')"

G0=$(guests); R0=$(find_runscript "$G0") || pre_fail "no run-script ancestor found for guest $G0"
RUNMTIME=$(stat -c %Y "$SVPATH/run" 2>/dev/null)
RSTART=$(proc_start_epoch "$R0")
if [ -n "$RUNMTIME" ] && [ -n "$RSTART" ]; then
  if [ $(( RSTART + 2 )) -lt "$RUNMTIME" ]; then   # 2 s slack: start time is derived from btime + ticks
    pre_fail "the running $SVC run script (pid $R0) started BEFORE the run file was patched, so it still has the OLD trap.
  Cycle it once on purpose (sv restart $SVPATH, watch it; if the guest hangs after its graceful-stop log, kill -9 it - proven safe), then re-run this script."
  fi
  say "freshness ok: run script pid $R0 started after the run file was last written"
else
  say "WARNING: could not read process start time or file mtime; cannot prove the running instance is post-patch"
fi
say "start state: guest=$G0 run-script=$R0 | $(svstat)"

# ---------------------------------------------------------------- phase A
hr; say "PHASE A - clean stop (sv down $SVC)"
GA=$G0
echo "  ppid chain BEFORE (guest -> ... -> runsv):"; chain "$GA"
echo "$PARK_MARK pid=$$ $(date '+%F %T') - remove with: bash f1-proof.sh --restore" > "$SVPATH/down" && CREATED_DOWN=1 && say "park file created (stops the keeper's start ladder racing the test); removed in RESTORE"
MARK_A=$(log_mark)
T0=$(date +%s)
sv down "$SVPATH" >/dev/null 2>&1
ELAPSED=0
while [ $ELAPSED -lt "$A_MAX" ]; do
  [ "$(nguests)" = 0 ] && ! pid_alive "$GA" && break
  sleep 1; ELAPSED=$(( $(date +%s) - T0 ))
done
A_GONE=no; pid_alive "$GA" || A_GONE=yes
A_NOMATCH=no; [ "$(nguests)" = 0 ] && A_NOMATCH=yes
A_DOWN=no; svdown && A_DOWN=yes
echo "  guest pid $GA absent: $A_GONE | no process matches /$PATTERN/: $A_NOMATCH | runsv state down: $A_DOWN | elapsed ${ELAPSED}s (limit ${A_MAX}s)"
echo "  /proc check: $( [ -d /proc/$GA ] && echo "/proc/$GA exists, state $(pstate "$GA") (Z = dead, awaiting reap)" || echo "/proc/$GA gone")"
echo "  status: $(svstat)"
echo "  service log since sv down (stop path):"; log_since "$MARK_A" | grep -iE 'stopping|herdsman|guest|kill|proot exited|F1|orphan' | sed 's/^/    /' | tail -20
if log_since "$MARK_A" | grep -qE 'still present [0-9]+s after TERM; kill -9'; then RUNG_A=YES; else RUNG_A=no; fi
echo "  -9 rung exercised in this stop: $RUNG_A  (the Z2M hang is intermittent; 'no' with a clean stop is still a valid PASS of the clean path, but says nothing new about the rung)"
if [ "$A_GONE" = yes ] && [ "$A_NOMATCH" = yes ] && [ "$A_DOWN" = yes ] && [ "$ELAPSED" -le "$A_MAX" ]; then RES_A=PASS; else RES_A=FAIL; fi
say "PHASE A: $RES_A"

# ---------------------------------------------------------------- phase B
hr; say "PHASE B - orphan guard (kill -9 the tracer only)"
if [ "$RES_A" != PASS ]; then
  RES_B=SKIPPED; say "PHASE B: SKIPPED - phase A did not pass; going straight to restore"
else
clear_own_park
sv up "$SVPATH" >/dev/null 2>&1
if ! wait_ready "$START_MAX"; then
  RES_B=FAIL; say "PHASE B: FAIL - could not get $SVC running for the test (guests=$(nguests) status: $(svstat))"
else
  G1=$(guests); R1=$(find_runscript "$G1"); T1=$(ppid_of "$G1")
  echo "  ppid chain BEFORE the kill:"; chain "$G1"
  if [ -z "$R1" ] || [ -z "$T1" ] || [ "$T1" = "$R1" ] || [ "$T1" = 1 ]; then
    RES_B=INCONCLUSIVE; say "PHASE B: INCONCLUSIVE - cannot identify a tracer distinct from the run script (run-script=$R1 guest-parent=$T1)"
  else
    echo "  run script = $R1 | tracer (guest's direct parent) = $T1 | guest = $G1"
    MARK_B=$(log_mark)
    kill -9 "$T1"; say "kill -9 $T1 (tracer) sent"
    sleep 1
    ORPHAN=no
    if pid_alive "$G1"; then
      PP=$(ppid_of "$G1"); [ "$PP" != "$T1" ] && ORPHAN=yes
      echo "  1 s after: guest $G1 alive, ppid now $PP (orphaned=$ORPHAN)"
    else
      echo "  1 s after: guest $G1 already GONE (it died with its tracer - no orphan formed)"
    fi
    T0=$(date +%s); MAXN=0; G2=""; G1_GONE_AT=""; STABLE=0; ELAPSED=0
    while [ $ELAPSED -lt "$B_MAX" ]; do
      N=$(nguests); [ "$N" -gt "$MAXN" ] && MAXN=$N
      if [ -z "$G1_GONE_AT" ] && ! pid_alive "$G1"; then G1_GONE_AT=$ELAPSED; echo "  t+${ELAPSED}s: stray guest $G1 gone"; fi
      if [ "$N" = 1 ] && [ "$(guests)" != "$G1" ]; then
        [ -z "$G2" ] && { G2=$(guests); echo "  t+${ELAPSED}s: new guest $G2 appeared"; }
        STABLE=$((STABLE+1)); [ $STABLE -ge 6 ] && break
      fi
      sleep 1; ELAPSED=$(( $(date +%s) - T0 ))
    done
    sleep 3   # let svlogd flush
    echo "  max simultaneous guests seen: $MAXN | old guest gone at t+${G1_GONE_AT:-never}s | new guest: ${G2:-none}"
    echo "  service log since the kill (guard evidence):"; log_since "$MARK_B" | sed 's/^/    /' | grep -iE 'orphan guard|stray|escalat|kill -9|proot exited|F1|cleared|would not' | tail -25
    GUARD_FIRED=no; log_since "$MARK_B" | grep -q 'orphan guard - stray guest' && GUARD_FIRED=yes
    GUARD_CLEARED=no; log_since "$MARK_B" | grep -q 'stray guest cleared' && GUARD_CLEARED=yes
    RUNG_B=no; log_since "$MARK_B" | grep -q 'escalating to kill -9' && RUNG_B=YES
    echo "  guard fired: $GUARD_FIRED | guard reported cleared: $GUARD_CLEARED | -9 rung exercised: $RUNG_B"
    CHAIN_OK=no
    if [ -n "$G2" ]; then
      echo "  ppid chain AFTER (new guest -> tracer -> run script -> runsv):"; chain "$G2"
      R2=$(find_runscript "$G2"); T2=$(ppid_of "$G2")
      if [ -n "$R2" ] && [ "$R2" != "$R1" ] && [ "$T2" != "$R2" ] && [ "$T2" != 1 ]; then
        case "$(cmd_of "$(ppid_of "$R2")")" in *runsv*) CHAIN_OK=yes;; esac
      fi
      echo "  chain check (guest -> tracer -> NEW run script -> runsv): $CHAIN_OK (run script $R1 -> $R2)"
    fi
    if [ -z "$G2" ] || [ "$MAXN" -gt 1 ] || pid_alive "$G1" || [ "$CHAIN_OK" != yes ]; then
      RES_B=FAIL
      say "PHASE B: FAIL (new-guest=${G2:-none} max-simultaneous=$MAXN old-guest-alive=$(pid_alive "$G1" && echo yes || echo no) chain=$CHAIN_OK)"
    elif [ "$ORPHAN" != yes ] || [ "$GUARD_FIRED" != yes ] || [ "$GUARD_CLEARED" != yes ]; then
      RES_B=INCONCLUSIVE
      say "PHASE B: INCONCLUSIVE - one clean guest after the kill, but the guard path was not exercised (orphan formed=$ORPHAN guard fired=$GUARD_FIRED cleared=$GUARD_CLEARED)"
    else
      RES_B=PASS; say "PHASE B: PASS"
    fi
  fi
fi
fi   # end: phase A passed

# ---------------------------------------------------------------- phase C
hr; say "PHASE C - restore and verify"
restore
RESTORED=1
C_N=$(nguests)
if [ "$RESTORE_OK" = PARKED ]; then RES_C=FAIL; echo "  an operator park file appeared during the run; service left as the operator wants it"
elif svsettled && [ "$C_N" = 1 ] && tcp_ok "$PORT"; then RES_C=PASS; else RES_C=FAIL; fi
echo "  closing state: guests=$C_N pid=$(guests | tr '\n' ' ') port $PORT $(tcp_ok "$PORT" && echo answering || echo NOT answering)"
echo "  status: $(svstat)"
echo "  closing ppid chain:"; [ "$C_N" = 1 ] && chain "$(guests)"
say "PHASE C: $RES_C"

# ---------------------------------------------------------------- verdict
hr
RESULT_PRINTED=1
echo "RESULT  A clean stop: $RES_A | B orphan guard: $RES_B | C restore: $RES_C"
echo "evidence: $LOG"
if [ "$RES_A" = FAIL ] || [ "$RES_B" = FAIL ] || [ "$RES_C" = FAIL ]; then echo "VERDICT: FAIL"; exit 1; fi
if [ "$RES_A" != PASS ] || [ "$RES_B" != PASS ] || [ "$RES_C" != PASS ]; then echo "VERDICT: INCONCLUSIVE (no failure, but not every phase proved its point)"; exit 3; fi
echo "VERDICT: PASS"; exit 0
