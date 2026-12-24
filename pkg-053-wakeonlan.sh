#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 053-wakeonlan: turns on Home Assistant's built-in Wake on LAN and adds one switch,
# "Nlaptop wake", that sends the wake packet to the laptop on the home network. It sends nothing to the laptop
# by itself. It RESTARTS Home Assistant once (about a minute; longer is possible). If the action is not there
# afterwards, the file is moved out again and HA restarted again. Nothing is deleted.
# Home Assistant may fetch its own small wake-on-LAN library (wakeonlan) the first time, if it lacks it.
# Source and notes: RANR repo, muse/workers/code/outbox/0057-wake-on-lan.md.
# In Termux on the phone:  bash ~/puller/work/pkg-053-wakeonlan.sh              (run it again: safe)
#   remove it again:       bash ~/puller/work/pkg-053-wakeonlan.sh rollback     (also restarts HA)
MODE=""
case "$1" in
  "") ;;
  rollback) MODE="--rollback" ;;
  *) echo "usage: pkg-053-wakeonlan.sh [rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-053-wakeonlan.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-wakeonlan"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/053-wakeonlan.diag"
if ! mkdir -p "$STAGE"; then
  puller_report "053-wakeonlan" "WAKE STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/wol.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Turn on Home Assistant's built-in Wake on LAN and add one switch that wakes the laptop. Runs inside the Debian
proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python wol.py [--config /opt/haconfig] [--rollback]

install    places one file of its own (packages/ranr_wol.yaml), runs Home Assistant's own config check, RESTARTS
           Home Assistant and then proves the action and the switch are there. If they are not, the file is moved out
           again and HA restarted again. It sends one packet to a made-up MAC to show sending works; it sends
           nothing to the laptop.
--rollback moves the file into ranr_backup, restarts HA and takes the switch out of HA's list of entities.

HA's own rules used here: `wake_on_lan:` is read only at start-up, so a restart is needed. HA fetches the library
it pins for this (wakeonlan) from the Python package index the first time, if it is not already there.
It never deletes a file, never touches configuration.yaml and never prints the token. Lines before the last one are
diagnostics; the last line is `RESULT: ...` (185 characters).
"""
import argparse
import asyncio
import contextlib
import datetime as dt
import hashlib
import importlib.metadata
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

TAG = "053-wakeonlan"
DIAG = f"diag=work/{TAG}.diag"
MAC = "F8:3D:C6:00:74:C0"                                   # the laptop's Wi-Fi adapter
BROADCAST = "192.168.86.255"                                # everyone on the home network
TEST_MAC = "02:00:00:00:00:01"                              # nobody's: proves a packet can be sent, wakes nothing
OURS = "packages/ranr_wol.yaml"
RECORD_REL = f"ranr_backup/{TAG}.installed.json"
ENTITY = "switch.nlaptop_wake"
MARKER = "sensor.ranr_wol_before_restart"                   # set over the API, so it is gone after a restart
ASSISTANTS = ["conversation", "cloud.alexa", "cloud.google_assistant"]
ALREADY = r"(?m)^[ \t]*(?:wake_on_lan[ \t]*:|(?:-[ \t]*)?platform:[ \t]*['\"]?wake_on_lan\b)"
LOG_WORDS = ("wake_on_lan", "wakeonlan", "wake on lan", "ranr_wol", "nlaptop")


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: take our file out again."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def yaml_text() -> str:
    if not re.fullmatch(r"[0-9A-F][02468ACE](?::[0-9A-F]{2}){5}", MAC) or MAC == "00:00:00:00:00:00":
        raise Refused("the MAC address in this package is not a valid one")
    return (f"# RANR package {TAG}. Remove it with: bash ~/puller/work/pkg-{TAG}.sh rollback\n"
            "wake_on_lan:\n\n"
            "switch:\n"
            "  - platform: wake_on_lan\n"
            "    name: Nlaptop wake\n"
            f'    mac: "{MAC}"\n'
            f'    broadcast_address: "{BROADCAST}"\n')


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler({})).open

    def req(self, path, body=None, timeout=120):
        data = None if body is None else json.dumps(body).encode()
        headers = {"Authorization": "Bearer " + self.token, "Content-Type": "application/json"}
        with self.open(urllib.request.Request(self.url + path, data=data, headers=headers), timeout=timeout) as r:
            return json.loads(r.read() or b"null")

    def state(self, entity_id):
        """The state object, or None when HA has no such entity."""
        try:
            return self.req(f"/api/states/{entity_id}")
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            raise

    def action_there(self) -> bool:
        return any(d["domain"] == "wake_on_lan" and "send_magic_packet" in d["services"]
                   for d in self.req("/api/services"))

    def ws(self, message: dict):
        """(ok, result) for one websocket command."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession(trust_env=False) as session:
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
                            return bool(reply.get("success")), reply.get("result")

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())


def poll(test, seconds: float, pause: float = 2):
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


# ------------------------------------------------------------------------------------------ files
def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def load_record(cfg: pathlib.Path) -> dict:
    path = cfg / RECORD_REL
    return json.loads(path.read_text()) if path.exists() else {}


def archive(cfg: pathlib.Path, rels, arch: pathlib.Path) -> None:
    """Move our files into ranr_backup (never delete)."""
    for rel in rels:
        if (cfg / rel).exists():
            (arch / rel).parent.mkdir(parents=True, exist_ok=True)
            os.replace(cfg / rel, arch / rel)


def config_report(cfg: pathlib.Path, hass: str):
    """{(kind, domain, message)} of HA's own errors and warnings, or None if its check could not judge."""
    r = subprocess.run([hass, "--script", "check_config", "-c", str(cfg), "--json"],
                       capture_output=True, text=True, timeout=900)
    start = re.search(r"(?m)^\{$", r.stdout)
    if not start or "Fatal error while loading config" in r.stdout:
        return None
    try:
        data = json.JSONDecoder().raw_decode(r.stdout, start.start())[0]
        return {(kind, domain, item) for kind in ("errors", "warnings")
                for domain, items in data[kind].items() for item in items if isinstance(item, str)}
    except (ValueError, KeyError, AttributeError, TypeError):
        return None


def prerequisites(cfg: pathlib.Path, record: dict) -> None:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$",
                                           conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    dest = cfg / OURS
    if dest.exists() and dest.read_bytes() != yaml_text().encode() and record.get("sha") != sha(dest.read_bytes()):
        raise Refused(f"{OURS} exists and is not ours")
    for f in [*cfg.glob("*.yaml"), *cfg.glob("packages/**/*.yaml")]:
        if f != dest and re.search(ALREADY, f.read_text(errors="replace")):
            raise Refused(f"wake_on_lan is already set up in {f.name}")


# ------------------------------------------------------------------------------------------ Home Assistant
def wol_entries(ha: HA) -> list:
    """HA's list entries for Wake on LAN switches made from a YAML file (ours is one; UI-made ones are left out)."""
    ok, rows = ha.ws({"type": "config/entity_registry/list"})
    if not ok:
        raise ConnectionError("entity list")
    return [e for e in rows if e.get("platform") == "wake_on_lan" and not e.get("config_entry_id")
            and e.get("entity_id", "").startswith("switch.")]


def our_switch(ha: HA):
    """The entity id of the switch carrying the laptop's MAC (it may have been renamed), or None."""
    return next((e["entity_id"] for e in wol_entries(ha) if e.get("unique_id") == MAC.lower()), None)


def switch_there(ha: HA) -> bool:
    ident = our_switch(ha)
    state = ha.state(ident) if ident else None
    return bool(state) and state["state"] != "unavailable"


def forget(ha: HA, ids) -> None:
    """Take switches we made out of HA's list, so no ghost holds the name."""
    for ident in ids:
        ok, _ = ha.ws({"type": "config/entity_registry/remove", "entity_id": ident})
        diag("forget", ident, "ok" if ok else "refused")


def restart(ha: HA, wait: float) -> str:
    """Restart HA and wait for the new one. 'back', or why not."""
    valid = ha.req("/api/config/core/check_config", {}) or {}
    if valid.get("result") != "valid":
        diag("check_config", str(valid.get("errors"))[:300])
        return "HA's config check fails, so it would not restart"
    ha.req(f"/api/states/{MARKER}", {"state": "waiting"})
    diag("restart requested", stamp())
    try:
        ha.req("/api/services/homeassistant/restart", {})
    except urllib.error.HTTPError as e:
        return f"HA refused to restart ({e.code})"
    except OSError:
        pass                                                # it can hang up while going down

    def new_one():
        return ha.state(MARKER) is None and ha.req("/api/config").get("state") == "RUNNING"

    if poll(new_one, wait):
        diag("back", stamp())
        # the puller's report automation must be loaded, or the report sent next is dropped
        poll(lambda: any(s["attributes"].get("friendly_name") == "RANR puller report" and s["state"] == "on"
                         for s in ha.req("/api/states")), min(wait, 120))
        return "back"
    still_old = False
    with contextlib.suppress(Exception):
        still_old = ha.state(MARKER) is not None
    return "HA did not restart" if still_old else "HA did not come back in time"


def test_packet(ha: HA) -> str:
    try:
        ha.req("/api/services/wake_on_lan/send_magic_packet", {"mac": TEST_MAC, "broadcast_address": BROADCAST})
        return "ok"
    except Exception as e:
        diag("test packet", type(e).__name__)
        return "failed"


def hide_from_voice(ha: HA) -> str:
    """Waking a laptop is not for voice assistants unless somebody turns that on."""
    try:
        ok, _ = ha.ws({"type": "homeassistant/expose_entity", "assistants": ASSISTANTS,
                       "entity_ids": [our_switch(ha)], "should_expose": False})
    except Exception as e:
        diag("voice", type(e).__name__)
        ok = False
    return "off" if ok else "UNSET"


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since this run began that name Wake on LAN. HA keeps at most 50 rows, so a full log cannot
    prove there were none: then the count carries a +. Only "0" is clean."""
    try:
        ok, rows = ha.ws({"type": "system_log/list"})
        ours = 0
        for r in rows:
            blob = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since \
                    and any(w in blob for w in LOG_WORDS):
                ours += 1
                diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        return f"{ours}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


# ------------------------------------------------------------------------------------------ the two modes
def undo(cfg: pathlib.Path, ha: HA, wait: float, known: set, restarted: bool) -> str:
    """Take our file out again; restart only if HA runs with it. `known`: switches that were there before."""
    arch = cfg / "ranr_backup" / f"{TAG}-undone-{stamp()}"
    archive(cfg, (OURS, RECORD_REL), arch)
    none_needed = "no second restart needed" if restarted else "no restart"
    try:
        made = [e["entity_id"] for e in wol_entries(ha) if e["entity_id"] not in known]
        loaded = ha.action_there() or bool(made)
        if not loaded:
            return none_needed
        state = restart(ha, wait)
        if state != "back":
            return f"file moved out but {state}; restart HA"
        forget(ha, made)
    except Exception as e:
        diag("undo", type(e).__name__)
        return "file moved out; restart HA"
    return "HA restarted again"


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    record = load_record(cfg)
    text = yaml_text().encode()
    prerequisites(cfg, record)
    try:
        diag("library wakeonlan", importlib.metadata.version("wakeonlan"), "already here")
    except importlib.metadata.PackageNotFoundError:
        diag("library wakeonlan not here; HA fetches its pinned copy")
    dest = cfg / OURS
    write = not dest.exists() or dest.read_bytes() != text
    before = None
    if write:
        before = config_report(cfg, args.hass)
        if before is None:
            raise Refused("HA's config check could not run")
    had = record.get("had_action", ha.action_there() and write)
    mine = our_switch(ha)
    if mine != ENTITY and ha.state(ENTITY) is not None:
        raise Refused(f"{ENTITY} is already taken by something else")
    known = {e["entity_id"] for e in wol_entries(ha)}
    restarted = False

    try:
        if write:
            (cfg / RECORD_REL).parent.mkdir(parents=True, exist_ok=True)
            (cfg / RECORD_REL).write_text(json.dumps({"sha": sha(text), "had_action": had}))
            dest.write_bytes(text)
            dest.chmod(0o644)
            after = config_report(cfg, args.hass)
            if after is None:
                raise Undo("HA's config check stopped working")
            if after - before:
                for row in sorted(after - before):
                    diag("config", *[str(x)[:200] for x in row])
                raise Undo("HA config check: new problem in " + ",".join(sorted({d for _, d, _ in after - before})))
        if write or not (ha.action_there() and switch_there(ha)):
            state = restart(ha, args.wait)
            if state != "back":
                raise Undo(state)
            restarted = True
        action = poll(ha.action_there, 90)
        if not action:
            raise Undo("the action is missing after the restart")
        if not poll(lambda: switch_there(ha), 90):
            raise Undo("the switch is missing or has another MAC")
    except BaseException as e:
        why = str(e) if isinstance(e, Undo) else type(e).__name__[:40]
        return f"WAKE UNDONE: {why}; {undo(cfg, ha, args.wait, known, restarted)}; {DIAG}"

    sent = test_packet(ha)
    voice = hide_from_voice(ha)
    logerr = log_errors(ha, since)
    good = logerr == "0" and sent == "ok" and voice == "off"
    line = f"WAKE {'OK' if good else 'CHECK'} LOGERR={logerr} svc=present mac=set"
    if good:
        return line
    return f"{line} send={sent} voice={voice}; {DIAG}"


def rollback(args, cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    record = load_record(cfg)
    if not record:
        return "WAKE NOTHING TO ROLL BACK; nothing changed"
    arch = cfg / "ranr_backup" / f"{TAG}-rolledback-{stamp()}"
    archive(cfg, (OURS,), arch)
    try:
        loaded = ha.action_there() or our_switch(ha) is not None
    except Exception:
        return f"WAKE ROLLBACK: file moved out, HA did not answer; restart HA, then run rollback again; {DIAG}"
    if loaded:
        state = restart(ha, args.wait)
        if state != "back":
            return f"WAKE ROLLBACK: file moved out but {state}; restart HA, then run rollback again; {DIAG}"
    mine = [e["entity_id"] for e in wol_entries(ha) if e.get("unique_id") == MAC.lower()]
    forget(ha, mine)
    there = ha.action_there()
    action = "kept" if there and record.get("had_action") else "STILL-THERE" if there else "gone"
    left = our_switch(ha) is not None or any(ha.state(i) is not None for i in mine)
    switch = "STILL-THERE" if left else "gone"
    logerr = log_errors(ha, since)
    good = logerr == "0" and switch == "gone" and action != "STILL-THERE"
    if switch == "gone" and action != "STILL-THERE":
        archive(cfg, (RECORD_REL,), arch)
    line = f"WAKE {'ROLLED BACK' if good else 'CHECK rollback:'} LOGERR={logerr} svc={action} switch={switch}"
    return line if good else f"{line}; {DIAG}"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--hass", default="/opt/havenv312/bin/hass")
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
        try:
            info = ha.req("/api/config")
        except Exception:
            raise Refused("the local HA API did not answer")
        if info.get("state") != "RUNNING" or info.get("recovery_mode") or info.get("safe_mode"):
            raise Refused("HA is not fully running (starting, recovery or safe mode)")
        result = rollback(args, cfg, ha) if args.rollback else install(args, cfg, ha)
    except Refused as e:
        result, code = f"WAKE STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"WAKE FAILED: {type(e).__name__}; run it again or roll back; {DIAG}", 1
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
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/wol.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: WAKE FAILED: no result line; diag=work/053-wakeonlan.diag" ;;
esac
puller_report "053-wakeonlan" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 053 done"
