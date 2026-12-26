#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 062-cutover
# Cutover: RANR Home shown to the family and made the default page.
# STOPS unless package 071-s2d (exact sha) is recorded as landed with LOGERR=0.
# Then: restart HA, then run: finish, then: check. Only LOGERR=0 counts as landed.
# Never restarts Home Assistant, never deletes. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0073-money-s2d-cutover.md
# In Termux on the phone:  bash ~/puller/work/pkg-062-cutover.sh [finish | check | rollback | any-login | admin-only]

# ============ G4 SWITCH: who gets the Money tab ============
#   any-login    every house login gets the Money tab
#   admin-only   only administrator logins get the tab (hides the tab; it does not lock the sensors)
MONEY_TAB="any-login"
# To choose the other one later with NO rebuild (same file, same sha):  bash ~/puller/work/pkg-062-cutover.sh admin-only
# ===========================================================
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$0" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-062-cutover"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/062-cutover.diag"
WORD=""
case "$1" in finish) MODE="--finish" ;; check) MODE="--check" ;; rollback) MODE="--rollback" ;; any-login|admin-only) MODE=""; WORD="$1" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "062-cutover" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "s2d_sha256": "2853c28f9dd01fa6055872eb209fca6988658124e1ca006bc45317e6dc1f8a1a"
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
cat > "$STAGE/cutover.py" <<'RANR_EOF'
"""Cutover: RANR Home becomes the dashboard the family opens. Nothing is deleted; "Home" and the others stay.

    printf %s "$TOKEN" | python cutover.py [--finish | --check | --rollback]

Step 1 (no flag): every tab stage must be in place AND package 071 (the Money page) must be recorded as landed with
this build's exact sha. Shows RANR Home in the sidebar and opens it to every login (the S2a package file is
replaced, the old one kept), and sets who gets the Money tab (the switch in the shell part). Needs an HA restart.
Step 2 (--finish, after the restart): makes RANR Home the default page. It writes nothing that is already right.
--check reads it all back. Only LOGERR=0 counts as landed.
--rollback puts the old files and the old default back. If any one of them cannot be put back it says STOP and
changes nothing; it never says ROLLED BACK over a skipped restore.

The shell part leaves beside this file: money.switch (the switch line's value) and money.word (a value typed after
the file name, else empty).
"""
import json
import os
import pathlib
import time

from common import (Refused, Undo, archive, config_report, diag, judge_config, load_json, log_errors, run, save_json,
                    sha, write)

HERE = pathlib.Path(__file__).resolve().parent
PKG = "packages/ranr_home_s2a.yaml"
DASH = "dashboards/ranr_home.yaml"
MONEY = "dashboards/ranr_home_views/40_money.yaml"
S2A_RECORD = "ranr_backup/S2a.installed.json"
DASH_RECORD = "ranr_backup/dash.installed.json"
S2D_RECORD = "ranr_backup/071-s2d.landed.json"
RECORD = "ranr_backup/cutover.installed.json"
ORIGINAL = "ranr_backup/cutover-original/ranr_home_s2a.yaml"
MONEY_ORIGINAL = "ranr_backup/cutover-original/40_money.yaml"
ADDRESS = "ranr-home"
STAGES = ("S2b", "S2c", "S2d")
CHOICES = ("any-login", "admin-only")
WORDS = ("ranr_home", "ranr-home", "lovelace")


def part(name: str) -> str:
    path = HERE / name
    return path.read_text().strip() if path.is_file() else ""


def wanted_s2d() -> str:
    return json.loads((HERE / "stage.json").read_text())["s2d_sha256"]


def digest(path: pathlib.Path) -> str:
    return sha(path.read_bytes()) if path.is_file() else ""


def gate(cfg: pathlib.Path) -> None:
    """Refused unless every tab is in and the Money page is the landed one, by exact sha."""
    stages = load_json(cfg / DASH_RECORD, {"stages": {}}).get("stages", {})
    missing = [s for s in STAGES if s not in stages]
    if missing:
        raise Refused("tabs not in place yet: " + ", ".join(missing))
    record = load_json(cfg / S2D_RECORD, None)
    if not record or record.get("sha256") != wanted_s2d():
        raise Refused(f"package 071-s2d sha {wanted_s2d()[:8]} is not on record")
    if record.get("landed") is not True or record.get("logerr") != "0":
        raise Refused("package 071-s2d is not landed with LOGERR=0; run its check")
    changed = [r for r, h in record["files"].items() if digest(cfg / r) != h]
    if changed:
        diag("changed", *changed)
        raise Refused("a Money page file changed since package 071 landed")


def opened(text: str) -> str:
    """The S2a package with the dashboard shown to everyone."""
    for old, new in (("show_in_sidebar: false", "show_in_sidebar: true"), ("require_admin: true", "require_admin: false")):
        if text.count(old) != 1:
            raise Refused("the S2a package file is not in the shape it was installed in")
        text = text.replace(old, new)
    return text


def admins(ha) -> list:
    return sorted(u["id"] for u in ha.ws("config/auth/list") if not u.get("system_generated") and u.get("is_active", True)
                  and (u.get("is_owner") or "system-admin" in u.get("group_ids", [])))


def money_view(original: bytes, choice: str, ha) -> bytes:
    """The Money tab's file for this choice. admin-only hides the TAB from other logins; it does not lock the sensors."""
    if choice == "any-login":
        return original
    mark = b"path: money\n"
    if original.count(mark) != 1 or b"\nvisible:" in original:
        raise Refused("the Money tab file is not in the shape package 071 left it")
    ids = admins(ha)
    if not ids:
        raise Refused("no administrator login found")
    return original.replace(mark, mark + ("visible:\n" + "".join(f"- user: {i}\n" for i in ids)).encode())


def shown_as(choice: str, ha) -> bool:
    """Does the loaded dashboard give the Money tab to the logins this choice says?"""
    config = ha.ws("lovelace/config", url_path=ADDRESS, force=True)
    view = next((v for v in config.get("views", []) if v.get("path") == "money"), None)
    if view is None:
        return False
    if choice == "any-login":
        return "visible" not in view
    return view.get("visible") == [{"user": i} for i in admins(ha)]


def note_money(cfg: pathlib.Path, value: str) -> None:
    """Keep the tab records true when this package rewrites the Money tab file."""
    dash = load_json(cfg / DASH_RECORD, None)
    if dash and MONEY in dash.get("stages", {}).get("S2d", {}).get("files", {}):
        dash["stages"]["S2d"]["files"][MONEY] = value
        save_json(cfg / DASH_RECORD, dash)
    landed = load_json(cfg / S2D_RECORD, None)
    if landed and MONEY in landed.get("files", {}):
        landed["files"][MONEY] = value
        save_json(cfg / S2D_RECORD, landed)


def reread(cfg: pathlib.Path) -> None:
    os.utime(cfg / DASH)                                       # HA re-reads a YAML dashboard when this time moves


def install(args, cfg: pathlib.Path, ha) -> str:
    gate(cfg)
    record = load_json(cfg / RECORD, {})
    choice = part("money.word") or record.get("money_tab") or part("money.switch")
    if choice not in CHOICES:
        raise Refused("the Money tab switch must read any-login or admin-only")
    path = cfg / PKG
    if not path.is_file():
        raise Refused("stage S2a is not in place")

    writes = {}
    package = path.read_bytes()
    if record.get("sha") != sha(package):                      # not opened yet
        if load_json(cfg / S2A_RECORD, {}).get("files", {}).get(PKG) != sha(package):
            raise Refused("the S2a package file was changed by hand")
        writes[PKG] = opened(package.decode()).encode()
    current = (cfg / MONEY).read_bytes()
    if record.get("money_orig_sha"):
        if digest(cfg / MONEY_ORIGINAL) != record["money_orig_sha"]:
            raise Refused("the kept copy of the Money tab does not match its sha")
        original = (cfg / MONEY_ORIGINAL).read_bytes()
    else:
        original = current
    money = money_view(original, choice, ha)
    if money != current:
        writes[MONEY] = money

    since = record.get("at") or time.time()
    if not writes:
        record["money_tab"] = choice
        save_json(cfg / RECORD, record)
        return f"OK LOGERR={log_errors(ha, since, WORDS)} already open money={choice}; after a restart run: finish"

    before = config_report(cfg, args.hass)
    if PKG in writes:
        write(cfg / ORIGINAL, package)
    if not record.get("money_orig_sha"):
        write(cfg / MONEY_ORIGINAL, original)
    previous = {PKG: package, MONEY: current}
    try:
        for rel, data in writes.items():
            write(cfg / rel, data)
        checked = judge_config(before, config_report(cfg, args.hass))
        reread(cfg)
        if not shown_as(choice, ha):
            raise Undo("the loaded Money tab does not match the switch")
    except BaseException as e:
        for rel in writes:
            write(cfg / rel, previous[rel])
        reread(cfg)
        return f"UNDONE: {e if isinstance(e, (Undo, Refused)) else type(e).__name__}"
    if PKG in writes:
        record.update(sha=sha(writes[PKG]), old_sha=sha(package))
    record.update(at=since, money_tab=choice, money_sha=sha(money), money_orig_sha=sha(original), landed=False)
    save_json(cfg / RECORD, record)
    note_money(cfg, sha(money))
    logerr = log_errors(ha, since, WORDS)
    verdict = "OK" if checked == "OK" and logerr == "0" else "CHECK"
    owed = "OWED restart HA, then: finish" if PKG in writes else "no restart; now: check"
    return f"{verdict} LOGERR={logerr} chk={checked} money={choice}; {owed}"


def defaults(ha) -> dict:
    return {"house": (ha.ws("frontend/get_system_data", key="core") or {}).get("value") or {},
            "own": (ha.ws("frontend/get_user_data", key="core") or {}).get("value") or {}}


def set_default(ha, kind: str, value: dict) -> None:
    ha.ws("frontend/set_system_data" if kind == "house" else "frontend/set_user_data", key="core", value=value)


def finish(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("sha"):
        raise Refused("run the first step, then restart HA")
    gate(cfg)
    ha.need_admin()
    panel = ha.ws("get_panels").get(ADDRESS)
    if not panel or panel.get("require_admin") is not False:
        raise Refused("HA has not been restarted since the first step")
    now = defaults(ha)
    record.setdefault("previous", {k: v.get("default_panel") for k, v in now.items()})
    save_json(cfg / RECORD, record)
    changed = []                                               # the house default is often ranr-home already
    if now["house"].get("default_panel") != ADDRESS:
        set_default(ha, "house", {**now["house"], "default_panel": ADDRESS})
        changed.append("house")
    if now["own"].get("default_panel") not in (None, ADDRESS):     # a person's own choice would win over the house's
        set_default(ha, "own", {**now["own"], "default_panel": ADDRESS})
        changed.append("token-user")
    diag("default set for", *(changed or ["nobody: already ranr-home"]))
    logerr = log_errors(ha, record["at"], WORDS)
    return f"OK LOGERR={logerr} default=ranr-home changed={'+'.join(changed) or 'none'}; run: check"


def check(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("sha"):
        return "CHECK BAD: not installed"
    panel = ha.ws("get_panels").get(ADDRESS) or {}
    now = defaults(ha)
    opens = "all" if panel.get("require_admin") is False else "NOT-ALL"
    default = "ranr-home" if (now["house"].get("default_panel") == ADDRESS
                              and now["own"].get("default_panel") in (None, ADDRESS)) else "NOT-SET"
    package = "ok" if digest(cfg / PKG) == record["sha"] else "CHANGED"
    choice = record["money_tab"]
    money = choice if digest(cfg / MONEY) == record["money_sha"] and shown_as(choice, ha) else "WRONG"
    try:
        gate(cfg)
        s2d = "ok"
    except Refused as e:
        diag("s2d", str(e))
        s2d = "NO"
    logerr = log_errors(ha, record["at"], WORDS)
    ok = (opens == "all" and default == "ranr-home" and package == "ok" and money == choice and s2d == "ok"
          and logerr == "0")
    record["landed"] = ok
    save_json(cfg / RECORD, record)
    if ok:
        return f"CHECK OK LOGERR=0 LANDED open=all default=ranr-home money={choice}"
    return f"CHECK BAD LOGERR={logerr} NOT landed open={opens} default={default} pkg={package} money={money} s2d={s2d}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("sha"):
        return "NOTHING TO ROLL BACK"
    if "previous" in record and ha is None:
        raise Refused("HA is not answering, so the default page cannot be put back")

    # everything is judged before anything is changed
    restore, bad = [], []
    for rel, copy, old, new, name in ((PKG, ORIGINAL, record["old_sha"], record["sha"], "package file"),
                                      (MONEY, MONEY_ORIGINAL, record["money_orig_sha"], record["money_sha"], "Money tab file")):
        now = digest(cfg / rel)
        if now == old:
            continue
        if now != new:
            bad.append(f"{name} (changed by hand)")
        elif digest(cfg / copy) != old:
            bad.append(f"{name} (backup sha mismatch)")
        else:
            restore.append((rel, copy, old))
    if bad:
        raise Refused("rollback cannot restore " + ", ".join(bad))

    since = time.time()
    try:
        archive(cfg, [rel for rel, _, _ in restore], "cutover-rolledback", copy=True)
        for rel, copy, old in restore:
            write(cfg / rel, (cfg / copy).read_bytes())
            if digest(cfg / rel) != old:
                raise Undo("a restored file does not read back")
        note_money(cfg, record["money_orig_sha"])
        reread(cfg)
        if "previous" in record:
            now = defaults(ha)
            for kind, page in record["previous"].items():
                if now[kind].get("default_panel") == ADDRESS:
                    value = {k: v for k, v in now[kind].items() if k != "default_panel"}
                    if page:
                        value["default_panel"] = page
                    set_default(ha, kind, value)
    except Exception as e:
        return f"FAILED: rollback stopped part way ({type(e).__name__}); record kept, run rollback again"
    save_json(cfg / RECORD, {})
    logerr = "unread" if ha is None else log_errors(ha, since, WORDS)
    return f"ROLLED BACK LOGERR={logerr} files={len(restore)}; OWED restart HA"


def main(argv=None) -> int:
    return run("062-cutover", {"": install, "finish": finish, "check": check, "rollback": rollback}, argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
printf '%s\n' "$WORD" > "$STAGE/money.word"
printf '%s\n' "$MONEY_TAB" > "$STAGE/money.switch"
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# a stuck run must never block the packages behind it: give up after 25 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/cutover.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 062-cutover FAILED: no result line (stopped or timed out); diag=work/062-cutover.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "062-cutover" "$LAST" "$SELF_SHA"
echo "package 062-cutover done"
