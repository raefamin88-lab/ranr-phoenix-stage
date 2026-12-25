#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 054-rainfence: Keep HA's Cast off the night-sound speakers (allow list of the other devices).
# Never restarts Home Assistant, never deletes. Self-contained.
# ACCEPTED EFFECT after the restart: Home Assistant cannot reach the three night-sound speakers at all. Its bedtime
# and wake-up scripts (rain start and stop included) and any tile for these speakers stop working on them.
# Source and notes: RANR repo, muse/workers/code/outbox/0060-dashboard-finish.md.
# In Termux on the phone:  bash ~/puller/work/pkg-054-rainfence.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-054-rainfence.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-054-rainfence"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/054-rainfence.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "054-rainfence" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/common.py" <<'RANR_EOF'
"""Shared by every installer in this set. Runs inside the Debian proot with HA's own Python.

No installer restarts Home Assistant, deletes a file, or prints a token, an address or a config line. A file that
goes out is moved into ranr_backup. Lines before the last one are diagnostics; the last line is `RESULT: ...`.
"""
import argparse
import asyncio
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: put things back."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fp(value: str) -> str:
    return "__FP_" + sha(value.encode())[:24] + "__"


def resolve(text: str, ids) -> str:
    """Put the phone's real ids where the package has fingerprints."""
    wanted = set(re.findall(r"__FP_[0-9a-f]{24}__", text))
    for real in ids:
        mark = fp(real)
        if mark in wanted:
            text = text.replace(mark, real)
            wanted.discard(mark)
    if wanted:
        raise Refused(f"{len(wanted)} of the dashboard's entities are not in HA")
    return text


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def raw(self, path, auth=True, data=None, method=None) -> bytes:
        headers = {"Authorization": "Bearer " + self.token} if auth else {}
        body = None
        if data is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(data).encode()
        with self.open(urllib.request.Request(self.url + path, data=body, headers=headers, method=method), timeout=120) as r:
            return r.read()

    def get(self, path):
        return json.loads(self.raw(path) or b"null")

    def post(self, path, data):
        return json.loads(self.raw(path, data=data, method="POST") or b"null")

    def states(self) -> dict:
        return {s["entity_id"]: s for s in self.get("/api/states")}

    def ws_all(self, *messages):
        """One websocket session; (ok, result-or-error-code) for each message."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=64 * 1024 * 1024) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    out = []
                    for n, message in enumerate(messages, 1):
                        await sock.send_json({"id": n, **message})
                        while True:
                            reply = await sock.receive_json()
                            if reply.get("id") == n and reply.get("type") == "result":
                                break
                        ok = bool(reply.get("success"))
                        out.append((ok, reply.get("result") if ok else (reply.get("error") or {}).get("code")))
                    return out

        async def bounded():
            return await asyncio.wait_for(go(), 600)

        return asyncio.run(bounded())

    def ws(self, kind: str, **fields):
        """The result of one command; Refused when HA says no."""
        ok, result = self.ws_all({"type": kind, **fields})[0]
        if not ok:
            raise Refused(f"HA refused {kind} ({result})")
        return result

    def need_admin(self) -> None:
        if not (self.ws("auth/current_user") or {}).get("is_admin"):
            raise Refused("the local token is not an administrator's")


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


def judge_config(before, after) -> str:
    """OK, or BLIND when the check could not judge beforehand; Undo on anything new."""
    if before is None:
        return "BLIND"
    if after is None:
        raise Undo("HA config check stopped working")
    if after - before:
        for row in sorted(after - before):
            diag("config", *[str(x)[:200] for x in row])
        raise Undo("HA config check: new problem in " + ",".join(sorted({d for _, d, _ in after - before})))
    return "OK"


def log_errors(ha: HA, since: float, words) -> str:
    """Errors since the install that name this work. A full 50-row log cannot prove none: then "+"."""
    try:
        rows = ha.ws("system_log/list")
        bad = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since]
        ours = [r for r in bad if any(w in " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
                                      for w in words)]
        for r in ours:
            diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log rows", len(rows), "errors since install", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def served(ha: HA, url: str, want: bytes) -> bool:
    try:
        return ha.raw(url, auth=False) == want
    except urllib.error.URLError as e:
        diag("card-url", type(e).__name__, getattr(e, "code", ""))
        return False


def write(path: pathlib.Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".ranr-new")
    tmp.write_bytes(data)
    tmp.chmod(0o644)
    os.replace(tmp, path)


def archive(cfg: pathlib.Path, rels, label: str, copy: bool = False) -> pathlib.Path:
    """Move (or copy) files into ranr_backup/<label>-<stamp>/. Never deletes."""
    arch = cfg / "ranr_backup" / f"{label}-{stamp()}"
    for rel in rels:
        src = cfg / rel
        if not src.is_file():
            continue
        dest = arch / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        if copy:
            dest.write_bytes(src.read_bytes())
        else:
            os.replace(src, dest)
    return arch


def load_json(path: pathlib.Path, default):
    return json.loads(path.read_text()) if path.is_file() else default


def save_json(path: pathlib.Path, data) -> None:
    write(path, json.dumps(data, indent=1).encode())


def run(label: str, modes, offline=("rollback",), argv=None) -> int:
    """The command line every installer shares. modes = {name: f(args, cfg, ha) -> result text}; "" is install."""
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--hass", default="/opt/havenv312/bin/hass")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    group = ap.add_mutually_exclusive_group()
    for name in modes:
        if name:
            group.add_argument(f"--{name}", dest="mode", action="store_const", const=name)
    ap.set_defaults(mode="")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    diag_tail = f"diag=work/{label}.diag"
    code = 0
    diag("run", stamp(), "mode", args.mode or "install")
    try:
        ha = None
        if token:
            ha = HA(args.url, token)
            try:
                ha.get("/api/")
            except Exception:
                ha = None
        if ha is None and args.mode not in offline:
            raise Refused("the local HA API did not answer" if token else "no local HA token")
        result = modes[args.mode](args, cfg, ha)
    except Refused as e:
        result, code = f"STOP: {e}; nothing changed", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"FAILED: {type(e).__name__}", 1
    print(f"RESULT: {label.upper()} {result}; {diag_tail}"[:193], flush=True)
    return code
RANR_EOF
cat > "$STAGE/rainfence.py" <<'RANR_EOF'
"""Keep Home Assistant's Cast integration off the night-sound speakers.

Cast's "Allowed UUIDs" is an ALLOW list: HA connects only to the UUIDs on it (speaker groups, saved or temporary,
have UUIDs of their own, and the filter runs before HA joins one). So this writes a keep list: every Cast device HA
knows, except the three speakers and every saved speaker group (HA cannot tell which speakers a group holds, so no
group is kept). An empty list means "allow all" to HA, so it is refused.

    printf %s "$TOKEN" | python rainfence.py [--check | --rollback]

HA compares the list with the UUID written WITH dashes; the device registry shows it without. This script reads the
entity registry's unique_id, which is the dashed form.

Speaker groups: each night-sound speaker is asked (its own eureka_info page, read only) which groups hold it. A
group is kept only when all three answered, none of them names it, and the question demonstrably works (some other
speaker or the group itself names it). Otherwise the group is left off the list.

It changes the Cast options only, through HA's own options flow. Nothing disconnects until HA restarts: the person
running the house restarts it in the daytime with the night sounds off, then runs --check.
"""
import datetime as dt
import pathlib
import uuid

from common import Refused, diag, fp, load_json, run, save_json

SPEAKERS = ("media_player.kids_room_speaker", "media_player.middle_room_speaker", "media_player.hallway_display")
GROUP_MODEL = "Google Cast Group"
# fingerprints of the Cast inventory read from HA's device registry on 25/12 ~14:31
INVENTORY = {
    "__FP_e36a953fec2c34741b4bd932__",   # kids_room_speaker (night sounds)
    "__FP_92effa09827101737fb1e108__",   # middle_room_speaker (night sounds)
    "__FP_bfaf31114a5f357daed92426__",   # hallway_display (night sounds)
    "__FP_006227579da3ede42e8de497__",
    "__FP_65b0e1a8ffd418412911c880__",
    "__FP_6cda82b326ac192c324ef7b6__",
    "__FP_dc9869304c1e47c6c9534aa9__",
    "__FP_024c378a4d0fdd2c49a58cfa__",   # the one speaker group
}
RAIN = {
    "__FP_e36a953fec2c34741b4bd932__",
    "__FP_92effa09827101737fb1e108__",
    "__FP_bfaf31114a5f357daed92426__",
}
RECORD = "ranr_backup/rainfence.installed.json"
DAY = (7, 19)                                            # no Cast change between 7 pm and 7 am


def entry_of(cfg: pathlib.Path) -> dict:
    entries = load_json(cfg / ".storage" / "core.config_entries", {"data": {"entries": []}})["data"]["entries"]
    cast = [e for e in entries if e.get("domain") == "cast" and not e.get("disabled_by")]
    if len(cast) != 1:
        raise Refused(f"expected one enabled Cast entry, found {len(cast)}")
    return cast[0]


def cast_devices(ha) -> list:
    """[{entity_id, uuid, group}] for every Cast media player in HA's registry."""
    devices = {d["id"]: d for d in ha.ws("config/device_registry/list")}
    out = []
    for e in ha.ws("config/entity_registry/list"):
        if e.get("platform") == "cast" and e["entity_id"].startswith("media_player."):
            full = ha.ws("config/entity_registry/get", entity_id=e["entity_id"])
            model = (devices.get(e.get("device_id")) or {}).get("model")
            out.append({"entity_id": e["entity_id"], "uuid": full.get("unique_id"), "group": model == GROUP_MODEL})
    return out


def ask_groups(devices: list) -> dict:
    """{uuid: set of group uuids it says it belongs to} for every Cast device found on the network that answers."""
    import zeroconf
    from pychromecast import dial, discovery

    zconf = zeroconf.Zeroconf()
    try:
        found, browser = discovery.discover_chromecasts(timeout=20, zeroconf_instance=zconf)
        answers = {}
        for info in found:
            if info.cast_type == "group":
                continue
            status = dial.get_multizone_status(info.host, info.services, zconf, timeout=10)
            if status is not None:
                answers[str(info.uuid)] = {str(g.uuid) for g in status.groups if g.uuid}
        browser.stop_discovery()
        return answers
    finally:
        zconf.close()


def judge_group(group: str, rain: set, answers: dict):
    """(may it stay on the list, what was found)."""
    holds = sorted(r for r in rain if group in answers.get(r, ()))
    if holds:
        return False, f"has-rain({len(holds)}/3)"
    if not rain <= set(answers):
        return False, f"unknown(only {len(rain & set(answers))}/3 answered)"
    if not any(group in groups for groups in answers.values()):
        return False, "unknown(no speaker names it)"
    return True, "no-rain"


def plan(devices: list, ask=ask_groups) -> dict:
    """The keep list, and why each other device is left out. Refuses when the answer could not be trusted."""
    if any(not d["uuid"] for d in devices):
        raise Refused("a Cast device has no UUID")
    for d in devices:
        d["uuid"] = str(uuid.UUID(d["uuid"]))               # dashed, as HA's filter compares it
    by_print = {fp(d["uuid"]): d for d in devices}
    missing = RAIN - set(by_print)
    if missing:
        raise Refused(f"{len(missing)} of the 3 night-sound speakers are not in HA's Cast list, so nothing is fenced")
    rain = {by_print[m]["uuid"] for m in RAIN}
    if {d["entity_id"] for d in devices if d["uuid"] in rain} != set(SPEAKERS):
        raise Refused("the three speakers are no longer under the names they had, so check which they are first")
    groups = [d for d in devices if d["group"]]
    try:
        answers = ask(devices) if groups else {}
    except Exception as e:                                   # no answer is never permission to keep a group
        diag("membership-unread", type(e).__name__)
        answers = {}
    keep, words = set(), []
    for g in groups:
        ok, word = judge_group(g["uuid"], rain, answers)
        diag("group", g["entity_id"], word, "kept" if ok else "left off")
        words.append(word + (" kept" if ok else " left-out"))
        if ok:
            keep.add(g["uuid"])
    keep |= {d["uuid"] for d in devices if not d["group"] and d["uuid"] not in rain}
    if not keep:
        raise Refused("the keep list would be empty, which HA reads as allow everything")
    keep = sorted(keep)
    new = len(set(by_print) - INVENTORY)
    return {"keep": keep, "kept": sorted(d["entity_id"] for d in devices if d["uuid"] in keep),
            "fenced": sorted(d["entity_id"] for d in devices if d["uuid"] not in keep),
            "note": f"group={'+'.join(words) or 'none'}" + (f" new-devices={new}" if new else "")}


def read_options(ha, entry_id: str) -> dict:
    """What the options form would show now; the flow is closed again without saving."""
    flow = ha.post("/api/config/config_entries/options/flow", {"handler": entry_id})
    try:
        out = {}

        def walk(fields):
            for f in fields or []:
                walk(f.get("schema")) if f.get("type") == "expandable" else None
                described = f.get("description") or {}
                if "suggested_value" in described and f.get("type") != "expandable":
                    out[f["name"]] = described["suggested_value"]

        walk(flow.get("data_schema"))
        return out
    finally:
        ha.raw(f"/api/config/config_entries/options/flow/{flow['flow_id']}", method="DELETE")


def submit(ha, entry_id: str, known: list, uuids: list, cec: list) -> None:
    flow = ha.post("/api/config/config_entries/options/flow", {"handler": entry_id})
    done = ha.post(f"/api/config/config_entries/options/flow/{flow['flow_id']}",
                   {"known_hosts": known, "more_options": {"uuid": uuids, "ignore_cec": cec}})
    if done.get("type") != "create_entry":
        diag("flow", done.get("type"), done.get("errors"))
        raise Refused("HA did not accept the new Cast options")


def playing(states: dict) -> int:
    return sum(states.get(s, {}).get("state") in ("playing", "paused", "buffering") for s in SPEAKERS)


def install(args, cfg: pathlib.Path, ha) -> str:
    ha.need_admin()
    states = ha.states()
    hour = dt.datetime.now(__import__("zoneinfo").ZoneInfo(ha.get("/api/config")["time_zone"])).hour
    if not DAY[0] <= hour < DAY[1]:
        raise Refused("night rule: no Cast change between 7 pm and 7 am")
    entry = entry_of(cfg)
    p = plan(cast_devices(ha))
    diag("keep", *p["kept"])
    diag("fenced", *p["fenced"])
    now = read_options(ha, entry["entry_id"])
    known, current, cec = (now.get(k) or [] for k in ("known_hosts", "uuid", "ignore_cec"))
    record = load_json(cfg / RECORD, {})
    if sorted(current) == p["keep"]:
        return f"OK already fenced keep={len(p['keep'])} fenced={len(p['fenced'])} {p['note']} playing={playing(states)}"
    record.setdefault("previous", {"uuid": current, "known_hosts": known, "ignore_cec": cec})
    record.update(entry_id=entry["entry_id"], keep=p["keep"], fenced=p["fenced"])
    save_json(cfg / RECORD, record)                       # before the change, so it can always be undone
    submit(ha, entry["entry_id"], known, p["keep"], cec)
    if sorted(read_options(ha, entry["entry_id"]).get("uuid") or []) != p["keep"]:
        raise Refused("HA did not keep the new list")
    return (f"OK keep={len(p['keep'])} fenced={len(p['fenced'])} {p['note']} playing={playing(states)}; "
            "OWED restart, sounds off, then check")


def check(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("keep"):
        return "CHECK: not installed"
    now = read_options(ha, record["entry_id"])
    listed = "kept" if sorted(now.get("uuid") or []) == record["keep"] else "CHANGED"
    states = ha.states()
    alive = [e for e in record["fenced"] if e in states and states[e]["state"] != "unavailable"
             and not states[e]["attributes"].get("restored")]
    for e in alive:
        diag("still-live", e, states[e]["state"])
    ok = listed == "kept" and not alive
    return f"RESTART-CHECK {'OK' if ok else 'CHECK'} list={listed} still-connected={len(alive)}/{len(record['fenced'])}" + ("" if ok or listed != "kept" else " (restart HA first)")


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("previous"):
        return "NOTHING TO ROLL BACK"
    ha.need_admin()
    old = record["previous"]
    submit(ha, record["entry_id"], old["known_hosts"], old["uuid"], old["ignore_cec"])
    save_json(cfg / RECORD, {})
    return f"ROLLED BACK allow-list={len(old['uuid']) or 'all'}; OWED restart HA (daytime, night sounds off)"


def main(argv=None) -> int:
    return run("054-rainfence", {"": install, "check": check, "rollback": rollback}, offline=(), argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# a stuck run must never block the packages behind it: give up after 25 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/rainfence.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 054-rainfence FAILED: no result line (stopped or timed out); diag=work/054-rainfence.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
case "$LAST" in "HIDE OK "*) LAST=${LAST%; diag=*} ;; esac
puller_report "054-rainfence" "$LAST" "$SELF_SHA"
echo "package 054-rainfence done"
