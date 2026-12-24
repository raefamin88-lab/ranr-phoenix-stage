#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 051-lockout: turns on Home Assistant's login ban. 5 failed sign-ins block that address.
# Uses HA's own web-settings command, which RESTARTS Home Assistant once (about a minute; longer is possible).
# The new setting is confirmed only after a self test proves the ban; unconfirmed, HA undoes it within 5 minutes.
# The self test blocks one throwaway loopback address, which stays in ip_bans.yaml (harmless).
# Source and notes: RANR repo, muse/workers/code/outbox/0052-lockout.md.
# In Termux on the phone:  bash ~/puller/work/pkg-051-lockout.sh
#   undo AND unblock all:  bash ~/puller/work/pkg-051-lockout.sh rollback      (also restarts HA)
MODE=""
case "$1" in
  "") ;;
  rollback) MODE="--rollback" ;;
  *) echo "usage: pkg-051-lockout.sh [rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-051-lockout.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-lockout"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/051-lockout.diag"
if ! mkdir -p "$STAGE"; then
  puller_report "051-lockout" "ERR STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/lockout.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Turn on Home Assistant's login ban: an address that fails to sign in 5 times is blocked. Runs in the proot.

    printf %s "$TOKEN" | /opt/havenv312/bin/python lockout.py [--config /opt/haconfig] [--rollback]

HA 2026.12 keeps the web server settings in its own store; a `http:` block in YAML is ignored after the first
import. So the setting goes through HA's own command, which RESTARTS HA to try it. HA throws the change away by
itself, with another restart, unless it is confirmed within 5 minutes. This confirms it only after proving:
the new server is running it, 5 bad tries from a throwaway loopback address get that address blocked, and the
house token still works. A run that dies half way therefore leaves the old settings.

--rollback puts the two old values back, moves ip_bans.yaml aside (nothing is deleted) and restarts HA, which
unblocks every address. It works even when this phone's own address is blocked.

Lines before the last one are diagnostics; the last line is `RESULT: ...` (185 characters).
"""
import argparse
import asyncio
import contextlib
import datetime as dt
import http.client
import json
import os
import pathlib
import socket
import sys
import time
import urllib.parse

TAG = "051-lockout"
DIAG = f"diag=work/{TAG}.diag"
RECORD_REL = f"ranr_backup/{TAG}.installed.json"
THRESHOLD = 5
META = ("created_at", "error", "error_message")
KEYS = ("ip_ban_enabled", "login_attempts_threshold")
RESCUE_ADDRESS = "127.0.0.250"                              # used when 127.0.0.1 itself is blocked


class Refused(Exception):
    """Stop before anything is changed."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


class HA:
    def __init__(self, url: str, token: str, source: str = None):
        self.url, self.token, self.source = url.rstrip("/"), token, source

    def status(self, path: str, token: str = None, source: str = None, body=None):
        """(status code, parsed json or None). Raises OSError when nothing answers."""
        u = urllib.parse.urlsplit(self.url)
        source = source or self.source
        conn = http.client.HTTPConnection(u.hostname, u.port, timeout=30,
                                          source_address=(source, 0) if source else None)
        try:
            conn.request("GET" if body is None else "POST", path, None if body is None else json.dumps(body),
                         {"Authorization": "Bearer " + (token or self.token), "Content-Type": "application/json"})
            r = conn.getresponse()
            raw = r.read()
            try:
                return r.status, json.loads(raw or b"null")
            except ValueError:
                return r.status, None
        except http.client.HTTPException as e:
            raise OSError(str(e))
        finally:
            conn.close()

    def get(self, path):
        code, data = self.status(path)
        if code >= 400:
            raise OSError(f"HTTP {code}")
        return data

    def ws(self, message: dict):
        """(ok, result, error code) for one websocket command."""
        import aiohttp

        async def go():
            connector = aiohttp.TCPConnector(local_addr=(self.source, 0)) if self.source else None
            async with aiohttp.ClientSession(trust_env=False, connector=connector) as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=0) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    await sock.send_json({"id": 1, **message})
                    while True:
                        reply = await sock.receive_json()
                        if reply.get("id") == 1 and reply.get("type") == "result":
                            return (bool(reply.get("success")), reply.get("result"),
                                    (reply.get("error") or {}).get("code"))

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())


def poll(test, seconds: float, pause: float = 3):
    """First truthy value of test() before the deadline; errors count as not yet."""
    end = time.time() + seconds
    while True:
        try:
            value = test()
        except Exception:
            value = None
        if value or time.time() > end:
            return value
        time.sleep(pause)


def http_config(ha: HA) -> dict:
    ok, result, code = ha.ws({"type": "http/config"})
    if not ok:
        raise Refused(f"HA did not give its web settings ({code}); the token may not be an admin's")
    return result


def wanted(config: dict, values: dict) -> bool:
    return all(config.get(k) == v for k, v in values.items())


def banned_already(cfg: pathlib.Path) -> str:
    path = cfg / "ip_bans.yaml"
    return path.read_text() if path.exists() else ""


def self_test(ha: HA, cfg: pathlib.Path):
    """(proved, words). proved: True banned as it should, False did not ban, None could not try."""
    listed = banned_already(cfg)
    source = next((f"127.0.0.{n}" for n in range(2, 200) if f"127.0.0.{n}:" not in listed
                   and f"127.0.0.{n}'" not in listed), None)
    try:
        with socket.socket() as s:
            s.bind((source, 0))
    except OSError as e:
        diag("selftest cannot use", source, type(e).__name__)
        return None, "untested"
    codes = [ha.status("/api/", token="ranr-lockout-selftest", source=source)[0] for _ in range(THRESHOLD)]
    after = ha.status("/api/", token=ha.token, source=source)[0]          # even the right token is now refused
    home = ha.status("/api/")[0]
    diag("selftest from", source, "bad", codes, "then", after, "home", home)
    good = codes == [401] * THRESHOLD and after == 403 and home == 200
    return good, f"test={after},home={home}"


def dismiss_notices(ha: HA) -> None:
    """The self test raises HA's two login notices; take them down so nobody is alarmed."""
    for ident in ("http-login", "ip-ban"):
        with contextlib.suppress(Exception):
            ha.status("/api/services/persistent_notification/dismiss", body={"notification_id": ident})


def settled(ha: HA, seconds: float):
    """HA fully started and the puller's report automation loaded, so a report sent now is not dropped."""
    def ready():
        if ha.get("/api/config").get("state") != "RUNNING":
            return False
        states = ha.get("/api/states")
        return any(s["attributes"].get("friendly_name") == "RANR puller report" and s["state"] == "on"
                   for s in states)

    return poll(ready, seconds)


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since this run that come from the web server or name the ban file. "0" or nothing is clean."""
    try:
        ok, rows, _ = ha.ws({"type": "system_log/list"})
        ours = 0
        for r in rows:
            blob = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since \
                    and ("components.http" in blob or "components/http" in blob or "ip_bans" in blob):
                ours += 1
                diag("logerr", str(r.get("name"))[:80], str(r.get("message"))[:200])
        return f"{ours}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def clear_pending(ha: HA) -> None:
    with contextlib.suppress(Exception):
        ha.ws({"type": "http/config/configure", "config": None})


def apply(ha: HA, cfg: pathlib.Path, values: dict, wait: float):
    """Make `values` the confirmed web settings. (state, words): state 'active' or a short reason it is not."""
    conf = http_config(ha)
    if conf.get("pending") and not conf["pending"].get("error"):
        raise Refused("another web-settings change is waiting; nothing added on top")
    if wanted(conf["stable"], values) and conf.get("active_config_type") == "stable":
        return "already", ""
    valid = ha.status("/api/config/core/check_config", body={})[1] or {}
    if valid.get("result") != "valid":
        diag("check_config", str(valid.get("errors"))[:300])
        raise Refused("HA's config check fails now, so it would refuse to restart")
    new = {k: v for k, v in conf["stable"].items() if k not in META}
    new.update(values)
    ok, result, code = ha.ws({"type": "http/config/configure", "config": new})
    if not ok:
        raise Refused(f"HA refused the settings ({code})")
    if not result.get("restart"):
        return "no-restart", ""
    diag("restart requested", stamp())

    def trying():
        now = http_config(ha)
        if now.get("pending") and now["pending"].get("error"):
            return "failed", now
        if now.get("active_config_type") == "pending":
            return "pending", now

    seen = poll(trying, wait)
    if not seen:
        clear_pending(ha)                                    # HA never restarted onto it: take it back off
        return "no-restart", ""
    kind, now = seen
    if kind == "failed" or not wanted(now["pending"], values):
        diag("pending", str((now.get("pending") or {}).get("error_message"))[:200])
        return "rejected", ""
    return "trying", now


def install(args, ha: HA, cfg: pathlib.Path) -> str:
    since = time.time()
    values = {"ip_ban_enabled": True, "login_attempts_threshold": THRESHOLD}
    conf = http_config(ha)
    arch = cfg / "ranr_backup" / f"{TAG}-{stamp()}"
    arch.mkdir(parents=True)
    store = cfg / ".storage" / "http"
    if store.exists():
        (arch / "http.storage.bak").write_bytes(store.read_bytes())
    record = cfg / RECORD_REL
    if not record.exists():
        record.write_text(json.dumps({"old": {k: conf["stable"].get(k) for k in KEYS}}))
    diag("old", {k: conf["stable"].get(k) for k in KEYS}, "type", conf.get("active_config_type"))

    state, _ = apply(ha, cfg, values, args.wait)
    if state not in ("already", "trying"):
        return f"ERR NOT-ACTIVE ({state}); old settings stay; {DIAG}"
    proved, words = self_test(ha, cfg)
    if proved is False:
        if state == "trying":
            return f"ERR NOT-ACTIVE ({words}); not confirmed, HA undoes it within 5 min; {DIAG}"
        return f"ERR NOT-ACTIVE ({words}); {DIAG}"
    if state == "trying":
        ok, _, code = ha.ws({"type": "http/config/promote"})
        if not ok:
            return f"ERR NOT-ACTIVE (confirm refused {code}); HA undoes it within 5 min; {DIAG}"
    final = http_config(ha)
    kept = wanted(final["stable"], values) and not final.get("pending")
    settled(ha, args.wait)
    dismiss_notices(ha)
    logerr = log_errors(ha, since)
    ban = "ACTIVE" if kept and proved else ("ON-untested" if kept else "NOT-ACTIVE")
    restart = "after restart" if state == "trying" else "no restart needed"
    good = ban == "ACTIVE" and logerr == "0"
    line = (f"ERR {'OK' if good else 'CHECK'} LOGERR={logerr} ban={ban} {restart} "
            f"tries={final['stable'].get('login_attempts_threshold')} {words}")
    return f"{line}; saved=ranr_backup/{arch.name}" if good else f"{line}; {DIAG}"


def rollback(args, ha: HA, cfg: pathlib.Path) -> str:
    record = cfg / RECORD_REL
    if not record.exists():
        return "ERR NOTHING TO ROLL BACK"
    old = json.loads(record.read_text())["old"]
    values = {"ip_ban_enabled": old.get("ip_ban_enabled", True),
              "login_attempts_threshold": old.get("login_attempts_threshold", -1)}
    if ha.status("/api/")[0] == 403:
        diag("this address is blocked; using", RESCUE_ADDRESS)
        ha.source = RESCUE_ADDRESS
    arch = cfg / "ranr_backup" / f"{TAG}-rolledback-{stamp()}"
    arch.mkdir(parents=True)
    moved = 0
    if (cfg / "ip_bans.yaml").exists():
        os.replace(cfg / "ip_bans.yaml", arch / "ip_bans.yaml")
        moved = 1
    state, _ = apply(ha, cfg, values, args.wait)
    if state == "trying":
        ok, _, code = ha.ws({"type": "http/config/promote"})
        if not ok:
            return f"ERR ROLLBACK FAILED (confirm refused {code}); {DIAG}"
    elif state == "already":                                 # nothing to change, but bans live in memory
        ha.status("/api/services/homeassistant/restart", body={})
    else:
        return f"ERR ROLLBACK FAILED ({state}); {DIAG}"
    ha.source = None
    back = poll(lambda: ha.status("/api/")[0] == 200, args.wait)
    os.replace(record, arch / "installed.json")
    return (f"ERR ROLLED BACK tries={values['login_attempts_threshold']} bans-cleared={moved} "
            f"api={'200' if back else 'no-answer'}; saved=ranr_backup/{arch.name}")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--wait", type=float, default=600)
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    diag("run", stamp(), "mode", "rollback" if args.rollback else "install")
    try:
        if not token:
            raise Refused("no local HA token")
        ha = HA(args.url, token)
        if args.rollback:
            result = rollback(args, ha, cfg)
        else:
            try:
                info = ha.get("/api/config")
            except OSError:
                raise Refused("the local HA API did not answer")
            if info.get("state") != "RUNNING" or info.get("recovery_mode") or info.get("safe_mode"):
                raise Refused("HA is not fully running (starting, recovery or safe mode)")
            result = install(args, ha, cfg)
    except Refused as e:
        result, code = f"ERR STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                       # type only: a message could quote a config
        result, code = f"ERR FAILED: {type(e).__name__}; unconfirmed changes undo themselves; {DIAG}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/lockout.py" \
  --config /opt/haconfig $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: ERR FAILED: no result line; diag=work/051-lockout.diag" ;;
esac
puller_report "051-lockout" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 051 done"
