#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 070-routines-off: the Today page stops showing the Routines calendar.
# Needs package 065 in place. No restart. Roll this back before rolling back 065.
# Never restarts Home Assistant, never deletes. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0067-meals-card-records.md.
# In Termux on the phone:  bash ~/puller/work/pkg-070-routines-off.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-070-routines-off.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-070-routines-off"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/070-routines-off.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "070-routines-off" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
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
cat > "$STAGE/install.py" <<'RANR_EOF'
"""Package 070: the Today page stops showing the Routines calendar. Goes on top of package 065.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install.py [--config /opt/haconfig] [--check | --rollback]

It takes one line out of the Today page's calendar list. The calendar itself, its copy and its feed stay. No
restart: the dashboard file is read again. Roll this back before rolling back 065.
"""
import os
import pathlib
import time

from common import (HA, Refused, Undo, archive, load_json, log_errors, run, save_json, sha, write)

LABEL = "070-routines-off"
DASH = "dashboards/ranr_home.yaml"
VIEW = "dashboards/ranr_home_views/30_today.yaml"
BELOW = "ranr_backup/065.installed.json"
RECORD = "ranr_backup/070.installed.json"
LINE = b"          - {entity: calendar.routines, feed: sensor.ranr_feed_cal_routines}\n"


def current(cfg: pathlib.Path) -> str:
    return sha((cfg / VIEW).read_bytes()) if (cfg / VIEW).is_file() else ""


def card(view) -> dict:
    """The ranr-home-today card inside a view, wherever it is nested."""
    if isinstance(view, dict):
        if view.get("type") == "custom:ranr-home-today":
            return view
        view = list(view.values())
    if isinstance(view, list):
        for item in view:
            found = card(item)
            if found:
                return found
    return {}


def shown(ha: HA) -> list:
    """The calendars the loaded Today page lists."""
    config = ha.ws("lovelace/config", url_path="ranr-home", force=True)
    today = next((v for v in config.get("views", []) if v.get("path") == "today"), {})
    return [c.get("entity") for c in card(today).get("calendars", [])]


def reread(cfg: pathlib.Path) -> None:
    os.utime(cfg / DASH)


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    ha.need_admin()
    record = load_json(cfg / RECORD, None)
    if record and current(cfg) == record["new"]:
        return "OK already in place; nothing changed"
    below = load_json(cfg / BELOW, None)
    if not below or current(cfg) != below.get("files", {}).get(VIEW):
        raise Refused("package 065's Today page is not in place")
    old = (cfg / VIEW).read_bytes()
    if old.count(LINE) != 1:
        raise Refused("the Routines line is not there exactly once")
    new = old.replace(LINE, b"")
    before = shown(ha)
    since = time.time()
    kept = archive(cfg, [VIEW], "070-replaced", copy=True)
    try:
        write(cfg / VIEW, new)
        reread(cfg)
        after = shown(ha)
        if after != [c for c in before if c != "calendar.routines"] or len(after) != len(before) - 1:
            raise Undo("the loaded page does not list exactly one calendar fewer")
    except BaseException as e:
        write(cfg / VIEW, old)
        reread(cfg)
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}"
    save_json(cfg / RECORD, {"at": since, "backup": kept.name, "previous": sha(old), "new": sha(new)})
    return f"OK calendars {len(before)} -> {len(after)}; no restart; reload the page on each screen"


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "CHECK: not installed"
    now = shown(ha)
    logerr = log_errors(ha, record["at"], ("ranr_home", "lovelace"))
    ok = current(cfg) == record["new"] and "calendar.routines" not in now and len(now) == 3 and logerr == "0"
    return f"CHECK {'OK' if ok else 'BAD'} LOGERR={logerr} calendars={len(now)} routines={'calendar.routines' in now}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "NOTHING TO ROLL BACK"
    kept = cfg / "ranr_backup" / record["backup"] / VIEW
    if not kept.is_file() or sha(kept.read_bytes()) != record["previous"]:
        raise Refused("the backup of the Today page is not there")
    if current(cfg) not in (record["new"], record["previous"]):
        raise Refused("the Today page was changed since package 070")
    write(cfg / VIEW, kept.read_bytes())
    reread(cfg)
    archive(cfg, [RECORD], "070-rolledback")
    return "ROLLED BACK; Routines shows on the Today page again"


def main(argv=None) -> int:
    return run(LABEL, {"": install, "check": check, "rollback": rollback}, argv=argv)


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
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 070-routines-off FAILED: no result line (stopped or timed out); diag=work/070-routines-off.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "070-routines-off" "$LAST" "$SELF_SHA"
echo "package 070-routines-off done"
