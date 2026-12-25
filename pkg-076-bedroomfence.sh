#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 076-bedroomfence: take the Bedroom speaker off HA's Cast list too (extends 054-rainfence).
# Refuses unless the live list is exactly the four that 054 left. Copies the Cast entry to ranr_backup first.
# Never restarts Home Assistant, never deletes. Self-contained.
# ACCEPTED EFFECT after the restart: Home Assistant cannot reach the Bedroom speaker at all.
# OWED AFTER IT: one restart of Home Assistant, with the Bedroom rain off, then: check.
# Do not run pkg-054-rainfence.sh after this: its default mode puts the speaker back. Undo this one first.
# Source and notes: RANR repo, muse/workers/code/outbox/0079-bedroom-fence.md.
# In Termux on the phone:  bash ~/puller/work/pkg-076-bedroomfence.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-076-bedroomfence.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-076-bedroomfence"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/076-bedroomfence.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "076-bedroomfence" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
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
cat > "$STAGE/bedroomfence.py" <<'RANR_EOF'
"""Keep Home Assistant's Cast integration off the Bedroom speaker too (extends package 054).

Cast's "Allowed UUIDs" is an ALLOW list: HA connects only to the UUIDs on it. Package 054 left four on it. This takes
the Bedroom speaker off, and only that: it refuses unless the live list is exactly those four.

    printf %s "$TOKEN" | python bedroomfence.py [--check | --rollback]

A speaker group is reached only if its own UUID is on the list. The four are single devices, so a list that holds a
group is a changed list: it is named in the STOP line and nothing is touched. Groups that are off the list are already
fenced, whoever their members are.

It changes the Cast entry only, through HA's own options flow. Nothing disconnects until HA restarts, and that restart
is a separate step: do it with the Bedroom rain off, because HA closes its link to the speaker as it goes down.

--check reads only what its verdict needs: the Cast entry in .storage, the one speaker's state, and HA's log. It is OK
when the list is the intended three, no Cast errors are logged, and HA shows the speaker as `restored` (HA no longer
provides it; a speaker that is merely offline does not count).
"""
import json
import pathlib
import time
import urllib.error

from common import Refused, diag, fp, load_json, log_errors, run, save_json, stamp

LABEL = "076-bedroomfence"
# fingerprints only: this file goes to a public repo
ENTRY = "__FP_d7b8eb457b46e9b939e91521__"                 # the Cast config entry
BEDROOM = "__FP_dc9869304c1e47c6c9534aa9__"
STAY = {
    "__FP_65b0e1a8ffd418412911c880__",                    # kitchen display
    "__FP_006227579da3ede42e8de497__",                    # living room display
    "__FP_6cda82b326ac192c324ef7b6__",                    # living area TV
}
SPEAKER = "media_player.bedroom_speaker"
GROUP_MODEL = "Google Cast Group"
RECORD = "ranr_backup/bedroomfence.installed.json"
LOG_WORDS = ("components.cast", "components/cast", "pychromecast")


def entry_of(cfg: pathlib.Path) -> dict:
    entries = load_json(cfg / ".storage" / "core.config_entries", {"data": {"entries": []}})["data"]["entries"]
    cast = [e for e in entries if e.get("domain") == "cast" and not e.get("disabled_by")]
    if len(cast) != 1:
        raise Refused(f"expected one enabled Cast entry, found {len(cast)}")
    if fp(cast[0]["entry_id"]) != ENTRY:
        raise Refused("this is not the Cast entry that 054 fenced")
    return cast[0]


def cast_devices(ha) -> dict:
    """{uuid as HA's filter compares it: (entity_id, is a group)} for every Cast media player in HA's registry."""
    models = {d["id"]: d.get("model") for d in ha.ws("config/device_registry/list")}
    out = {}
    for e in ha.ws("config/entity_registry/list"):
        if e.get("platform") == "cast" and e["entity_id"].startswith("media_player."):
            uid = ha.ws("config/entity_registry/get", entity_id=e["entity_id"]).get("unique_id")
            out[uid] = (e["entity_id"], models.get(e.get("device_id")) == GROUP_MODEL)
    return out


def shape(listed: list) -> str:
    """"four" as 054 left it, "three" as this package leaves it, or "other"."""
    prints = [fp(u) for u in listed]
    if len(prints) == len(set(prints)):
        if set(prints) == STAY | {BEDROOM}:
            return "four"
        if set(prints) == STAY:
            return "three"
    return "other"


def seen(listed: list, devices: dict) -> str:
    """keep=, bedroom= and groups-on-list= of a list."""
    groups = sum(devices.get(u, ("", False))[1] for u in listed)
    there = "in" if BEDROOM in map(fp, listed) else "absent"
    return f"keep={len(listed)} bedroom={there} groups-on-list={groups}"


def drift(listed: list, devices: dict) -> str:
    groups = [devices[u][0].split(".")[1] for u in listed if devices.get(u, ("", False))[1]]
    unknown = sum(u not in devices for u in listed)
    there = "in" if BEDROOM in map(fp, listed) else "absent"
    return (f"keep={len(listed)} bedroom={there}" + (f" unknown={unknown}" if unknown else "")
            + (f" groups={','.join(groups)}" if groups else ""))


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
        return {k: out.get(k) or [] for k in ("known_hosts", "uuid", "ignore_cec")}
    finally:
        ha.raw(f"/api/config/config_entries/options/flow/{flow['flow_id']}", method="DELETE")


def submit(ha, entry_id: str, options: dict) -> None:
    flow = ha.post("/api/config/config_entries/options/flow", {"handler": entry_id})
    done = ha.post(f"/api/config/config_entries/options/flow/{flow['flow_id']}",
                   {"known_hosts": options["known_hosts"],
                    "more_options": {"uuid": options["uuid"], "ignore_cec": options["ignore_cec"]}})
    if done.get("type") != "create_entry":
        diag("flow", done.get("type"), done.get("errors"))
        raise Refused("HA did not accept the new Cast options")


def change(ha, entry_id: str, before: dict, listed: list) -> bool:
    """Write the new list and read it back. When HA holds anything else, the old options go back."""
    after = {**before, "uuid": listed}
    submit(ha, entry_id, after)
    if read_options(ha, entry_id) == after:
        return True
    submit(ha, entry_id, before)
    diag("read-back", "differed", "restored" if read_options(ha, entry_id) == before else "NOT restored")
    return False


def install(args, cfg: pathlib.Path, ha) -> str:
    ha.need_admin()
    entry = entry_of(cfg)
    now = read_options(ha, entry["entry_id"])             # the live entry, read at apply time
    listed = now["uuid"]
    devices = cast_devices(ha)
    if shape(listed) != "four":
        raise Refused(f"keep list is not the expected 4 ({drift(listed, devices)})")
    [bedroom] = [u for u in listed if fp(u) == BEDROOM]
    if devices.get(bedroom, ("",))[0] != SPEAKER:
        raise Refused(f"the speaker to fence is not {SPEAKER} in HA")
    if any(devices.get(u, ("", False))[1] for u in listed):
        raise Refused(f"keep list is not the expected 4 ({drift(listed, devices)})")
    for uid, (entity, group) in devices.items():
        if group:
            diag("group", entity, "off the list")         # a group off the list is never connected
    keep = [u for u in listed if u != bedroom]

    since = time.time()
    save_json(cfg / "ranr_backup" / f"{LABEL}-{stamp()}" / "cast_entry.json", {"entry": entry, "live": now})
    save_json(cfg / RECORD, {"entry_id": entry["entry_id"], "previous": now, "keep": keep, "at": since})
    if not change(ha, entry["entry_id"], now, keep):
        return "FAILED: HA did not keep the new list, old list back was tried; run check"
    logerr = log_errors(ha, since, LOG_WORDS)
    return (f"{'OK' if logerr == '0' else 'CHECK'} LOGERR={logerr} {seen(keep, devices)}; "
            "restart OWED (rain off), then check")


def read(what: str, fn):
    """One read check cannot do without. A failure says which one, by type only."""
    try:
        return fn()
    except Refused:
        raise
    except Exception as e:
        raise Refused(f"check could not read {what} ({type(e).__name__})")


def speaker_attributes(ha) -> dict:
    try:
        return ha.get(f"/api/states/{SPEAKER}")["attributes"]
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise
        return {}                                         # HA has no state for it at all: that is not `restored`


def old_reads(ha, cfg: pathlib.Path, entry_id: str) -> None:
    """DIAG only: try what the first check also read, to name its 26/12 JSONDecodeError. Never changes the verdict.

    The options flow is opened and closed without saving. Only sizes and positions are printed, never content.
    """
    for name, fn in (("record", lambda: load_json(cfg / RECORD, {})),
                     ("options", lambda: read_options(ha, entry_id)),
                     ("registry", lambda: cast_devices(ha)),
                     ("states-all", ha.states)):
        try:
            fn()
            diag("old-read", name, "ok")
        except Exception as e:
            where = (f"len {len(e.doc)} pos {e.pos}",) if isinstance(e, json.JSONDecodeError) else ()
            diag("old-read", name, type(e).__name__, *where)


def check(args, cfg: pathlib.Path, ha) -> str:
    entry = read("the Cast entry", lambda: entry_of(cfg))
    listed = read("the Cast entry", lambda: entry["data"]["uuid"])
    kind = shape(listed)
    attributes = read("the speaker state", lambda: speaker_attributes(ha))
    closed = attributes.get("restored") is True
    try:
        record = load_json(cfg / RECORD, {})
        since, undo = record.get("at", 0), shape(record.get("previous", {}).get("uuid", [])) == "four"
    except Exception as e:
        since, undo = 0, False                            # no time to count from: every Cast error counts
        diag("record", type(e).__name__)
    logerr = log_errors(ha, since, LOG_WORDS)
    if kind == "three":
        counted = seen(listed, {})                        # the three are known single speakers: no registry needed
    else:
        try:
            counted = seen(listed, cast_devices(ha))
        except Exception as e:
            diag("registry", type(e).__name__)
            counted = seen(listed, {}).rsplit("=", 1)[0] + "=?"
    verdict = ({"four": "NOT-FENCED", "other": "DRIFT"}.get(kind)
               or ("BAD" if logerr != "0" else "OK" if closed else "OPEN"))
    old_reads(ha, cfg, entry["entry_id"])
    bad_undo = "; rollback-record=BAD" if kind == "three" and not undo else ""
    return f"CHECK {verdict} LOGERR={logerr} {counted} ha-link={'closed' if closed else 'open'}{bad_undo}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    ha.need_admin()
    entry = entry_of(cfg)
    now = read_options(ha, entry["entry_id"])
    kind = shape(now["uuid"])
    if kind == "four":
        return "NOTHING TO ROLL BACK: the list already holds the 4"
    previous = load_json(cfg / RECORD, {}).get("previous")
    if not previous or shape(previous["uuid"]) != "four":
        raise Refused("no record of this package's change")
    devices = cast_devices(ha)
    if kind != "three":
        raise Refused(f"the list changed since this package ({drift(now['uuid'], devices)})")
    since = time.time()
    if not change(ha, entry["entry_id"], now, previous["uuid"]):
        return "FAILED: HA did not keep the 4-item list; run check"
    save_json(cfg / RECORD, {})
    logerr = log_errors(ha, since, LOG_WORDS)
    return f"ROLLED BACK LOGERR={logerr} {seen(previous['uuid'], devices)}; restart OWED"


def main(argv=None) -> int:
    return run(LABEL, {"": install, "check": check, "rollback": rollback}, offline=(), argv=argv)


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
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/bedroomfence.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 076-bedroomfence FAILED: no result line (stopped or timed out); diag=work/076-bedroomfence.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "076-bedroomfence" "$LAST" "$SELF_SHA"
echo "package 076-bedroomfence done"
