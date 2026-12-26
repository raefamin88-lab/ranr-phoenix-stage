#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 071-s2d
# RANR Home Money and Me tabs (stage S2d), on top of package 048's money feeds.
# Lands ONLY when 048-fmoney is landed: its record, its exact files and its own OK LOGERR=0 line. Else STOP.
# Then: restart HA, then run the check. Only a check with LOGERR=0 records it as landed, with this file's sha.
# Never restarts Home Assistant, never deletes. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0073-money-s2d-cutover.md
# In Termux on the phone:  bash ~/puller/work/pkg-071-s2d.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$0" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-071-s2d"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/071-s2d.diag"
WORD=""
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "071-s2d" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "id": "S2d",
 "label": "071-s2d",
 "version": "S2d-2",
 "kit": "K1",
 "files": {
  "www/ranr/ranr-home-mm.js": "ranr-home-mm.js",
  "dashboards/ranr_home_views/40_money.yaml": "40_money.yaml",
  "dashboards/ranr_home_views/50_me.yaml": "50_me.yaml",
  "packages/ranr_home_s2d.yaml": "ranr_home_s2d.yaml"
 },
 "paths": [
  "money",
  "me"
 ],
 "needs": [
  "sensor.ranr_feed_balances",
  "sensor.ranr_feed_bills",
  "sensor.ranr_feed_debts",
  "sensor.ranr_money_balances",
  "sensor.ranr_money_bills",
  "sensor.ranr_money_debts"
 ],
 "needs_why": "048-fmoney's sensors are not all there",
 "f048": {
  "files": {
   "dashboards/ranr_f_money.yaml": "b69928f04ab6343f66ba0cfdafb2736edad3424298eb538d6e43236e1dd833fb",
   "packages/ranr_f_money.yaml": "053fd396607e4e3ec158b574f684187431932dd18d0ee596da37303d9669063a",
   "custom_templates/ranr_f_money.jinja": "6a03085e77da288acc0c7757da64a85f736c6adcf8a2af6a394c0059e1340cd9"
  },
  "sensors": [
   "sensor.ranr_feed_balances",
   "sensor.ranr_feed_bills",
   "sensor.ranr_feed_debts",
   "sensor.ranr_money_balances",
   "sensor.ranr_money_bills",
   "sensor.ranr_money_debts"
  ]
 }
}
RANR_EOF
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
cat > "$STAGE/install_view.py" <<'RANR_EOF'
"""RANR Home: add one tab stage (S2b House, S2c Today, S2d Me + Money) to the live S2a dashboard.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install_view.py [--config /opt/haconfig] [--check | --rollback]

The stage is described by stage.json beside this file. The first of these stages turns the one-file dashboard into
a folder of views (the Now view is carried over, its bottom bar swapped for the five-tab bar, and the original file
is kept in ranr_backup). Each stage then adds only its own view files, card module and package file, so they can
land in any order. --rollback takes this stage out again; taking out the last one puts the original file back.
S2b also files entities into rooms from the accepted name draft, only where an entity has no room yet.
"""
import json
import os
import pathlib
import re
import time

from common import (HA, Refused, Undo, archive, config_report, diag, fp, judge_config, load_json, log_errors, resolve,
                    run, save_json, served, sha, write)

HERE = pathlib.Path(__file__).resolve().parent
DASH = "dashboards/ranr_home.yaml"
VIEWS = "dashboards/ranr_home_views"
NOW = f"{VIEWS}/10_now.yaml"
KIT = "www/ranr/ranr-home-kit.js"
RECORD = "ranr_backup/dash.installed.json"
ORIGINAL = "ranr_backup/dash-original/ranr_home.yaml"
S2A_RECORD = "ranr_backup/S2a.installed.json"
SHELL = ("# RANR Home: one file per tab, in ranr_home_views/ (added from stage S2b on). The single-file original is\n"
         "# kept in ranr_backup/dash-original/.\n"
         "title: RANR Home\n"
         "views: !include_dir_list ranr_home_views\n")


def spec() -> dict:
    return json.loads((HERE / "stage.json").read_text())


def url_of(rel: str, version: str) -> str:
    return "/local/" + rel[len("www/"):] + "?v=" + version


def split_now(text: str) -> str:
    """The S2a dashboard's one view as its own file, with the five-tab bar."""
    head, mark, body = text.partition("\nviews:\n")
    lines = body.rstrip("\n").split("\n")
    if not mark or not lines[0].startswith("  - "):
        raise Refused("the dashboard file is not in the shape stage S2a left it")
    if any(x.startswith("  - ") for x in lines[1:]):
        raise Refused("the dashboard file already has more than one view")
    out = [lines[0][4:]]
    for line in lines[1:]:
        if line and not line.startswith("    "):
            raise Refused("the dashboard file is not in the shape stage S2a left it")
        out.append(line[4:])
    now = "\n".join(out) + "\n"
    if "type: custom:ranr-home-nav\n" not in now:
        raise Refused("the Now view has no bottom bar to swap")
    return now.replace("type: custom:ranr-home-nav\n", "type: custom:ranr-home-tabs\n")


def load_dashboard(cfg: pathlib.Path) -> list:
    from homeassistant.util.yaml import load_yaml_dict
    return load_yaml_dict(str(cfg / DASH)).get("views") or []


def gate(cfg: pathlib.Path, ha: HA, states: dict, stage: dict) -> None:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$", conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    if not (cfg / S2A_RECORD).is_file() or not (cfg / DASH).is_file():
        raise Refused("stage S2a is not in place")
    missing = [e for e in stage.get("needs", []) if e not in states]
    if missing:
        diag("missing", *missing)
        raise Refused(stage.get("needs_why", f"{len(missing)} sensors missing"))


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    stage = spec()
    name = stage["id"]
    states = ha.states()
    gate(cfg, ha, states, stage)
    record = load_json(cfg / RECORD, {"stages": {}, "shared": {}})
    mine = record["stages"].get(name, {}).get("files", {})

    wanted = {}
    for rel, src in stage["files"].items():
        data = (HERE / src).read_bytes()
        if rel.startswith(VIEWS):
            data = resolve(data.decode(), states).encode()
        wanted[rel] = data

    single = (cfg / DASH).read_text()
    convert = "!include_dir_list ranr_home_views" not in single
    shared = {}
    if convert:
        s2a = load_json(cfg / S2A_RECORD, {}).get("files", {})
        if s2a.get(DASH) != sha(single.encode()):
            raise Refused("the dashboard file was changed by hand since S2a")
        if (cfg / VIEWS).exists() and any((cfg / VIEWS).iterdir()):
            raise Refused("the views folder is already in use")
        shared[NOW] = split_now(single).encode()
        shared[DASH] = SHELL.encode()
    kit = (HERE / "ranr-home-kit.js").read_bytes()
    if (cfg / KIT).is_file() and (cfg / KIT).read_bytes() != kit:
        if record["shared"].get(KIT) != sha((cfg / KIT).read_bytes()):
            raise Refused(f"{KIT} exists and is not ours")
    shared[KIT] = kit

    writes = {}
    for rel, data in {**shared, **wanted}.items():
        dest = cfg / rel
        if dest.is_file() and dest.read_bytes() == data:
            continue
        known = mine.get(rel) if rel in wanted else record["shared"].get(rel)
        if dest.is_file() and rel != DASH and known != sha(dest.read_bytes()):
            raise Refused(f"{rel} exists and is not ours")
        writes[rel] = data

    since = record.get("installed_at") or time.time()
    checked = "OK"
    undo_label = f"{name}-undone"
    kept = archive(cfg, [r for r in writes if (cfg / r).is_file()], f"{name}-replaced", copy=True)
    fresh = [r for r in writes if not (cfg / r).is_file()]
    record_before = json.dumps(record)
    try:
        if writes:
            before = config_report(cfg, args.hass)
            if convert:
                write(cfg / ORIGINAL, single.encode())
                record["orig_sha"] = sha(single.encode())
            for rel, data in writes.items():
                write(cfg / rel, data)
            checked = judge_config(before, config_report(cfg, args.hass))
        views = load_dashboard(cfg)
        paths = [v.get("path") for v in views]
        if paths[:1] != ["now"] or any(p not in paths for p in stage["paths"]):
            raise Undo("the dashboard does not load with its tabs")
        if convert:
            from homeassistant.util.yaml import load_yaml_dict
            old = load_yaml_dict(str(cfg / ORIGINAL))["views"][0]
            new = json.loads(json.dumps(views[0]).replace('"custom:ranr-home-tabs"', '"custom:ranr-home-nav"'))
            if new != json.loads(json.dumps(old)):
                raise Undo("the Now tab changed while it was moved")
        for rel in [KIT, *[r for r in wanted if r.startswith("www/")]]:
            version = stage["kit"] if rel == KIT else stage["version"]
            if not served(ha, url_of(rel, version), (cfg / rel).read_bytes()):
                raise Undo("Home Assistant does not serve a card file")
    except BaseException as e:
        archive(cfg, fresh, undo_label)
        for rel in writes:
            if (kept / rel).is_file():
                write(cfg / rel, (kept / rel).read_bytes())
        if (cfg / DASH).is_file():
            os.utime(cfg / DASH)
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}; no restart"

    record = json.loads(record_before)
    record["installed_at"] = since
    if convert:
        record["orig_sha"] = sha(single.encode())
    record["shared"].update({rel: sha(data) for rel, data in shared.items()})
    record["stages"].setdefault(name, {})["files"] = {rel: sha(data) for rel, data in wanted.items()}
    record["stages"][name]["paths"] = stage["paths"]
    save_json(cfg / RECORD, record)
    os.utime(cfg / DASH)                                    # HA re-reads a YAML dashboard when this file's time moves

    extra = ""
    if stage.get("rooms"):
        try:
            extra = " " + file_rooms(cfg, ha, record)
        except Refused as e:
            extra = f" rooms=NOT-DONE({e})"
        except Exception as e:
            extra = f" rooms=FAILED({type(e).__name__})"
    verdict = "OK" if checked == "OK" and "NOT-DONE" not in extra and "FAILED" not in extra else "CHECK"
    return f"{verdict} chk={checked} files={len(wanted)}{extra}; OWED restart HA, then: check"


def file_rooms(cfg: pathlib.Path, ha: HA, record: dict) -> str:
    """Put entities with no room into the room the accepted name draft gives them. Never moves one that has a room."""
    ha.need_admin()
    draft = json.loads((HERE / "rooms.json").read_text())
    entities = ha.ws("config/entity_registry/list")
    devices = {d["id"]: d for d in ha.ws("config/device_registry/list")}
    areas = {fp(a["area_id"]): a["area_id"] for a in ha.ws("config/area_registry/list")}
    done = record.get("rooms", {})
    messages, todo, already, noarea = [], [], 0, 0
    for e in entities:
        mark = draft.get(fp(e["entity_id"]))
        if not mark:
            continue
        area = areas.get(mark)
        if not area:
            noarea += 1
        elif e.get("area_id") or (devices.get(e.get("device_id")) or {}).get("area_id"):
            already += 1
        else:
            todo.append((e["entity_id"], area))
            messages.append({"type": "config/entity_registry/update", "entity_id": e["entity_id"], "area_id": area})
    refused = 0
    if messages:
        for (entity_id, area), (ok, _) in zip(todo, ha.ws_all(*messages)):
            if ok:
                done[entity_id] = area
            else:
                refused += 1
    record["rooms"] = done
    save_json(cfg / RECORD, record)
    found = len(todo) + already + noarea
    diag("rooms draft", len(draft), "in registry", found, "assigned", len(todo) - refused, "had one", already,
         "area gone", noarea, "refused", refused)
    return f"rooms={len(todo) - refused}/{len(draft)} had={already} noreg={len(draft) - found}" + (f" refused={refused}" if refused else "")


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    stage = spec()
    record = load_json(cfg / RECORD, {"stages": {}, "shared": {}})
    mine = record["stages"].get(stage["id"])
    if not mine:
        return "CHECK: not installed"
    files = {**record["shared"], **mine["files"]}
    changed = [r for r, h in files.items() if not (cfg / r).is_file() or sha((cfg / r).read_bytes()) != h]
    for rel in changed:
        diag("changed", rel)
    config = ha.ws("lovelace/config", url_path="ranr-home", force=True)
    paths = [v.get("path") for v in config.get("views", [])]
    dash = "loaded" if all(p in paths for p in ["now", *stage["paths"]]) else "NOT-LOADED"
    page = ha.raw("/", auth=False).decode(errors="replace")
    modules = [r for r in mine["files"] if r.startswith("www/")]
    listed = "listed" if all(url_of(r, stage["version"]) in page for r in modules) else "NOT-LISTED"
    js = "served" if all((cfg / r).is_file() and served(ha, url_of(r, stage["version"]), (cfg / r).read_bytes()) for r in modules) else "NOT-SERVED"
    logerr = log_errors(ha, record.get("installed_at", 0), ("ranr_home", "ranr-home", "lovelace"))
    rooms = f" rooms={len(record.get('rooms', {}))}" if stage.get("rooms") else ""
    ok = not changed and dash == "loaded" and listed == "listed" and js == "served" and logerr == "0"
    return f"RESTART-CHECK {'OK' if ok else 'CHECK'} LOGERR={logerr} dash={dash} module={listed} js={js} changed={len(changed)} tabs={len(paths)}{rooms}"


def unfile_rooms(cfg: pathlib.Path, ha, record: dict) -> str:
    done = record.get("rooms", {})
    if not done:
        return ""
    if ha is None:
        return f" rooms=LEFT({len(done)}: HA not answering)"
    current = {e["entity_id"]: e.get("area_id") for e in ha.ws("config/entity_registry/list")}
    back = [e for e, area in done.items() if current.get(e) == area]      # one moved since by a person stays put
    if back:
        ha.ws_all(*[{"type": "config/entity_registry/update", "entity_id": e, "area_id": None} for e in back])
    record["rooms"] = {}
    return f" rooms-cleared={len(back)}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    stage = spec()
    record = load_json(cfg / RECORD, {"stages": {}, "shared": {}})
    mine = record["stages"].get(stage["id"])
    if not mine:
        return "NOTHING TO ROLL BACK"
    extra = unfile_rooms(cfg, ha, record) if stage.get("rooms") else ""
    record["stages"].pop(stage["id"])
    archive(cfg, mine["files"], f"{stage['id']}-rolledback")
    if not record["stages"]:
        original = cfg / ORIGINAL
        if original.is_file() and sha(original.read_bytes()) == record.get("orig_sha"):
            archive(cfg, [NOW, KIT], f"{stage['id']}-rolledback")
            write(cfg / DASH, original.read_bytes())
            record["shared"] = {}
            extra += " original=restored"
    if (cfg / DASH).is_file():
        os.utime(cfg / DASH)
    save_json(cfg / RECORD, record)
    return f"ROLLED BACK files={len(mine['files'])}{extra}; OWED restart HA"


def main(argv=None) -> int:
    return run(spec()["label"], {"": install, "check": check, "rollback": rollback}, argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
cat > "$STAGE/s2d.py" <<'RANR_EOF'
"""RANR Home package 071: the Money page (stage S2d: the Money and Me tabs) on top of package 048's money feeds.

    printf %s "$TOKEN" | python s2d.py [--config /opt/haconfig] [--check | --rollback]

install_view.py (the S2d installer, unchanged) places the files. This file adds three things around it:
1. It lands only on the real package 048: its install record, its three files with the exact bytes of the reviewed
   build, its own report line "F-MONEY OK LOGERR=0", and its sensors. The puller's "applied" marker is not used:
   a package that stopped and changed nothing has one too.
2. ranr_backup/071-s2d.landed.json carries the sha256 of this package file. "landed" turns true only when --check
   reads LOGERR=0, and goes back to false when a later check does not.
3. --rollback says STOP or FAILED when it cannot put everything back. It never says ROLLED BACK over a skipped restore.

The shell part leaves two small files beside this one: self.sha (its own sha256) and 048.line (the last result line
in package 048's diagnostics).
"""
import pathlib
import re
import time

import install_view as view
from common import Refused, archive, diag, load_json, log_errors, run, save_json, served, sha

HERE = pathlib.Path(__file__).resolve().parent
LABEL = "071-s2d"
LANDED = "ranr_backup/071-s2d.landed.json"
F_RECORD = "ranr_backup/F-MONEY.installed.json"
CUTOVER = "ranr_backup/cutover.installed.json"
LINE_048 = "RESULT: F-MONEY OK LOGERR=0 chk=OK "
WORDS = ("ranr_home", "ranr-home", "lovelace", "ranr_money", "ranr_f_money")


def part(name: str) -> str:
    path = HERE / name
    return path.read_text().strip() if path.is_file() else ""


def own_sha() -> str:
    value = part("self.sha")
    if not re.fullmatch("[0-9a-f]{64}", value):
        raise Refused("cannot read this package file's own sha")
    return value


def digest(path: pathlib.Path) -> str:
    return sha(path.read_bytes()) if path.is_file() else ""


def money_feeds(cfg: pathlib.Path, states: dict) -> None:
    """Refused unless package 048 is landed."""
    need = view.spec()["f048"]
    record = load_json(cfg / F_RECORD, None)
    if not record:
        raise Refused("048-fmoney is not landed (no install record)")
    if record.get("files") != need["files"]:
        raise Refused("048-fmoney on record is not the reviewed build")
    for rel, want in need["files"].items():
        if digest(cfg / rel) != want:
            diag("048 file", rel)
            raise Refused("a 048-fmoney file was changed or removed")
    if not part("048.line").startswith(LINE_048):
        diag("048 line", part("048.line")[:200] or "none")
        raise Refused("048-fmoney's own report is not F-MONEY OK LOGERR=0")
    gone = [e for e in need["sensors"] if states.get(e, {}).get("state", "unavailable") == "unavailable"]
    if gone:
        diag("missing", *gone)
        raise Refused("048-fmoney's sensors are not all there")


def retire(cfg: pathlib.Path) -> None:
    archive(cfg, [LANDED], "071-s2d-record")


def install(args, cfg: pathlib.Path, ha) -> str:
    mine = own_sha()
    if (load_json(cfg / CUTOVER, {}) or {}).get("sha"):
        raise Refused("062-cutover is applied; roll it back first")
    money_feeds(cfg, ha.states())
    old = load_json(cfg / LANDED, None)
    since = time.time()
    result = view.install(args, cfg, ha)
    if result.startswith("UNDONE"):
        return result
    files = load_json(cfg / view.RECORD, {})["stages"]["S2d"]["files"]
    logerr = log_errors(ha, since, WORDS)
    record = old if old and old.get("sha256") == mine and old.get("files") == files else {
        "package": LABEL, "sha256": mine, "installed_at": since, "files": files,
        "landed": False, "landed_at": None, "logerr": None}
    save_json(cfg / LANDED, record)
    verdict = "OK" if result.startswith("OK") and logerr == "0" else "CHECK"
    if record["landed"]:
        return f"{verdict} LOGERR={logerr} already in place and landed"
    checked = result.split()[1]                                # chk=OK or chk=BLIND
    return f"{verdict} LOGERR={logerr} {checked} files={len(files)}; NOT landed yet: restart HA, then: check"


def check(args, cfg: pathlib.Path, ha) -> str:
    stage = view.spec()
    record = load_json(cfg / LANDED, None)
    if not record:
        return "CHECK BAD: not installed"
    try:
        money_feeds(cfg, ha.states())
        feeds = "yes"
    except Refused as e:
        diag("048", str(e))
        feeds = "NO"
    same = "yes" if part("self.sha") == record["sha256"] else "OTHER"
    changed = [r for r, h in record["files"].items() if digest(cfg / r) != h]
    for rel in changed:
        diag("changed", rel)
    config = ha.ws("lovelace/config", url_path="ranr-home", force=True)
    paths = [v.get("path") for v in config.get("views", [])]
    dash = "loaded" if all(p in paths for p in ["now", *stage["paths"]]) else "NOT-LOADED"
    page = ha.raw("/", auth=False).decode(errors="replace")
    modules = [r for r in record["files"] if r.startswith("www/")]
    listed = "listed" if all(view.url_of(r, stage["version"]) in page for r in modules) else "NOT-LISTED"
    js = "served" if all((cfg / r).is_file() and served(ha, view.url_of(r, stage["version"]), (cfg / r).read_bytes())
                         for r in modules) else "NOT-SERVED"
    logerr = log_errors(ha, record["installed_at"], WORDS)
    ok = (feeds == "yes" and same == "yes" and not changed and dash == "loaded" and listed == "listed"
          and js == "served" and logerr == "0")
    record.update(landed=ok, landed_at=time.time() if ok else None, logerr=logerr)
    save_json(cfg / LANDED, record)
    if not ok:
        return (f"CHECK BAD LOGERR={logerr} NOT landed dash={dash} module={listed} js={js} changed={len(changed)} "
                f"048={feeds} sha={same}")
    states = ha.states()
    balances = states.get("sensor.ranr_feed_balances", {}).get("state", "MISSING")
    accounts = len(states.get("sensor.ranr_money_balances", {}).get("attributes", {}).get("accounts") or [])
    shown = accounts if balances == "Live" else "-"           # a count only: never a name or a figure
    return f"CHECK OK LOGERR=0 LANDED sha={record['sha256'][:8]} balances={balances} accounts={shown}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    if (load_json(cfg / CUTOVER, {}) or {}).get("sha"):
        raise Refused("roll back 062-cutover first")
    dash = load_json(cfg / view.RECORD, {"stages": {}, "shared": {}})
    mine = dash["stages"].get("S2d")
    if not mine:
        retire(cfg)
        return "NOTHING TO ROLL BACK"
    if list(dash["stages"]) == ["S2d"]:                       # the last tab stage also puts the one-file original back
        if digest(cfg / view.ORIGINAL) != dash.get("orig_sha"):
            raise Refused("rollback cannot restore the original dashboard (backup sha mismatch)")
    since = time.time()
    result = view.rollback(args, cfg, ha)
    left = [r for r in mine["files"] if (cfg / r).exists()]
    if left or "S2d" in load_json(cfg / view.RECORD, {"stages": {}})["stages"]:
        return "FAILED: rollback did not remove every S2d file"
    retire(cfg)
    logerr = "unread" if ha is None else log_errors(ha, since, WORDS)
    return f"ROLLED BACK LOGERR={logerr} {result.split('BACK ', 1)[-1]}"


def main(argv=None) -> int:
    return run(LABEL, {"": install, "check": check, "rollback": rollback}, argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
cat > "$STAGE/ranr-home-kit.js" <<'RANR_EOF'
/* RANR Home - shared kit for the House, Today, Money and Me tabs. Own code, no dependencies.
 * Colours and sizes: muse/design/DESIGN.md (the package lint checks this file against it).
 * Element: custom:ranr-home-tabs - the bottom bar (one button per view), with a "More" button that holds
 * Home Assistant's side menu and the top bar switch. Pure helpers are exported for the unit tests.
 */

export const KIT = 'K1';

export const UNUSABLE = [undefined, null, '', 'unavailable', 'unknown', 'none', 'None', 'no feed', 'No feed'];
export const FEED_STATES = ['Live', 'Stale', 'No feed', 'Error'];
export const usable = (e) => !!e && !UNUSABLE.includes(e.state);
export const esc = (t) => String(t == null ? '' : t).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
export const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
export const nameOf = (states, id) => {
  const e = states[id];
  return (e && e.attributes && e.attributes.friendly_name) || String(id).split('.').pop().replace(/_/g, ' ');
};
export const num = (e) => (usable(e) && Number.isFinite(Number(e.state)) ? Number(e.state) : null);

/** One freshness sensor as {state, since}. No sensor at all is "No feed". */
export function feed(states, id) {
  const e = id ? states[id] : null;
  if (!e) return { state: 'No feed', since: '' };
  return { state: FEED_STATES.includes(e.state) ? e.state : 'Error', since: (e.attributes || {}).stale_since || '' };
}

export function parts(ms, tz) {
  const f = new Intl.DateTimeFormat('en-AU', { timeZone: tz, weekday: 'short', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
  const p = {};
  for (const x of f.formatToParts(new Date(ms))) p[x.type] = x.value;
  p.h = Number(p.hour) % 24;
  p.key = `${p.year}-${p.month}-${p.day}`;
  return p;
}
export const timeText = (ms, tz) => { const p = parts(ms, tz); return `${((p.h + 11) % 12) + 1}:${p.minute} ${p.h < 12 ? 'am' : 'pm'}`; };
export const addDays = (key, n) => new Date(Date.parse(key + 'T00:00:00Z') + n * 86400000).toISOString().slice(0, 10);
const WEEK = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
export const dayLabel = (key) => `${WEEK[new Date(key + 'T00:00:00Z').getUTCDay()]} ${key.slice(8, 10)}/${key.slice(5, 7)}`;

/** The entities a person should see: in the registry view, not hidden, not a config or diagnostic one. */
export function shown(hass, id) {
  const r = hass.entities && hass.entities[id];
  return !r || (!r.hidden && !r.entity_category);
}
export const byDomain = (hass, domain) => Object.keys(hass.states).filter((id) => id.startsWith(domain + '.') && shown(hass, id)).sort();
export const byClass = (hass, domain, cls) => byDomain(hass, domain).filter((id) => (hass.states[id].attributes || {}).device_class === cls);

/** The area an entity is in: its own, else its device's. Read from Home Assistant, never guessed. */
export function areaOf(hass, id) {
  const r = hass.entities && hass.entities[id];
  if (!r) return null;
  if (r.area_id) return r.area_id;
  const d = r.device_id && hass.devices && hass.devices[r.device_id];
  return (d && d.area_id) || null;
}

/** Plugs that must never be switched from a screen. */
export const NEVER_TOGGLE = /never|zigbee|slzb|coordinator|radio|router|modem|server|nlaptop|phoenix|(^|[._])pc_/i;
const SWITCH_NOISE = /child_lock|do_not_disturb|ir_blaster|permit_join|cloud_|led_disabled|learn|beep/i;
export const plugs = (hass) => byDomain(hass, 'switch').filter((id) => !SWITCH_NOISE.test(id) && (/plug|strip|outlet/i.test(id) || (hass.states[id].attributes || {}).device_class === 'outlet'));
export const mayToggle = (id) => id.startsWith('switch.') && !NEVER_TOGGLE.test(id) && !SWITCH_NOISE.test(id);

export const lookOf = (state) => ({ Live: 'live', Stale: 'stale', 'No feed': 'nofeed', Error: 'error' }[state] || 'error');
export const row = (left, right, tone = 'plain', small = '') => `<div class="row tone-${tone}"><span><b>${esc(left)}</b>${small ? `<small>${esc(small)}</small>` : ''}</span><em>${esc(right)}</em></div>`;
export const actRow = (left, right, act, arg, tone = 'plain', small = '', hold = false) => `<button type="button" class="row act tone-${tone}" data-${hold ? 'hold' : 'act'}="${esc(act)}" data-arg="${esc(arg)}"><span><b>${esc(left)}</b>${small ? `<small>${esc(small)}</small>` : ''}</span><em>${esc(right)}</em></button>`;
export const tile = (o) => `<button type="button" class="glass tile tone-${o.tone || 'plain'} look-${o.look || 'live'}"${o.open ? ` data-open="${esc(o.open)}"` : ''}${o.act ? ` data-act="${esc(o.act)}" data-arg="${esc(o.arg || '')}"` : ''}><b>${esc(o.word)}</b><small>${esc(o.label)}</small></button>`;
export const dead = (state, note) => `<div class="dead look-${lookOf(state)}"><b>${esc(state)}</b>${note ? `<small>${esc(note)}</small>` : ''}</div>`;
export const head = (text, right = '') => `<div class="head"><b>${esc(text)}</b>${right ? `<small>${esc(right)}</small>` : ''}</div>`;

export const CSS = `
  :host{display:block;font-family:Roboto,system-ui,sans-serif;color:#F2F5F9}
  *{box-sizing:border-box}
  button{font:inherit;color:inherit;text-align:left;cursor:pointer;margin:0;-webkit-user-select:none;user-select:none}
  b{font-weight:600} small{display:block;font-size:14px;color:#B4BDCC;line-height:1.3}
  .tone-green{--c:#3DDC84}.tone-amber{--c:#FFB020}.tone-red{--c:#FF5C5C}.tone-grey{--c:#8A94A6}.tone-plain{--c:#F2F5F9}
  .tab{display:flex;flex-direction:column;gap:8px;padding:8px 12px 0}
  .glass{background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.14);border-radius:20px}
  .look-stale{background:rgba(120,130,150,.10);box-shadow:inset 4px 0 0 #FFB020}
  .look-nofeed{background:rgba(120,130,150,.08);border:1px dashed rgba(160,170,190,.45)}
  .look-error{box-shadow:inset 0 0 0 2px #FF5C5C}
  .grid{display:grid;grid-template-columns:1fr 1fr;gap:8px}
  .grid3{display:grid;grid-template-columns:1fr 1fr 1fr;gap:8px}
  .tile{min-height:60px;padding:8px 12px;width:100%;min-width:0;display:block}
  .tile b{display:block;font-size:16px;line-height:1.25;color:var(--c);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .head{display:flex;justify-content:space-between;align-items:baseline;gap:8px;padding:4px 4px 0}
  .head b{font-size:16px}
  .box{display:flex;flex-direction:column;gap:2px;padding:6px 8px}
  .row{display:flex;justify-content:space-between;align-items:center;gap:10px;min-height:48px;padding:4px 6px;border:0;border-bottom:1px solid rgba(225,225,225,.12);background:none;width:100%;border-left:3px solid var(--c)}
  .row span{min-width:0}.row em{font-style:normal;text-align:right;color:var(--c)}
  .row.tone-plain{border-left-color:transparent}
  .btn{min-height:48px;padding:0 14px;border-radius:20px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);text-align:center;font-weight:600;width:100%}
  .dead{padding:12px;border-radius:12px}
  .dead b{display:block}
  .note{padding:0 6px}
  .foot{font-size:14px;color:#8A94A6;text-align:center;min-height:18px}
  .back{position:fixed;inset:0;z-index:5;background:rgba(17,17,17,.8);display:flex;flex-direction:column;justify-content:flex-end}
  .sheet{background:rgba(22,28,54,.78);border:1px solid rgba(255,255,255,.14);border-radius:28px;max-height:calc(100% - 48px);overflow-y:auto;padding:12px 12px calc(12px + var(--safe-area-inset-bottom, 0px))}
  .sheet header{display:flex;justify-content:space-between;align-items:center;gap:8px;padding:0 4px 8px}
  .sheet header b{font-size:18px}
  .sheet header button{min-width:48px;min-height:48px;border-radius:20px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);text-align:center;padding:0 14px}
  .pop{display:flex;flex-direction:column;gap:6px;background:#1c1c1c;border-radius:12px;padding:8px 10px;color:#e1e1e1;font-size:16px}
  .pop small{color:#9b9b9b}
`;

const hasDom = typeof window !== 'undefined' && typeof document !== 'undefined' && typeof customElements !== 'undefined';
export const HOLD_MS = 700;

export function navigate(path, replace = false) {
  history[replace ? 'replaceState' : 'pushState'](null, '', path);
  window.dispatchEvent(new CustomEvent('location-changed', { detail: { replace } }));
}

const whenCore = () => Promise.race([customElements.whenDefined('home-assistant'), new Promise((r) => setTimeout(r, 10000))]);
export const defineOnce = (tag, cls) => { if (hasDom) whenCore().then(() => { if (!customElements.get(tag)) customElements.define(tag, cls); }); };

/** A tab card: draws `view()` and, when one is open, a sheet `sheet(name, arg)` over it.
 *  Taps: data-open="name:arg" opens a sheet, data-act="x" calls act(x, arg), data-hold="x" needs a long press. */
export const Card = hasDom ? class extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({ mode: 'open' });
    this._c = {};
    this._open = null;
    this.shadowRoot.addEventListener('click', (e) => this._click(e));
    this.shadowRoot.addEventListener('pointerdown', (e) => this._down(e));
    for (const ev of ['pointerup', 'pointercancel', 'pointerleave']) this.shadowRoot.addEventListener(ev, () => clearTimeout(this._holding));
  }

  setConfig(c) { this._c = c || {}; this._sig = ''; }
  set hass(h) { this._hass = h; this._update(); }
  getCardSize() { return 12; }
  connectedCallback() { this._timer = setInterval(() => this._update(), 5000); this._sig = ''; this._update(); }
  disconnectedCallback() { clearInterval(this._timer); clearTimeout(this._holding); this._open = null; }

  get tz() { return this._hass.config.time_zone; }
  get live() { return this._hass.connected !== false; }
  /** Every state change can matter here (tiles are found by domain), so the signature is the states object. */
  _update(force = false) {
    if (!this._hass) return;
    const sig = `${Math.floor(Date.now() / 30000)}|${this.live}`;
    if (!force && this._states === this._hass.states && sig === this._sig) return;
    this._states = this._hass.states;
    this._sig = sig;
    this._render();
  }

  _render() {
    let inner = '';
    let sheet = '';
    try {
      inner = this.view();
      if (this._open) {
        const s = this.sheet(this._open.name, this._open.arg);
        sheet = `<div class="back" data-close="1"><div class="sheet" role="dialog"><header><b>${esc(s.title)}</b><button type="button" data-close="1">Close</button></header><div class="pop">${s.body}</div></div></div>`;
      }
    } catch (e) {
      inner = `<div class="dead look-error"><b>Error</b><small>This tab could not be drawn.</small></div>`;
      console.error('ranr-home', e);
    }
    const scroll = this.shadowRoot.querySelector('.sheet');
    const top = scroll ? scroll.scrollTop : 0;
    this.shadowRoot.innerHTML = `<style>${CSS}</style><div class="tab">${inner}</div>${sheet}`;
    const after = this.shadowRoot.querySelector('.sheet');
    if (after) after.scrollTop = top;
  }

  _down(e) {
    const b = e.target.closest('[data-hold]');
    clearTimeout(this._holding);
    if (!b || !this.live) return;
    const { hold, arg } = b.dataset;
    this._holding = setTimeout(() => { this.act(hold, arg); this._update(true); }, HOLD_MS);
  }

  _click(e) {
    const t = e.target;
    if (t.dataset && t.dataset.close) { this._open = null; this._confirm = null; this._render(); return; }
    const o = t.closest('[data-open]');
    if (o) {
      const [name, ...rest] = o.dataset.open.split(':');
      this._open = { name, arg: rest.join(':') };
      this._confirm = null;
      this._render();
      return;
    }
    const a = t.closest('[data-act]');
    if (a && this.live) { this.act(a.dataset.act, a.dataset.arg); this._update(true); }
  }

  /** true when `key` has been tapped twice within five seconds: the "asks first" rule. */
  confirmed(key) {
    if (this._confirm === key) { clearTimeout(this._confirmTimer); this._confirm = null; return true; }
    this._confirm = key;
    clearTimeout(this._confirmTimer);
    this._confirmTimer = setTimeout(() => { this._confirm = null; this._update(true); }, 5000);
    return false;
  }

  call(domain, service, data) { return this._hass.callService(domain, service, data); }
  view() { return ''; }
  sheet() { return { title: 'Unknown', body: '' }; }
  act() {}
} : null;

/* ------------------------------------------------------------------ chassis: the bottom bar */

/** One button per view this person would get a tab for (no subviews, no hidden views). */
export function navTabs(views, prefix, path, userId) {
  if (!Array.isArray(views)) return [];
  const all = views.map((v, i) => ({ v: v || {}, i, seg: v && v.path ? String(v.path) : String(i) }));
  const here = String(path || '').slice(String(prefix || '').length).replace(/^\/+/, '').split('/')[0];
  const cur = here === '' ? all[0] : all.find((x) => x.seg === here || String(x.i) === here);
  const allowed = (v) => !v.subview && v.visible !== false && (!Array.isArray(v.visible) || v.visible.some((u) => u && u.user === userId));
  return all.filter((x) => allowed(x.v)).map((x) => ({ title: x.v.title || 'View ' + (x.i + 1), icon: x.v.icon || 'mdi:circle-small', path: prefix + '/' + x.seg, current: x === cur }));
}

const NAV_CSS = `
  :host{display:block;height:68px;font-family:Roboto,system-ui,sans-serif}
  .nav{position:fixed;left:0;right:0;bottom:0;z-index:3;display:flex;gap:4px;padding:6px 8px calc(6px + var(--safe-area-inset-bottom, 0px));background:#111111;border-top:1px solid rgba(255,255,255,.14)}
  button{flex:1 1 0;min-width:48px;min-height:52px;padding:2px 0;border-radius:20px;border:1px solid transparent;background:none;color:#B4BDCC;font:500 14px Roboto,system-ui,sans-serif;cursor:pointer;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px}
  button ha-icon{--mdc-icon-size:22px}
  button[aria-current=page]{color:#F2F5F9;border-color:#F2F5F9}
  button.more{flex:0 0 48px}
  .menu{position:fixed;right:8px;bottom:calc(76px + var(--safe-area-inset-bottom, 0px));z-index:4;display:flex;flex-direction:column;gap:6px;background:#111111;border:1px solid rgba(255,255,255,.14);border-radius:20px;padding:8px}
  .menu button{flex:none;min-width:180px;flex-direction:row;border-color:rgba(255,255,255,.14);background:rgba(255,255,255,.08)}
`;

if (hasDom) {
  const BAR_KEY = 'ranr_top_bar';
  const HIDE_ID = 'ranr-home-hide-top-bar';
  const HIDE_CSS = '.header{display:none !important}hui-view-container{--header-height:0px !important;padding-top:calc(var(--safe-area-inset-top, 0px) + var(--view-container-padding-top, 0px)) !important}';
  const navCards = new Set();
  const hiddenRoots = new Set();
  const huiRootOf = (el) => { let n = el; while (n && n.localName !== 'hui-root') n = n.parentNode || n.host; return n || null; };
  const barShown = () => { try { return sessionStorage.getItem(BAR_KEY) === 'show'; } catch (e) { return false; } };

  const applyTopBar = () => {
    const want = new Set();
    for (const card of navCards) {
      const root = card.isConnected ? huiRootOf(card) : null;
      if (root && !barShown() && card._c.hide_top_bar && !(root.lovelace && root.lovelace.editMode)) want.add(root);
    }
    let changed = false;
    for (const root of hiddenRoots) {
      if (want.has(root)) continue;
      const st = root.shadowRoot.getElementById(HIDE_ID);
      if (st) st.remove();
      hiddenRoots.delete(root);
      changed = true;
    }
    for (const root of want) {
      const sr = root.shadowRoot;
      if (!sr || !sr.querySelector('.header') || !sr.querySelector('hui-view-container')) continue;   // fail open
      if (!sr.getElementById(HIDE_ID)) {
        const st = document.createElement('style');
        st.id = HIDE_ID;
        st.textContent = HIDE_CSS;
        sr.appendChild(st);
        changed = true;
      }
      hiddenRoots.add(root);
    }
    if (changed) window.dispatchEvent(new Event('resize'));
  };
  const schedule = () => setTimeout(applyTopBar, 0);

  class RanrHomeTabs extends HTMLElement {
    constructor() {
      super();
      this.attachShadow({ mode: 'open' });
      this._c = {};
      this._menu = false;
      this._on = () => { this._menu = false; this._render(); schedule(); };
    }
    setConfig(c) { this._c = c || {}; this._on(); }
    set hass(h) { const first = !this._hass; this._hass = h; if (first) this._render(); }
    getCardSize() { return 1; }
    connectedCallback() {
      navCards.add(this);
      window.addEventListener('location-changed', this._on);
      window.addEventListener('popstate', this._on);
      this._on();
    }
    disconnectedCallback() {
      navCards.delete(this);
      window.removeEventListener('location-changed', this._on);
      window.removeEventListener('popstate', this._on);
      schedule();
    }
    _render() {
      const root = huiRootOf(this);
      const views = root && root.lovelace && root.lovelace.config && root.lovelace.config.views;
      const prefix = (root && root.route && root.route.prefix) || '/' + location.pathname.split('/')[1];
      const tabs = navTabs(views, prefix, location.pathname, this._hass && this._hass.user && this._hass.user.id);
      this.shadowRoot.innerHTML = `<style>${NAV_CSS}</style><nav class="nav"></nav>${this._menu ? '<div class="menu"></div>' : ''}`;
      const add = (parent, label, icon, run, cls, current) => {
        const el = document.createElement('button');
        el.type = 'button';
        if (icon) { const i = document.createElement('ha-icon'); i.setAttribute('icon', icon); el.appendChild(i); }
        el.appendChild(document.createTextNode(label));
        if (cls) el.className = cls;
        if (current) el.setAttribute('aria-current', 'page');
        el.addEventListener('click', run);
        parent.appendChild(el);
      };
      const bar = this.shadowRoot.querySelector('.nav');
      for (const t of tabs) add(bar, t.title, t.icon, () => navigate(t.path, true), '', t.current);
      add(bar, 'More', 'mdi:dots-vertical', () => { this._menu = !this._menu; this._render(); }, 'more', false);
      const menu = this.shadowRoot.querySelector('.menu');
      if (menu) {
        add(menu, 'Menu', '', () => { this._menu = false; this._render(); this.dispatchEvent(new Event('hass-toggle-menu', { bubbles: true, composed: true })); });
        add(menu, barShown() ? 'Hide top bar' : 'Show top bar', '', () => {
          try { sessionStorage.setItem(BAR_KEY, barShown() ? '' : 'show'); } catch (e) { /* private mode */ }
          this._menu = false; this._render(); schedule();
        });
      }
    }
  }
  defineOnce('ranr-home-tabs', RanrHomeTabs);
}
RANR_EOF
cat > "$STAGE/ranr-home-mm.js" <<'RANR_EOF'
/* RANR Home - stage S2d: the Money and Me tabs. Own code. Needs ranr-home-kit.js beside it.
 * Money is drawn only from a feed that reads Live; anything else shows its state and no figure.
 * Me shows the block that belongs to the signed-in person, matched by their person entity's user id.
 */
import {
  Card, areaOf, byClass, byDomain, dead, defineOnce, esc, feed, head, lookOf, nameOf, navigate, num, parts, plugs, plural, row, tile, timeText, usable,
} from './ranr-home-kit.js?v=K1';

export const VERSION = 'S2d-2';

export function money(value) {
  const n = Number(value);
  if (value === '' || value === null || value === undefined || !Number.isFinite(n)) return '—';
  return new Intl.NumberFormat('en-AU', { style: 'currency', currency: 'AUD' }).format(n);
}
export const ddmm = (key) => (/^\d{4}-\d\d-\d\d$/.test(key || '') ? `${key.slice(8, 10)}/${key.slice(5, 7)}` : '');

/** One money feed: the gate state, and the readout only when the gate is Live. */
export function moneyModel(states, cfg, kind) {
  const f = feed(states, cfg.feeds[kind]);
  const s = states[cfg.readouts[kind]];
  if (f.state !== 'Live') return { state: f.state, since: f.since };
  if (!s) return { state: 'No feed', since: '' };
  return { state: 'Live', a: s.attributes || {} };
}

/** Which of the two person blocks the signed-in user sees: 0, 1 or -1. */
export const whoIs = (states, people, userId) => (people || []).findIndex((p) => states[p] && states[p].attributes.user_id && states[p].attributes.user_id === userId);

export function phoneBattery(hass, personId) {
  const p = hass.states[personId];
  const trackers = (p && p.attributes.device_trackers) || [];
  const devices = trackers.map((t) => hass.entities && hass.entities[t] && hass.entities[t].device_id).filter(Boolean);
  const id = Object.keys(hass.states).find((e) => e.startsWith('sensor.') && hass.states[e].attributes.device_class === 'battery'
    && hass.entities && hass.entities[e] && devices.includes(hass.entities[e].device_id));
  return id ? num(hass.states[id]) : null;
}

export const lowBatteries = (hass, at = 20) => byClass({ ...hass, entities: {} }, 'sensor', 'battery')
  .filter((id) => { const v = num(hass.states[id]); return v !== null && v <= at; });

const stateTile = (label, m, word, small, open) => (m.state === 'Live'
  ? tile({ word, label: small || label, open })
  : tile({ word: m.state, label, tone: 'grey', look: lookOf(m.state), open }));

export const MoneyCard = Card ? class extends Card {
  view() {
    const s = this._hass.states;
    const c = this._c;
    if (!this.live) return dead('No feed', 'No connection to Home Assistant.');
    const bal = moneyModel(s, c, 'balances');
    const bills = moneyModel(s, c, 'bills');
    const debts = moneyModel(s, c, 'debts');
    let h = head('Money', bal.state === 'Live' && bal.a.as_of ? `as of ${bal.a.as_of}` : '');
    if (bal.state === 'Live') {
      const accounts = (bal.a.accounts || []);
      h += `<button type="button" class="glass tile" data-open="wagons"><b>${esc(money(bal.a.total))}</b><small>${esc(plural(accounts.length, 'account', 'accounts'))}</small></button>`;
      h += `<div class="grid">${accounts.filter((a) => a.role !== 'ring').slice(0, 7).map((a) => tile({ word: money(a.balance), label: a.label, open: 'wagons' })).join('')}</div>`;
    } else {
      h += `<div class="dead look-${lookOf(bal.state)}"><b>Money feed: ${esc(bal.state)}</b><small>No balance is shown until the feed is back.</small></div>`;
    }
    const list = (m, word) => (m.state === 'Live' ? (m.a.next_label ? `${m.a.next_label} · ${ddmm(m.a.next_due) || 'no date'}` : `No ${word} due`) : '');
    const ring = bal.state === 'Live' ? (bal.a.accounts || []).find((a) => a.role === 'ring') : null;
    h += `<div class="grid">
      ${stateTile('Bills', bills, bills.state === 'Live' ? plural(Number(bills.a.due_7d) || 0, 'due soon', 'due soon') : '', list(bills, 'bill'), 'bills')}
      ${stateTile('Debts', debts, debts.state === 'Live' ? plural(Number(debts.a.attention) || 0, 'to check', 'to check') : '', list(debts, 'payment'), 'debts')}
      ${ring ? tile({ word: money(ring.balance), label: ring.goal ? `Ring saver of ${money(ring.goal)}` : 'Ring saver', open: 'wagons' }) : tile({ word: bal.state === 'Live' ? 'No feed' : bal.state, label: 'Ring saver', tone: 'grey', look: lookOf(bal.state === 'Live' ? 'No feed' : bal.state) })}
      ${tile({ word: 'No feed', label: 'Energy costs: tariff check', tone: 'grey', look: 'nofeed', open: 'energy' })}
    </div>`;
    const watts = plugs(this._hass).map((p) => num(s[p.replace('switch.', 'sensor.') + '_power'])).filter((v) => v !== null);
    h += `<div class="glass box">${row('Power now, metered plugs', watts.length ? `${Math.round(watts.reduce((a, b) => a + b, 0))} W` : 'No feed', watts.length ? 'plain' : 'grey')}</div>`;
    return `${h}<div class="foot">RANR Home ${VERSION}</div>`;
  }

  sheet(name) {
    const s = this._hass.states;
    const c = this._c;
    if (name === 'energy') return { title: 'Energy costs', body: dead('No feed', 'Costs wait on the tariff check. Power readings are on the Money tab.') };
    const kind = name === 'wagons' ? 'balances' : name;
    const m = moneyModel(s, c, kind);
    const title = { wagons: 'Accounts', bills: 'Bills', debts: 'Debts' }[name] || 'Money';
    if (m.state !== 'Live') return { title, body: dead(m.state, 'No figure is shown until the feed is back.') };
    if (name === 'wagons') {
      return { title, body: (m.a.accounts || []).map((a) => row(a.label, money(a.balance), 'plain', a.goal ? `of ${money(a.goal)}` : '')).join('') };
    }
    const rows = m.a.rows || [];
    const shownRows = rows.slice(0, 8).map((r) => {
      const late = r.due_passed === true || r.due_passed === 'yes';
      const small = [r.status || r.state, ddmm(r.due) ? `due ${ddmm(r.due)}` : ''].filter(Boolean).join(' · ');
      return row(r.label, money(r.amount), late ? 'red' : 'plain', small);
    }).join('');
    return { title, body: (shownRows || row('Nothing listed', '', 'plain')) + (rows.length > 8 ? row(`${rows.length - 8} more`, '', 'plain') : '') };
  }
} : null;

export const MeCard = Card ? class extends Card {
  _person(i) {
    const hass = this._hass;
    const c = this._c;
    const id = c.people[i];
    const p = hass.states[id];
    const first = String(nameOf(hass.states, id)).split(/\s+/)[0];
    const presence = feed(hass.states, c.presence_feed);
    const where = presence.state === 'Live' && usable(p) ? (p.state === 'home' ? 'Home' : 'Away') : presence.state === 'Live' ? 'No feed' : presence.state;
    const battery = phoneBattery(hass, id);
    const health = (key, label) => {
      const f = feed(hass.states, (c.health || [])[i] && c.health[i][key]);
      const v = f.state === 'Live' ? hass.states[c.health[i][`${key}_value`]] : null;
      return v && usable(v) ? tile({ word: v.state, label }) : tile({ word: f.state === 'Live' ? 'No feed' : f.state, label, tone: 'grey', look: lookOf(f.state === 'Live' ? 'No feed' : f.state) });
    };
    const noFeed = (label) => tile({ word: 'No feed', label, tone: 'grey', look: 'nofeed' });
    const phone = tile(battery === null ? { word: 'No feed', label: 'Phone battery', tone: 'grey', look: 'nofeed' } : { word: `${Math.round(battery)}%`, label: 'Phone battery', tone: battery <= 20 ? 'amber' : 'plain' });
    const here = tile({ word: where, label: 'Presence', tone: where === 'Home' ? 'green' : where === 'Away' ? 'plain' : 'grey', look: where === 'Home' || where === 'Away' ? 'live' : lookOf(where) });
    let h = head(first);
    if (i === 0) {
      const muse = feed(hass.states, c.muse_feed);
      const ms = hass.states[c.muse_status];
      const jobs = muse.state === 'Live' && usable(ms)
        ? tile({ word: ms.state, label: `Muse jobs${Number(ms.attributes.waiting) ? ` · ${ms.attributes.waiting} waiting` : ''}`, tone: ms.state === 'Waiting on you' ? 'amber' : 'plain', open: 'muse' })
        : tile({ word: muse.state === 'Live' ? 'No feed' : muse.state, label: 'Muse jobs', tone: 'grey', look: lookOf(muse.state === 'Live' ? 'No feed' : muse.state), open: 'muse' });
      h += `<div class="grid3">${health('steps', 'Steps')}${health('sleep', 'Sleep')}${health('heart', 'Heart rate')}${phone}${here}${noFeed('Ask Muse')}${noFeed('Touareg')}</div><div class="grid">${jobs}</div>`;
    } else {
      h += `<div class="grid3">${health('sleep', 'Sleep')}${phone}${here}</div><div class="grid">${noFeed(`${first}'s Muse`)}</div>`;
    }
    return h;
  }

  view() {
    const hass = this._hass;
    const c = this._c;
    if (!this.live) return dead('No feed', 'No connection to Home Assistant.');
    const i = whoIs(hass.states, c.people, hass.user && hass.user.id);
    let h = i < 0 ? `<div class="dead look-nofeed"><b>This page is set up for two people.</b></div>` : this._person(i);
    const low = lowBatteries(hass);
    const updates = byDomain({ ...hass, entities: {} }, 'update').filter((id) => hass.states[id].state === 'on');
    const backups = feed(hass.states, c.backups_feed);
    const bridge = hass.states[c.bridge];
    const keeper = hass.states[c.keeper];
    const health = bridge && bridge.state === 'on' ? (keeper && /kill switch|off/i.test(keeper.state) ? 'Keeper off' : 'Zigbee up') : 'Zigbee offline';
    h += head('House');
    h += `<div class="grid">
      ${tile({ word: 'Media', label: 'On the Today tab', act: 'today' })}
      ${tile({ word: low.length ? plural(low.length, 'low', 'low') : 'All fine', label: 'Batteries', tone: low.length ? 'amber' : 'plain', open: 'batteries' })}
      ${tile({ word: updates.length ? plural(updates.length, 'update', 'updates') : 'Up to date', label: 'Updates', tone: updates.length ? 'amber' : 'plain', open: 'updates' })}
      ${tile({ word: health, label: 'House system', tone: health === 'Zigbee up' ? 'plain' : 'amber', open: 'system' })}
      ${tile({ word: backups.state === 'Live' ? 'On time' : backups.state, label: 'Backups', tone: backups.state === 'Live' ? 'green' : 'grey', look: lookOf(backups.state), open: 'system' })}
    </div>`;
    return `${h}<div class="foot">as of ${esc(timeText(Date.now(), this.tz))} · RANR Home ${VERSION}</div>`;
  }

  sheet(name) {
    const hass = this._hass;
    const c = this._c;
    if (name === 'batteries') {
      const all = byClass({ ...hass, entities: {} }, 'sensor', 'battery').filter((id) => num(hass.states[id]) !== null).sort((a, b) => num(hass.states[a]) - num(hass.states[b]));
      return { title: 'Batteries', body: (all.slice(0, 8).map((id) => row(nameOf(hass.states, id), `${Math.round(num(hass.states[id]))}%`, num(hass.states[id]) <= 20 ? 'amber' : 'plain')).join('') || dead('No feed')) + (all.length > 8 ? row(`${all.length - 8} more, all higher`, '', 'plain') : '') };
    }
    if (name === 'updates') {
      const list = byDomain({ ...hass, entities: {} }, 'update').filter((id) => hass.states[id].state === 'on');
      return { title: 'Updates', body: (list.slice(0, 8).map((id) => row(nameOf(hass.states, id), 'Waiting', 'amber')).join('') || row('Nothing waiting', '', 'plain')) + (list.length > 8 ? row(`${list.length - 8} more`, '', 'plain') : '') + '<small class="note">Nothing is installed from this screen.</small>' };
    }
    if (name === 'muse') {
      const f = feed(hass.states, c.muse_feed);
      const s = hass.states[c.muse_status];
      if (f.state !== 'Live' || !usable(s)) return { title: 'Muse jobs', body: dead(f.state === 'Live' ? 'No feed' : f.state) };
      const a = s.attributes;
      return { title: 'Muse jobs', body: row('Now', s.state) + row('Waiting on you', String(a.waiting ?? '—')) + row('Week used', a.week_used_pct === '' || a.week_used_pct === undefined ? '—' : `${a.week_used_pct}%`) + row('Last job', a.last_job || '—', 'plain', a.last_job_at || '') };
    }
    const b = feed(hass.states, c.backups_feed);
    const bridge = hass.states[c.bridge];
    const keeper = hass.states[c.keeper];
    return {
      title: 'House system',
      body: row('Zigbee bridge', bridge ? (bridge.state === 'on' ? 'Up' : 'Offline') : 'No feed', bridge && bridge.state === 'on' ? 'green' : 'red')
        + row('Zigbee keeper', keeper && usable(keeper) ? keeper.state : 'No feed', 'plain')
        + row('Backups', b.state === 'Live' ? 'On time' : b.state, b.state === 'Live' ? 'green' : 'grey'),
    };
  }

  act(act) {
    if (act === 'today') navigate(location.pathname.replace(/\/[^/]*$/, '/today'), true);
  }
} : null;

defineOnce('ranr-home-money', MoneyCard);
defineOnce('ranr-home-me', MeCard);
RANR_EOF
cat > "$STAGE/40_money.yaml" <<'RANR_EOF'
title: Money
path: money
icon: mdi:wallet
type: panel
background: '#05070f'
cards:
  - type: vertical-stack
    cards:
      - type: custom:ranr-home-money
        feeds:
          balances: sensor.ranr_feed_balances
          bills: sensor.ranr_feed_bills
          debts: sensor.ranr_feed_debts
        readouts:
          balances: sensor.ranr_money_balances
          bills: sensor.ranr_money_bills
          debts: sensor.ranr_money_debts
      - type: custom:ranr-home-tabs
        hide_top_bar: true
RANR_EOF
cat > "$STAGE/50_me.yaml" <<'RANR_EOF'
title: Me
path: me
icon: mdi:account
type: panel
background: '#05070f'
cards:
  - type: vertical-stack
    cards:
      - type: custom:ranr-home-me
        people:
          - __FP_ed3f4e1d71083617333e643d__
          - __FP_ddcdca23cec001aa4c9d4db4__
        presence_feed: sensor.ranr_feed_presence
        muse_feed: sensor.ranr_feed_muse
        muse_status: sensor.ranr_muse_status
        backups_feed: sensor.ranr_feed_backups
        bridge: binary_sensor.zigbee2mqtt_bridge_connection_state
        keeper: sensor.zigbee_keeper_status
        health:
          - steps: sensor.ranr_feed_steps
            sleep: sensor.ranr_feed_sleep
      - type: custom:ranr-home-tabs
        hide_top_bar: true
RANR_EOF
cat > "$STAGE/ranr_home_s2d.yaml" <<'RANR_EOF'
# RANR Home - S2d (marker: ranr-home-s2d): loads this tab's card file. Needs a restart.
# Removing it: the package's rollback (moves files, never deletes).
frontend:
  extra_module_url:
    - /local/ranr/ranr-home-mm.js?v=S2d-2
RANR_EOF
printf '%s\n' "$SELF_SHA" > "$STAGE/self.sha"
# package 048's own last result line (its diagnostics stay on the phone)
grep '^RESULT: F-MONEY ' "$HOME/puller/work/048-fmoney.diag" 2>/dev/null | tail -n 1 > "$STAGE/048.line"
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# a stuck run must never block the packages behind it: give up after 25 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/s2d.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 071-s2d FAILED: no result line (stopped or timed out); diag=work/071-s2d.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "071-s2d" "$LAST" "$SELF_SHA"
echo "package 071-s2d done"
