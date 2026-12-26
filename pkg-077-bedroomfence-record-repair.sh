#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 077-bedroomfence-record-repair: rebuild package 076's rollback record, and nothing else.
# Rebuilds ranr_backup/bedroomfence.installed.json from 076's own copy of the Cast entry and the live keep-list.
# The corrupt file is renamed, never removed. Never talks to Home Assistant: the Cast entry is not touched,
# 076's rollback is not run and nothing restarts. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0082-bedroomfence-record-repair.md.
# In Termux on the phone:  bash ~/puller/work/pkg-077-bedroomfence-record-repair.sh [check]
{
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-077-bedroomfence-record-repair.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-077-bedroomfence-record-repair"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/077-bedroomfence-record-repair.diag"
case "$1" in check) MODE="--check" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
abort() {
  puller_report "077-bedroomfence-record-repair" "ABORT: cannot write the stage folder; nothing changed" "$SELF_SHA"
  exit 1
}
mkdir -p "$STAGE" || abort
cat > "$STAGE/common.py.$$" <<'RANR_EOF' && mv "$STAGE/common.py.$$" "$STAGE/common.py" || abort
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
cat > "$STAGE/recordrepair.py.$$" <<'RANR_EOF' && mv "$STAGE/recordrepair.py.$$" "$STAGE/recordrepair.py" || abort
"""Rebuild the record package 076 keeps for its rollback (ranr_backup/bedroomfence.installed.json), and nothing else.

    python recordrepair.py [--check]

Why it broke: the puller started 076 twice at once and 076's writer used one temp file name for both, so the two
records landed in one file. This one writes to a temp file of its own, renames it into place, and holds a lock.

It reads three files: the record, 076's own copy of the Cast entry, and the live Cast entry in .storage. It never
talks to Home Assistant, so it cannot change the Cast entry, run 076's rollback or restart anything.
"""
import datetime as dt
import fcntl
import json
import os
import pathlib
import re
import tempfile
import time

from common import Refused, diag, fp, run, stamp

LABEL = "077-bedroomfence-record-repair"
# the same fingerprints as package 076: this file goes to a public repo
ENTRY = "__FP_d7b8eb457b46e9b939e91521__"                 # the Cast config entry
BEDROOM = "__FP_dc9869304c1e47c6c9534aa9__"
STAY = {
    "__FP_65b0e1a8ffd418412911c880__",                    # kitchen display
    "__FP_006227579da3ede42e8de497__",                    # living room display
    "__FP_6cda82b326ac192c324ef7b6__",                    # living area TV
}
RECORD = "ranr_backup/bedroomfence.installed.json"
LOCK = "ranr_backup/077-bedroomfence-record-repair.lock"
FOLDER = r"076-bedroomfence-(\d{8}T\d{12}Z)"              # as 076's stamp() names it, UTC
OPTIONS = {"known_hosts", "uuid", "ignore_cec"}
WAIT = 60                                                 # seconds to wait for another run of this package


def holds(listed, wanted: set) -> bool:
    """Exactly these ids, each once, in the form HA stores them."""
    return (isinstance(listed, list) and len(listed) == len(wanted) and all(isinstance(u, str) for u in listed)
            and set(map(fp, listed)) == wanted)


def good(record) -> bool:
    """What 076's install writes, with the list its rollback needs."""
    try:
        return (set(record) == {"entry_id", "previous", "keep", "at"} and fp(record["entry_id"]) == ENTRY
                and set(record["previous"]) == OPTIONS and holds(record["previous"]["uuid"], STAY | {BEDROOM})
                and holds(record["keep"], STAY) and isinstance(record["at"], float))
    except (TypeError, KeyError, AttributeError):
        return False


def parses(data: bytes):
    try:
        return json.loads(data.decode())
    except ValueError:
        return None


def read_record(path: pathlib.Path):
    """(MISSING | UNEXPECTED | GOOD | BAD, where it fails, what parses before the failure). Never prints an id."""
    if not path.is_file():
        return "MISSING", "", None
    raw = path.read_bytes()
    try:
        record = json.loads(raw.decode())
        return ("GOOD" if good(record) else "UNEXPECTED"), "", None
    except UnicodeDecodeError as e:
        size, pos, why = len(raw), e.start, "not UTF-8"
    except json.JSONDecodeError as e:
        size, pos, why = len(e.doc), e.pos, e.msg
        diag("record line", e.lineno, "column", e.colno)
    diag("record bytes", len(raw), "fails at", pos, "-", why)
    head, left = parses(raw[:pos]), len(raw) - pos
    if head is not None:
        shown = f": {raw[pos:].hex()}" if left <= 2 else ""
        diag(f"record bytes before pos parse; {left} left over{shown}")
    elif parses(raw + b"}") is not None:
        diag("record with one closing brace added parses")
    return "BAD", f"len={size} pos={pos} ({why[:32]})", head


def read_backups(cfg: pathlib.Path):
    """(how many, the options before 076, when it ran). Every copy 076 made must pass, and all must agree."""
    paths = sorted(cfg.glob("ranr_backup/076-bedroomfence-*/cast_entry.json"))
    if not paths:
        raise Refused("no 076 backup found")
    lives, times = [], []
    for path in paths:
        diag("backup", path.parent.name)
        named = re.fullmatch(FOLDER, path.parent.name)    # from the 076 install: its folder, and its shape
        if not named:
            raise Refused("a backup folder name is not one 076 writes")
        times.append(dt.datetime.strptime(named[1], "%Y%m%dT%H%M%S%fZ").replace(tzinfo=dt.timezone.utc).timestamp())
        data = parses(path.read_bytes())
        if data is None:
            raise Refused("a 076 backup is not valid JSON")
        try:
            entry, live = data["entry"], data["live"]
            shaped = (set(data) == {"entry", "live"} and entry["domain"] == "cast" and isinstance(entry["entry_id"], str)
                      and set(live) == OPTIONS and all(isinstance(live[k], list) for k in OPTIONS))
        except (TypeError, KeyError):
            shaped = False
        if not shaped:
            raise Refused("a 076 backup is not the shape 076 writes")
        if fp(entry["entry_id"]) != ENTRY:
            raise Refused("a 076 backup is not for the Cast entry that 054 fenced")
        if not holds(live["uuid"], STAY | {BEDROOM}):
            raise Refused("a 076 backup list is not the original 4")
        lives.append(live)
    if any(live != lives[0] for live in lives):
        raise Refused("076 backups disagree")
    return len(paths), lives[0], min(times)


def live_keep(cfg: pathlib.Path):
    """(entry id, the three uuids) of the Cast entry as HA has it in .storage."""
    try:
        entries = json.loads((cfg / ".storage" / "core.config_entries").read_text())["data"]["entries"]
        cast = [e for e in entries if e.get("domain") == "cast" and not e.get("disabled_by")]
        found = [(e["entry_id"], list(e["data"]["uuid"])) for e in cast]
    except Exception as e:
        raise Refused(f"could not read the Cast entry ({type(e).__name__})")
    if len(found) != 1:
        raise Refused(f"expected one enabled Cast entry, found {len(found)}")
    [(entry_id, listed)] = found
    if fp(entry_id) != ENTRY:
        raise Refused("this is not the Cast entry that 054 fenced")
    if not holds(listed, STAY):
        there = "in" if BEDROOM in (fp(str(u)) for u in listed) else "absent"
        raise Refused(f"live keep-list is not the expected 3 (keep={len(listed)} bedroom={there})")
    return entry_id, listed


def check(args, cfg: pathlib.Path, ha) -> str:
    state, where, head = read_record(cfg / RECORD)
    if state == "MISSING":
        return "CHECK BLOCKED record=MISSING; no record file to repair"
    if state == "UNEXPECTED":
        return "CHECK BLOCKED record=UNEXPECTED; it parses but is not what 076 writes"
    backups = live = None
    wrong_backup = wrong_live = ""
    try:
        backups = read_backups(cfg)
    except Refused as e:
        wrong_backup = str(e)
    try:
        live = live_keep(cfg)
    except Refused as e:
        wrong_live = str(e)
    if isinstance(head, dict) and backups and live:
        diag("record leftover-free copy agrees with the backup:",
             f"previous={head.get('previous') == backups[1]}", f"keep={head.get('keep') == live[1]}")
    problem = wrong_backup or wrong_live
    if state == "BAD":
        if problem:
            return f"CHECK BLOCKED record=BAD {where.split(' (')[0]}; {problem}"
        return f"CHECK REPAIRABLE record=BAD {where} backups={backups[0]} valid keep=3"
    if wrong_live:
        return f"CHECK DRIFT record=parses; {wrong_live}"
    if wrong_backup:
        return f"CHECK BACKUP-BAD record=parses; {wrong_backup}"
    return f"CHECK OK record=parses previous=original-4 keep=3 bedroom=absent backups={backups[0]} valid"


def lock(cfg: pathlib.Path):
    """One run at a time. The kernel lets go when the process ends, however it ends; the empty file stays."""
    handle = open(cfg / LOCK, "a")
    deadline = time.monotonic() + WAIT
    while True:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return handle
        except BlockingIOError:
            if time.monotonic() > deadline:
                handle.close()
                raise Refused("another run still holds the repair lock")
            time.sleep(0.1)


def stage(path: pathlib.Path, data: bytes) -> pathlib.Path:
    """The new bytes, on disk, in a temp file no other run can be writing."""
    handle, name = tempfile.mkstemp(prefix=path.name + ".ranr-new-", dir=path.parent)
    with os.fdopen(handle, "wb") as out:
        out.write(data)
        out.flush()
        os.fsync(out.fileno())
    os.chmod(name, 0o644)
    return pathlib.Path(name)


def rebuild(cfg: pathlib.Path) -> str:
    path = cfg / RECORD
    state = read_record(path)[0]
    if state == "GOOD":
        return "OK ALREADY record=parses previous=original-4; nothing changed"
    if state == "MISSING":
        raise Refused("no record file to repair")
    if state == "UNEXPECTED":
        raise Refused("the record parses but is not what 076 writes")
    count, previous, since = read_backups(cfg)
    entry_id, keep = live_keep(cfg)
    # the four fields, in the order and layout 076's install writes them
    data = json.dumps({"entry_id": entry_id, "previous": previous, "keep": keep, "at": since}, indent=1).encode()
    new = stage(path, data)
    if read_record(new)[0] != "GOOD":
        raise Refused("the rebuilt record did not read back")
    aside = path.with_name(f"{path.name}.corrupt-{stamp()}")
    os.replace(path, aside)                               # the corrupt file is renamed, never removed
    try:
        os.replace(new, path)
    except BaseException:
        os.replace(aside, path)
        raise
    diag("corrupt record kept as", aside.name)
    return f"OK REBUILT previous=original-4 keep=3 backups={count}; corrupt file kept"


def install(args, cfg: pathlib.Path, ha) -> str:
    with lock(cfg):
        return rebuild(cfg)


def main(argv=None) -> int:
    return run(LABEL, {"": install, "check": check}, offline=("", "check"), argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
# no token: this package never talks to Home Assistant
# a stuck run must never block the packages behind it: give up after 10 minutes
OUT=$(timeout -k 30 600 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/recordrepair.py" \
  --config /opt/haconfig $MODE 2>&1 </dev/null)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 077-bedroomfence-record-repair FAILED: no result line (stopped or timed out)" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "077-bedroomfence-record-repair" "$LAST" "$SELF_SHA"
echo "package 077-bedroomfence-record-repair done"
exit 0
}
