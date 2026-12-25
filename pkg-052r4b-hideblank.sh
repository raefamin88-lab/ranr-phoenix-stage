#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 052r4b-hideblank: 052 rev 4 re-check, no restart (opening page set and read back).
# Never restarts Home Assistant, never deletes. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0060-dashboard-finish.md.
# In Termux on the phone:  bash ~/puller/work/pkg-052r4b-hideblank.sh [rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-052r4b-hideblank.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-052r4b-hideblank"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/052r4-hideblank.diag"
case "$1" in rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "052r4-hideblank" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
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
cat > "$STAGE/hide3.py" <<'RANR_EOF'
"""052 rev 3: make "Home" (address family-home) the opening page, then take the two blank dashboards (hg-live,
ranr-v3) out of the sidebar, for a house whose dashboards are set up in YAML.

    printf %s "$TOKEN" | python hide3.py [--rollback]

It looks first, and changes nothing unless ALL of this is true: HA serves a family-home dashboard that everyone can
open; every one of hg-live / ranr-v3 that HA serves is set up in a YAML file this can edit. Then:
  1. the opening page is set with HA's own setting (frontend/set_system_data, key core; the token account's own page
     too if it has one) - the same thing as "Set as default" in the HA screens;
  2. in the YAML file that sets a dashboard up, only its show_in_sidebar line is changed (the file is copied to
     ranr_backup first), HA's config check must show nothing new, and HA is restarted ONCE (by day, night sounds off);
  3. everything is read back from the new HA before the line says OK.
When it stops it says which dashboards this HA really has. Nothing is deleted. It never prints the token.
"""
import datetime as dt
import pathlib
import re
import time
import zoneinfo

from common import Refused, Undo, archive, config_report, diag, judge_config, load_json, log_errors, run, save_json, sha, write

HOME = "family-home"
TARGETS = (("hg-live", "hg"), ("ranr-v3", "v3"))
RECORD = "ranr_backup/052r3.installed.json"
MARKER = "sensor.ranr_052r3_before_restart"                  # set over the API, so it is gone after a restart
NIGHT_SOUNDS = ("media_player.kids_room_speaker", "media_player.middle_room_speaker", "media_player.hallway_display")
LOG_WORDS = ("hg-live", "hg_live", "ranr-v3", "ranr_v3", "lovelace", "dashboard", "frontend")


def yaml_files(cfg: pathlib.Path) -> list:
    return [p for p in [cfg / "configuration.yaml", *sorted((cfg / "packages").rglob("*.yaml"))] if p.is_file()]


def block_of(text: str, url: str):
    """(first line, line after the last, child indent) of the `url:` dashboard entry in this YAML text, else None."""
    lines = text.split("\n")
    for i, line in enumerate(lines):
        m = re.match(rf"^( *){re.escape(url)}:\s*(#.*)?$", line)
        if not m:
            continue
        depth, end, child = len(m.group(1)), i + 1, None
        while end < len(lines):
            body = lines[end].strip()
            if body and not body.startswith("#"):
                ind = len(lines[end]) - len(lines[end].lstrip(" "))
                if ind <= depth:
                    break
                child = ind if child is None else child
            end += 1
        keys = {ln.strip().split(":")[0] for ln in lines[i + 1:end] if len(ln) - len(ln.lstrip(" ")) == child}
        if child and keys & {"mode", "filename"}:                # a dashboard entry, not some other key of that name
            return i, end, child
    return None


def switched(text: str, url: str, show: bool) -> str:
    """The same text with only that entry's show_in_sidebar set."""
    start, end, child = block_of(text, url)
    lines = text.split("\n")
    want = f"{' ' * child}show_in_sidebar: {'true' if show else 'false'}"
    for i in range(start + 1, end):
        if re.match(rf"^ {{{child}}}show_in_sidebar:", lines[i]):
            lines[i] = want
            break
    else:
        lines.insert(start + 1, want)
    return "\n".join(lines)


def sidebar_of(panels: dict, url: str) -> str:
    panel = panels.get(url)
    if not panel:
        return "absent"
    return "hidden" if panel.get("show_in_sidebar") is False else "shown"


def there(panels: dict) -> str:
    words = [f"{HOME}={'yes' if HOME in panels else 'NO'}"]
    return " ".join(words + [f"{short}={sidebar_of(panels, url)}" for url, short in TARGETS])


def wait_for(test, seconds: float) -> bool:
    end = time.time() + seconds
    while True:
        try:
            if test():
                return True
        except Exception:
            pass
        if time.time() > end:
            return False
        time.sleep(3)


def state_of(ha, entity: str):
    return ha.states().get(entity)


def may_restart(ha) -> None:
    hour = dt.datetime.now(zoneinfo.ZoneInfo(ha.get("/api/config")["time_zone"])).hour
    if not 7 <= hour < 19:
        raise Refused("night rule: no restart between 7 pm and 7 am")
    states = ha.states()
    if any(states.get(s, {}).get("state") in ("playing", "buffering") for s in NIGHT_SOUNDS):
        raise Refused("night sounds are playing, so no restart now")


def restart(ha, wait: float = 600) -> None:
    if (ha.post("/api/config/core/check_config", {}) or {}).get("result") != "valid":
        raise Undo("HA's config check fails, so it would not restart")
    ha.post(f"/api/states/{MARKER}", {"state": "waiting"})
    try:
        ha.post("/api/services/homeassistant/restart", {})
    except OSError:
        pass                                                  # it can hang up while going down
    if not wait_for(lambda: state_of(ha, MARKER) is None and ha.get("/api/config").get("state") == "RUNNING", wait):
        raise Refused("HA was asked to restart but did not come back in time; run again")
    # the puller's report automation must be up, or the line sent next is lost
    wait_for(lambda: any(s["attributes"].get("friendly_name") == "RANR puller report" and s["state"] == "on"
                         for s in ha.states().values()), 120)


def core(ha, kind: str) -> dict:
    command = "frontend/get_system_data" if kind == "house" else "frontend/get_user_data"
    return (ha.ws(command, key="core") or {}).get("value") or {}


def set_page(ha, kind: str, page) -> None:
    value = dict(core(ha, kind))
    value.pop("default_panel", None)
    if page:
        value["default_panel"] = page
    ha.ws("frontend/set_system_data" if kind == "house" else "frontend/set_user_data", key="core", value=value)


def install(args, cfg: pathlib.Path, ha) -> str:
    ha.need_admin()
    since = time.time()
    panels = ha.ws("get_panels")
    for path in yaml_files(cfg):
        for url, _ in TARGETS + ((HOME, ""),):
            if block_of(path.read_text(), url):
                diag("yaml", url, "is set up in", path.relative_to(cfg))
    diag("dashboards served:", *sorted(k for k, v in panels.items() if v.get("component_name") == "lovelace"))
    home = panels.get(HOME)
    if not home or home.get("require_admin"):
        raise Refused(f"no {HOME} everyone can open ({there(panels)})")
    edits = {}                                                # file -> addresses to hide in it
    for url, _ in TARGETS:
        if sidebar_of(panels, url) != "shown":
            continue
        found = [p for p in yaml_files(cfg) if block_of(p.read_text(), url)]
        if len(found) != 1:
            raise Refused(f"cannot find the one YAML file that sets up {url}")
        edits.setdefault(found[0], []).append(url)
    if edits:
        may_restart(ha)

    record = load_json(cfg / RECORD, {})
    old = {kind: core(ha, kind).get("default_panel") for kind in ("house", "own")}
    record.setdefault("previous", old)
    others_before = {k: v for k, v in panels.items() if k not in dict(TARGETS)}
    before = config_report(cfg, args.hass) if edits else None
    saved = []
    try:
        for path, urls in edits.items():
            rel = str(path.relative_to(cfg))
            original = path.read_bytes()
            text = original.decode()
            for url in urls:
                text = switched(text, url, False)
            copy = archive(cfg, [rel], "052r3", copy=True)
            record.setdefault("files", {})[rel] = {"copy": str((copy / rel).relative_to(cfg)), "new": sha(text.encode())}
            save_json(cfg / RECORD, record)
            write(path, text.encode())
            saved.append((path, original))
        if edits:
            judge_config(before, config_report(cfg, args.hass))
        save_json(cfg / RECORD, record)
        set_page(ha, "house", HOME)
        if old["own"]:
            set_page(ha, "own", HOME)
        if edits:
            restart(ha)
    except Undo as e:
        for path, original in saved:
            write(path, original)
        set_page(ha, "house", old["house"])
        if old["own"]:
            set_page(ha, "own", old["own"])
        return f"HIDE UNDONE: {e}; all put back"

    after = ha.ws("get_panels")
    hg, v3 = (sidebar_of(after, url) for url, _ in TARGETS)
    default = core(ha, "house").get("default_panel") == HOME and core(ha, "own").get("default_panel") in (None, HOME)
    rest = {k: v for k, v in after.items() if k not in dict(TARGETS)}
    others = "same" if rest == others_before else "CHANGED"
    logerr = log_errors(ha, since, LOG_WORDS)
    ok = default and others == "same" and logerr == "0" and "shown" not in (hg, v3)
    return (f"HIDE {'OK' if ok else 'CHECK'} LOGERR={logerr} default={'home' if default else 'NOT-HOME'} "
            f"hg={hg} v3={v3} others={others}")


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("previous"):
        return "NOTHING TO ROLL BACK"
    done = 0
    for rel, info in record.get("files", {}).items():
        path, copy = cfg / rel, cfg / info["copy"]
        if path.is_file() and copy.is_file() and sha(path.read_bytes()) == info["new"]:
            write(path, copy.read_bytes())
            done += 1
        else:
            diag("left as it is (changed since)", rel)
    for kind, page in record["previous"].items():
        if core(ha, kind).get("default_panel") == HOME:
            set_page(ha, kind, page)
    save_json(cfg / RECORD, {})
    if done:
        may_restart(ha)
        restart(ha)
    return f"HIDE ROLLED BACK files={done}; opening page put back"


def main(argv=None) -> int:
    return run("052-hideblank", {"": install, "rollback": rollback}, offline=(), argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
cat > "$STAGE/hide4.py" <<'RANR_EOF'
"""052 rev 4: make "ranr-home" the opening page, keep "ranr-stage" out of the sidebar, and do the one Home Assistant
restart the packages before it still owe.

    printf %s "$TOKEN" | python hide4.py [--rollback]

It changes nothing and restarts nothing unless ALL of this is true: HA serves ranr-home; every person who can sign in
can open it; it is daytime; the night sounds are not playing; no update is installing. ranr-f-muse and lovelace are
never written to, and the other dashboards are read back and compared. Nothing is deleted. It never prints the token.
"""
import pathlib
import time

from common import Refused, Undo, archive, config_report, diag, judge_config, load_json, log_errors, run, save_json, sha, write
from hide3 import block_of, core, may_restart, restart, set_page, sidebar_of, switched, yaml_files

HOME, STAGE = "ranr-home", "ranr-stage"
RECORD = "ranr_backup/052r4.installed.json"
RESTART = True                                              # off in the re-check (hide4b.py)
LOG_WORDS = ("ranr-stage", "ranr_stage", "ranr-home", "ranr_home", "lovelace", "dashboard", "frontend")


def dashboards(panels: dict) -> dict:
    """Every dashboard but the staging one, as HA serves it."""
    return {k: v for k, v in panels.items() if v.get("component_name") == "lovelace" and k != STAGE}


def shut_out(ha) -> int:
    """How many people could not open an administrators-only page."""
    return sum(1 for u in ha.ws("config/auth/list")
               if u.get("is_active") and not u.get("system_generated") and not u.get("is_owner")
               and "system-admin" not in (u.get("group_ids") or []))


def installing(states: dict) -> list:
    return sorted(e for e, s in states.items()
                  if e.startswith("update.") and s.get("attributes", {}).get("in_progress") not in (None, False, 0))


def install(args, cfg: pathlib.Path, ha) -> str:
    ha.need_admin()
    since = time.time()
    panels = ha.ws("get_panels")
    diag("dashboards served:", *sorted(k for k, v in panels.items() if v.get("component_name") == "lovelace"))
    home = panels.get(HOME)
    if not home:
        raise Refused(f"no {HOME} dashboard is served")
    if home.get("require_admin") and shut_out(ha):
        raise Refused(f"{HOME} is for administrators only and {shut_out(ha)} sign-in(s) are not")
    edits = []
    if sidebar_of(panels, STAGE) == "shown":
        edits = [p for p in yaml_files(cfg) if block_of(p.read_text(), STAGE)]
        if len(edits) != 1:
            raise Refused(f"cannot find the one YAML file that sets up {STAGE}")
    if edits and not RESTART:
        raise Refused(f"{STAGE} shows in the sidebar and hiding it needs a restart, which this run does not do")
    if RESTART:
        may_restart(ha)
        busy = installing(ha.states())
        if busy:
            raise Refused(f"an update is installing ({busy[0]}), so no restart now")

    record = load_json(cfg / RECORD, {})
    old = {kind: core(ha, kind).get("default_panel") for kind in ("house", "own")}
    record.setdefault("previous", old)
    diag("opening page before:", "house", old["house"], "own", old["own"])
    saved = []
    try:
        before = config_report(cfg, args.hass) if edits else None
        for path in edits:
            rel = str(path.relative_to(cfg))
            original = path.read_bytes()
            text = switched(original.decode(), STAGE, False)
            copy = archive(cfg, [rel], "052r4", copy=True)
            record.setdefault("files", {})[rel] = {"copy": str((copy / rel).relative_to(cfg)), "new": sha(text.encode())}
            save_json(cfg / RECORD, record)
            write(path, text.encode())
            saved.append((path, original))
        if edits:
            judge_config(before, config_report(cfg, args.hass))
        save_json(cfg / RECORD, record)
        set_page(ha, "house", HOME)
        if old["own"]:
            set_page(ha, "own", HOME)
        if RESTART:
            restart(ha)
    except Undo as e:
        for path, original in saved:
            write(path, original)
        set_page(ha, "house", old["house"])
        if old["own"]:
            set_page(ha, "own", old["own"])
        return f"HIDE UNDONE: {e}; all put back; no restart"
    except Refused as e:
        return f"HIDE CHECK: {e}; the opening page was already set"

    after = ha.ws("get_panels")
    stage = sidebar_of(after, STAGE)
    default = core(ha, "house").get("default_panel") == HOME and core(ha, "own").get("default_panel") in (None, HOME)
    others = "same" if dashboards(after) == dashboards(panels) else "CHANGED"
    logerr = log_errors(ha, since, LOG_WORDS)
    ok = default and others == "same" and logerr == "0" and stage == "hidden"
    return (f"HIDE {'OK' if ok else 'CHECK'} LOGERR={logerr} default={HOME if default else 'NOT-' + HOME} "
            f"stage={stage} others={others}")


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("previous"):
        return "NOTHING TO ROLL BACK"
    done = 0
    for rel, info in record.get("files", {}).items():
        path, copy = cfg / rel, cfg / info["copy"]
        if path.is_file() and copy.is_file() and sha(path.read_bytes()) == info["new"]:
            write(path, copy.read_bytes())
            done += 1
        else:
            diag("left as it is (changed since)", rel)
    for kind, page in record["previous"].items():
        if core(ha, kind).get("default_panel") == HOME:
            set_page(ha, kind, page)
    save_json(cfg / RECORD, {})
    if done:
        may_restart(ha)
        restart(ha)
    return f"HIDE ROLLED BACK files={done}; opening page put back"


def main(argv=None) -> int:
    return run("052r4-hideblank", {"": install, "rollback": rollback}, offline=(), argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
cat > "$STAGE/hide4b.py" <<'RANR_EOF'
"""052 rev 4 again WITHOUT a restart: sets and reads back the opening page, for when rev 4's own line was lost."""
import hide4

hide4.RESTART = False
raise SystemExit(hide4.main())
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# a stuck run must never block the packages behind it: give up after 25 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/hide4b.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 052r4-hideblank FAILED: no result line (stopped or timed out); diag=work/052r4-hideblank.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
case "$LAST" in "HIDE OK "*) LAST=${LAST%; diag=*} ;; esac
puller_report "052r4-hideblank" "$LAST" "$SELF_SHA"
echo "package 052r4b-hideblank done"
