#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 060r2-s5: S5 device add-ons rev 2: tuya-local from a custom source, idle.
# Never restarts Home Assistant, never deletes. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0060-dashboard-finish.md.
# In Termux on the phone:  bash ~/puller/work/pkg-060r2-s5.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-060r2-s5.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-060r2-s5"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/060r2-s5.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "060r2-s5" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "id": "S5",
 "label": "060r2-s5",
 "addons": [
  {
   "repo": "make-all/tuya-local",
   "category": "integration",
   "version": "latest"
  },
  {
   "repo": "rospogrigio/localtuya",
   "category": "integration",
   "blocked": "already installed (Home Assistant lists its update entity)"
  },
  {
   "repo": "ollo69/ha-smartthinq-sensors",
   "category": "integration",
   "blocked": "already installed (Home Assistant lists its update entity)"
  },
  {
   "repo": "artem-sedykh/mini-climate-card",
   "category": "plugin",
   "blocked": "no screen uses this card (the plan installs only cards a screen uses)"
  }
 ]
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
cat > "$STAGE/addons.py" <<'RANR_EOF'
"""RANR Home S3-S6: install a stage's add-ons through HA's own Marketplace, IDLE. Nothing is configured, added as
an integration, or switched on: each behaviour waits for the owner's tap.

    printf %s "$TOKEN" | python addons.py [--check | --rollback]

stage.json names the add-ons. A version is never guessed: each add-on installs only at the release written in
stage.json (read from this house's own Marketplace when the package was built; "latest" means the release that
Marketplace reports when the package runs, for an add-on it did not list beforehand) or, if the phone has a
~/puller/pins/<stage>.json ({"owner/name": "release tag"}), at the release written there. An add-on with neither,
or with a blocker, is never installed.
"""
import json
import pathlib
import time

from common import Refused, diag, load_json, log_errors, run, save_json

HERE = pathlib.Path(__file__).resolve().parent


def spec() -> dict:
    return json.loads((HERE / "stage.json").read_text())


def pins() -> dict:
    path = HERE / "pins.json"
    try:
        data = json.loads(path.read_text()) if path.is_file() else {}
        return {k: str(v).strip() for k, v in data.items() if str(v).strip()}
    except (ValueError, AttributeError):
        raise Refused("the pins file is not readable JSON")


def record_path(cfg: pathlib.Path, stage: dict) -> pathlib.Path:
    return cfg / "ranr_backup" / f"{stage['id']}.addons.json"


def plan(stage: dict, pinned: dict):
    """(ready to install, [(repo, why it is left out)])."""
    ready, left = [], []
    for item in stage["addons"]:
        if item.get("blocked"):
            left.append((item["repo"], item["blocked"]))
        elif not (pinned.get(item["repo"]) or item.get("version")):
            left.append((item["repo"], "no release pinned"))
        else:
            ready.append({**item, "version": pinned.get(item["repo"]) or item["version"]})
    return ready, left


def listing(ha) -> dict:
    return {str(r.get("full_name", "")).lower(): r for r in ha.ws("marketplace/repositories/list")}


def same(installed, pinned) -> bool:
    return str(installed or "").lstrip("v") == str(pinned).lstrip("v")


def install(args, cfg: pathlib.Path, ha) -> str:
    stage = spec()
    ready, left = plan(stage, pins())
    for repo, why in left:
        diag("left-out", repo, why)
    if not ready:
        if any(why == "no release pinned" for _, why in left):
            raise Refused(f"nothing to install: {len(left)} add-ons are unpinned or blocked")
        return f"OK nothing to install: all {len(left)} are already there, blocked or unused (see diag)"
    ha.need_admin()
    record = load_json(record_path(cfg, stage), {"installed": {}, "since": time.time()})
    have = listing(ha)
    done, failed, took = 0, 0, []
    for item in ready:
        key = item["repo"].lower()
        try:
            if key not in have:
                ha.ws("marketplace/repositories/add", repository=item["repo"], category=item["category"])
                have = listing(ha)
            repo = have.get(key)
            if not repo:
                raise Refused("Marketplace does not list it")
            want = item["version"]
            if want == "latest":
                if repo.get("installed"):
                    done += 1
                    continue
                want = repo.get("available_version")
                if not want:
                    raise Refused("Marketplace reports no release")
                took.append(f"{key.split('/')[-1]}={want}")
            if repo.get("installed") and same(repo.get("installed_version"), want):
                done += 1
                continue
            if repo.get("installed"):
                raise Refused(f"already installed at another version ({repo.get('installed_version')}); left alone")
            ha.ws("marketplace/repository/install", repository=str(repo["id"]), version=want)
            record["installed"][item["repo"]] = {"id": str(repo["id"]), "version": want}
            save_json(record_path(cfg, stage), record)
            done += 1
        except Refused as e:
            failed += 1
            diag("failed", item["repo"], str(e))
    logerr = log_errors(ha, record["since"], ("marketplace",))
    save_json(record_path(cfg, stage), record)
    verdict = "OK" if not failed and logerr == "0" else "CHECK"
    return f"{verdict} LOGERR={logerr} idle installed={done}/{len(ready)} failed={failed} left={len(left)}{''.join(' ' + t for t in took)}; OWED restart HA, then: check"


def check(args, cfg: pathlib.Path, ha) -> str:
    stage = spec()
    ready, left = plan(stage, pins())
    have = listing(ha)
    good = sum(bool(have.get(i["repo"].lower(), {}).get("installed"))
               and (i["version"] == "latest" or same(have[i["repo"].lower()].get("installed_version"), i["version"])) for i in ready)
    for item in ready:
        r = have.get(item["repo"].lower(), {})
        diag("addon", item["repo"], r.get("installed"), r.get("installed_version"), "want", item["version"])
    return f"RESTART-CHECK {'OK' if ready and good == len(ready) else 'CHECK'} at-pin={good}/{len(ready)} left={len(left)}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    stage = spec()
    record = load_json(record_path(cfg, stage), {"installed": {}})
    if not record["installed"]:
        return "NOTHING TO ROLL BACK"
    ha.need_admin()
    out = 0
    for repo, info in list(record["installed"].items()):
        try:
            ha.ws("marketplace/repository/uninstall", repository=info["id"])
            record["installed"].pop(repo)
            out += 1
        except Refused as e:
            diag("failed", repo, str(e))
    save_json(record_path(cfg, stage), record)
    return f"ROLLED BACK uninstalled={out} left={len(record['installed'])}; OWED restart HA"


def main(argv=None) -> int:
    return run(spec()["label"], {"": install, "check": check, "rollback": rollback}, offline=(), argv=argv)


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
# a pins file on the phone overrides the releases written below
if [ -s "$HOME/puller/pins/S5.json" ]; then cp "$HOME/puller/pins/S5.json" "$STAGE/pins.json"
else printf '{}' > "$STAGE/pins.json"; fi
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# a stuck run must never block the packages behind it: give up after 25 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/addons.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 060r2-s5 FAILED: no result line (stopped or timed out); diag=work/060r2-s5.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
case "$LAST" in "HIDE OK "*) LAST=${LAST%; diag=*} ;; esac
puller_report "060r2-s5" "$LAST" "$SELF_SHA"
echo "package 060r2-s5 done"
