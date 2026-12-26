#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 079-sshfwd: the laptop's SSH port, forwarded from 127.0.0.1:2222 by a runit service
# (Duet, 26/12, F1-F4). Nothing is chosen at run time: the target is written into the forwarder below, which
# this package's sha covers. Deletes nothing. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0085-ssh-fix.md.
# In Termux on the phone:  bash ~/puller/work/pkg-079-sshfwd.sh            place it, do not start it (publishing runs this)
#                          bash ~/puller/work/pkg-079-sshfwd.sh go PID...  stop the hand-run copy by pid, start the service
#                                                              go none     if no hand-run copy is running
#                          check | killtest | rollback
{
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-079-sshfwd.sh" 2>/dev/null | cut -d' ' -f1)
FWD_SHA="d63a5110c01500867af667a1056990185af0836dd421f3b84906db79daa947b9"
PORT=2222
APP="$HOME/ssh-fwd"
CODE="$APP/ssh-fwd.py"
SVC="$PREFIX/var/service/ssh-fwd"
KEEPER="$HOME/keeper.sh"
ANCHOR='    [ $WEDGED = 1 ] && echo "WEDGED - SLZB needs a power cycle"'
LINE='    sh "$PREFIX/var/service/ssh-fwd/check" >/dev/null 2>&1 || echo "fwd down"   # ssh-fwd F4: report only'
MARK='# ssh-fwd F4: report only'
say() { puller_report "079-sshfwd" "$1" "$SELF_SHA"; }
stop() { say "$1"; exit "${2:-1}"; }
sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
words() { tr '\0' '\n' < "/proc/$1/cmdline" 2>/dev/null; }
alive() { local s; s=$(sed -n 's/^State:[[:space:]]*\(.\).*/\1/p' "/proc/$1/status" 2>/dev/null); [ -n "$s" ] && [ "$s" != Z ]; }
parent_name() { local p; p=$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null); cat "/proc/$p/comm" 2>/dev/null; }
is_hand() { words "$1" | grep -qE '(^|/)ssh-fwd\.py$' && [ "$(parent_name "$1")" != runsv ]; }
is_loop() { words "$1" | grep -qE '(^|/)launch-fwd\.sh$'; }
found() { local d p list=; for d in /proc/[0-9]*; do p=${d#/proc/}; "$1" "$p" && alive "$p" && list="$list,$p"; done; echo "${list#,}"; }
launchers() { find "$HOME" -maxdepth 3 -type f -name 'launch-fwd.sh' 2>/dev/null; }
taken() { sh "$SVC/check" >/dev/null 2>&1; }
keeper_restart() {
  if [ -d "$PREFIX/var/service/keeper" ] && sv restart "$PREFIX/var/service/keeper" >/dev/null 2>&1; then echo restarted
  else echo restart-by-hand; fi
}
# rewrite the keeper beside itself and rename over it: a keeper that is running keeps reading its old file
keeper_write() {  # keeper_write add|remove
  local tmp="$KEEPER.079.$$" line
  cp -p "$KEEPER" "$tmp" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$1:$line" in remove:*"$MARK"*) continue ;; esac
    printf '%s\n' "$line"
    if [ "$1" = add ] && [ "$line" = "$ANCHOR" ]; then printf '%s\n' "$LINE"; fi
  done < "$KEEPER" > "$tmp"
  bash -n "$tmp" && mv "$tmp" "$KEEPER"
}
status_pid() { case "$(sv status "$SVC" 2>/dev/null)" in run:*) cat "$SVC/supervise/pid" 2>/dev/null ;; esac; }

case "$1" in ""|go|check|killtest|rollback) ;; *) echo "unknown word: $1"; exit 2 ;; esac

if [ "$1" = check ]; then
  PID=$(status_pid)
  if [ -n "$PID" ]; then S=run PAR=$(parent_name "$PID"); else S=NOT-RUNNING PAR=none PID=none; fi
  if taken; then L="127.0.0.1:$PORT"; else L=NOT-LISTENING; fi
  # only=yes: this phone's own home-network address refuses the port
  ONLY=$("$PREFIX/bin/python3" - "$CODE" "$PORT" <<'PYEOF'
import re, socket, sys
try:
    target = re.search(r'^UPSTREAM_HOST = "([0-9.]+)"', open(sys.argv[1]).read(), re.M).group(1)
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.connect((target, 9))                                  # sends nothing; picks our address towards the laptop
    own = u.getsockname()[0]
    if own.startswith("127."):
        print("unknown")
    else:
        t = socket.socket()
        t.settimeout(3)
        print("NO" if t.connect_ex((own, int(sys.argv[2]))) == 0 else "yes")
except Exception:
    print("unknown")
PYEOF
  )
  HAVE=$(sum "$CODE")
  echo "forwarder sha256 ${HAVE:-missing} (pinned $FWD_SHA)"
  OUT="SSHFWD $(date '+%d/%m %H:%M') sv=$S pid=$PID parent=${PAR:-none} listen=$L only=$ONLY sha=${HAVE:0:8}"
  echo "$OUT"
  if [ "$S" = run ] && [ "$PAR" = runsv ] && [ "$L" != NOT-LISTENING ] && [ "$ONLY" = yes ] && [ "$HAVE" = "$FWD_SHA" ]; then
    stop "$OUT" 0
  fi
  stop "$OUT BAD"
fi

if [ "$1" = killtest ]; then
  OLD=$(status_pid)
  [ -n "$OLD" ] || stop "STOP: the service is not running; nothing killed"
  kill "$OLD"
  for _ in $(seq 1 150); do
    sleep 0.1
    NEW=$(status_pid)
    if [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && taken; then stop "SSHFWD kill=$OLD-to-$NEW within 15s" 0; fi
  done
  stop "SSHFWD kill=$OLD no new pid within 15s"
fi

if [ "$1" = rollback ]; then
  if [ -d "$SVC" ]; then touch "$SVC/down"; sv down "$SVC" >/dev/null 2>&1; fi
  OLDWAY=
  for f in $(find "$HOME" -maxdepth 3 -type f -name 'launch-fwd.sh.retired-079*' 2>/dev/null); do
    back=${f%.retired-079*}
    [ -e "$back" ] || { mv "$f" "$back" && chmod u+x "$back"; }
    OLDWAY=$back
  done
  K=untouched
  if grep -qF "$MARK" "$KEEPER" 2>/dev/null; then
    if keeper_write remove; then K="restored,$(keeper_restart)"; else K=NOT-RESTORED; fi
  fi
  stop "ROLLED BACK: ssh-fwd down, keeper=$K. Nothing forwards now; old way: bash ${OLDWAY:-launch-fwd.sh}" 0
fi

if [ "$1" = go ]; then
  shift
  [ $# -ge 1 ] || stop "STOP: say: go PID... (from the install line) or: go none"
  [ -f "$SVC/down" ] && [ "$(sum "$CODE")" = "$FWD_SHA" ] || stop "STOP: not placed and waiting (run with no word first); nothing stopped"
  [ "$1" = none ] && shift
  for p in "$@"; do
    case "$p" in *[!0-9]*) stop "STOP: not a pid: $p; nothing stopped" ;; esac
    { is_hand "$p" || is_loop "$p"; } || stop "STOP: pid $p is not the hand-run forwarder or its launcher; nothing stopped"
  done
  # the launcher first, or it starts a new copy behind us
  for want in is_loop is_hand; do
    for p in "$@"; do
      "$want" "$p" || continue
      kill -TERM "$p" 2>/dev/null
      for _ in $(seq 1 100); do alive "$p" || break; sleep 0.1; done
    done
  done
  sleep 2
  taken && stop "STOP: port $PORT still taken (hand=$(found is_hand) loop=$(found is_loop)); service not started"
  rm -f "$SVC/down"
  # runsvdir only looks for new folders every few seconds
  for _ in $(seq 1 150); do sv status "$SVC" >/dev/null 2>&1 && break; sleep 0.1; done
  sv -w 20 up "$SVC" >/dev/null 2>&1
  if [ -z "$(status_pid)" ] || ! taken; then
    touch "$SVC/down"; sv down "$SVC" >/dev/null 2>&1
    stop "FAILED: the service did not come up; nothing forwards now. Old way by hand: bash $(launchers | head -1)"
  fi
  RETIRED=none
  for f in $(launchers); do
    to="$f.retired-079"
    [ -e "$to" ] && to="$to.$(date +%s)"
    mv "$f" "$to" && chmod a-x "$to" && RETIRED=yes
  done
  for f in "$HOME"/.termux/boot/* "$HOME"/.bashrc "$HOME"/.profile; do
    [ -f "$f" ] && grep -q 'launch-fwd' "$f" && echo "note: $f still mentions launch-fwd (retired; it will do nothing)"
  done
  if grep -qF "$MARK" "$KEEPER" 2>/dev/null; then K=already
  elif grep -qxF "$ANCHOR" "$KEEPER" 2>/dev/null; then
    [ -f "$KEEPER.pre-079" ] || cp -p "$KEEPER" "$KEEPER.pre-079"
    if keeper_write add; then K="added,$(keeper_restart)"; else K=NOT-CHANGED; fi
  else K=NOT-CHANGED; fi
  stop "OK ssh-fwd up under runit; launcher retired=$RETIRED keeper=$K" 0
fi

# no word: place everything, start nothing
for t in "$PREFIX/bin/python3" "$PREFIX/bin/svlogd"; do
  [ -x "$t" ] || stop "STOP: ${t##*/} is missing; nothing changed"
done
command -v sv >/dev/null 2>&1 || stop "STOP: sv is missing; nothing changed"
TMP="$HOME/puller/work/079.ssh-fwd.py"
cat > "$TMP" <<'RANR_EOF'
#!/usr/bin/env python3
"""ssh-fwd: the Phoenix phone's one route to the laptop's SSH port (Duet, 26/12, F1 and F2).

Listens on 127.0.0.1:2222 and passes bytes to the laptop's port 22. Nothing about that can be chosen from
outside: no arguments, no settings file, no environment. At most 4 connections at once, a silent one is closed,
and each leaves two log lines: a time and `connect`, a time and `disconnect`. It never sees a key: SSH is
encrypted end to end.
"""
import asyncio
import ipaddress
import logging
import sys
import time

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = 2222
UPSTREAM_HOST = "192.168.86.191"  # the laptop's home-network IPv4 address. Empty: it will not start.
UPSTREAM_PORT = 22
MAX_CONNECTIONS = 4
IDLE_SECONDS = 600
CONNECT_SECONDS = 10


def log(event: str) -> None:
    print(time.strftime("%H:%M:%S"), event, flush=True)


class Forwarder:
    def __init__(self, upstream_host, upstream_port, listen_port, cap=MAX_CONNECTIONS, idle=IDLE_SECONDS):
        self.upstream = (upstream_host, upstream_port)
        self.listen_port, self.cap, self.idle = listen_port, cap, idle
        self.open = 0

    async def start(self):
        return await asyncio.start_server(self.handle, LISTEN_HOST, self.listen_port)

    async def handle(self, reader, writer):
        if self.open >= self.cap:
            writer.transport.abort()
            return
        self.open += 1
        log("connect")
        far = None
        try:
            far_reader, far = await asyncio.wait_for(asyncio.open_connection(*self.upstream), CONNECT_SECONDS)
            await self.relay((reader, writer), (far_reader, far))
        except (OSError, asyncio.TimeoutError):
            pass  # the laptop is off, or one side dropped: the disconnect line is all there is to say
        finally:
            for end in (writer, far):
                if end:
                    end.close()
            self.open -= 1
            log("disconnect")

    async def relay(self, near, far):
        clock = asyncio.get_running_loop().time
        last = clock()

        async def pump(source, sink):
            nonlocal last
            while data := await source.read(65536):
                last = clock()
                sink.write(data)
                await sink.drain()
            if sink.can_write_eof():
                sink.write_eof()

        pending = {asyncio.create_task(pump(near[0], far[1])), asyncio.create_task(pump(far[0], near[1]))}
        try:
            while pending:
                left = last + self.idle - clock()
                if left <= 0:
                    for end in (near[1], far[1]):
                        end.transport.abort()  # idle: drop what is unsent, or a stuck reader keeps it open
                    return
                done, pending = await asyncio.wait(pending, timeout=left, return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    task.result()
        finally:
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, return_exceptions=True)


def laptop_address_ok(host: str) -> bool:
    try:
        ip = ipaddress.IPv4Address(host)
    except ValueError:
        return False
    return ip.is_private and not (ip.is_loopback or ip.is_unspecified or ip.is_link_local)


def configured() -> Forwarder:
    return Forwarder(UPSTREAM_HOST, UPSTREAM_PORT, LISTEN_PORT)


def quiet(loop, context) -> None:
    """asyncio's own error report carries addresses: keep the kind of error only."""
    log(f"error {type(context.get('exception')).__name__}")


async def serve(forwarder: Forwarder) -> None:
    asyncio.get_running_loop().set_exception_handler(quiet)
    async with await forwarder.start() as server:
        await server.serve_forever()


def main() -> int:
    if not laptop_address_ok(UPSTREAM_HOST):
        log("no laptop address in this copy - not starting")
        return 1
    logging.getLogger("asyncio").setLevel(logging.CRITICAL)
    try:
        asyncio.run(serve(configured()))
    except OSError as error:
        log(f"cannot listen ({type(error).__name__})")
        return 1
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
[ "$(sum "$TMP")" = "$FWD_SHA" ] || stop "STOP: the forwarder did not unpack right; nothing changed"
grep -q '^UPSTREAM_HOST = ""' "$TMP" && stop "STOP: this copy has no laptop address; nothing changed"
if [ -d "$SVC" ] && [ ! -f "$SVC/down" ]; then
  [ "$(sum "$CODE")" = "$FWD_SHA" ] && stop "OK already in and running; nothing changed" 0
  stop "STOP: another copy of ssh-fwd is running as the service (rollback first); nothing changed"
fi
mkdir -p "$APP"
[ -f "$CODE" ] && [ "$(sum "$CODE")" != "$FWD_SHA" ] && [ ! -f "$CODE.pre-079" ] && cp -p "$CODE" "$CODE.pre-079"
cp "$TMP" "$CODE.new" && chmod 600 "$CODE.new" && mv "$CODE.new" "$CODE"
# the service is put together outside the scanned folder, with its down file, then moved in whole
if [ -d "$SVC" ]; then NEW=$SVC; else NEW="$APP/service.new.$$"; fi
mkdir -p "$NEW/log"
touch "$NEW/down"
cat > "$NEW/run" <<'RANR_EOF'
#!/data/data/com.termux/files/usr/bin/sh
# ssh-fwd: runsv keeps exactly one copy of the forwarder alive.
exec 2>&1
exec /data/data/com.termux/files/usr/bin/python3 -u /data/data/com.termux/files/home/ssh-fwd/ssh-fwd.py
RANR_EOF
cat > "$NEW/finish" <<'RANR_EOF'
#!/data/data/com.termux/files/usr/bin/sh
# a short sleep before runsv restarts it, so a broken copy cannot spin. Prints nothing (pkg-014 lesson).
exec /data/data/com.termux/files/usr/bin/sleep 3
RANR_EOF
cat > "$NEW/check" <<'RANR_EOF'
#!/data/data/com.termux/files/usr/bin/sh
# ready check for sv -w: is 127.0.0.1:2222 taken? Tries to bind it; connects to nothing, so the log stays clean.
exec /data/data/com.termux/files/usr/bin/python3 -c '
import errno, socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", 2222))
except OSError as e:
    sys.exit(0 if e.errno == errno.EADDRINUSE else 1)
sys.exit(1)
'
RANR_EOF
cat > "$NEW/log/run" <<'RANR_EOF'
#!/data/data/com.termux/files/usr/bin/sh
# svlogger needs LOGDIR and the supervisor does not export it (pkg-014). No -t: each line carries its own time only.
LOGDIR=${LOGDIR:-/data/data/com.termux/files/usr/var/log}
export LOGDIR
mkdir -p "$LOGDIR/sv/ssh-fwd"
exec /data/data/com.termux/files/usr/bin/svlogd "$LOGDIR/sv/ssh-fwd"
RANR_EOF
chmod 700 "$NEW/run" "$NEW/finish" "$NEW/check" "$NEW/log/run"
[ "$NEW" = "$SVC" ] || mv "$NEW" "$SVC" || stop "STOP: could not place the service folder"
HAND=$(found is_hand) LOOP=$(found is_loop)
if [ -n "$(launchers)" ]; then LA=yes; else LA=no; fi
stop "OK ssh-fwd placed, not started. hand=${HAND:-none} loop=${LOOP:-none} launcher=$LA. Next: go <those pids>" 0
}
