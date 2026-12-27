#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 067r3-lightsloop-off: retires the lights rule "RANR lights always 100".
# Takes that one automation block out of packages/ranr_lights_full.yaml; every other byte stays. Needs the block
# as package 067r2 left it (or as before). The file is kept in ranr_backup first. HA's config check before and after.
# Never restarts Home Assistant, never deletes. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0121-pkg067r3-lightsloop-off.md.
# In Termux on the phone:  bash ~/puller/work/pkg-067r3-lightsloop-off.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-067r3-lightsloop-off.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-067r3-lightsloop-off"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/067r3-lightsloop-off.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "067r3-lightsloop-off" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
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
"""Package 067r3: the lights rule "RANR lights always 100" is retired.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install.py [--config /opt/haconfig] [--check | --rollback]

install     takes that one automation block out of packages/ranr_lights_full.yaml, and only if the block is byte for
            byte one this package knows (as package 067r2 left it, or as it was before). Every other byte stays.
            The whole file is copied into ranr_backup first. HA's own config check runs before and after.
            Automations are reloaded; Home Assistant is never restarted. Already gone = OK, nothing changed.
--check     says whether the block is present or absent. Changes nothing.
--rollback  puts the file back from that copy, if nobody has changed it since.

The last line is `RESULT: ...`.
"""
import pathlib
import re
import time

from common import (HA, Refused, Undo, archive, config_report, judge_config, load_json, log_errors, run, save_json,
                    sha, write)

LABEL = "067r3-lightsloop-off"
FILE = "packages/ranr_lights_full.yaml"
RECORD = "ranr_backup/067r3.installed.json"
RULE = "ranr_lights_always_100"
HAS_RULE = re.compile(rb"(?m)^[ \t]*(?:-[ \t]+)?id:[ \t]*[\"']?" + RULE.encode() + rb"[\"']?[ \t]*(?:#.*)?\r?$")

# The block, from its "- alias" line to its last line, as package 067r2 left it.
BLOCK = b"""  - alias: "RANR lights always 100"
    id: ranr_lights_always_100
    trigger:
      - platform: state
        entity_id:
          - light.bathroom_light_1
          - light.bathroom_light_2
          - light.hallway_light
          - light.kitchen_light_1
          - light.kitchen_light_2
          - light.dining_light
          - light.living_area_light_1
          - light.living_area_light_2
          - light.front_door_light
          - light.back_door_light
    condition:
      - condition: template
        value_template: "{{ trigger.to_state.state == 'on' and trigger.to_state.attributes.brightness is not none and trigger.to_state.attributes.brightness < 250 }}"
    action:
      - service: light.turn_on
        target:
          entity_id: "{{ trigger.entity_id }}"
        data:
          brightness_pct: 100
    mode: queued
    max: 10
"""
# ... and as it was before 067r2 (that package's rollback puts it back).
BLOCKS = (BLOCK, BLOCK.replace(b"brightness < 250 }}", b"brightness < 255 }}")
                      .replace(b"    mode: queued\n    max: 10\n", b"    mode: parallel\n"))


def block_present(data: bytes) -> bool:
    return bool(HAS_RULE.search(data))


def ends_here(rest: bytes) -> bool:
    """True when the next line that says anything is not indented into the block (another item, a section, the end)."""
    for line in rest.split(b"\n"):
        text = line.lstrip(b" \t")
        if text.strip() and not text.startswith(b"#"):
            return len(line) - len(text) <= 2
    return True


def without_block(data: bytes) -> bytes:
    """The same file with the known block cut out, or Refused. Nothing else moves."""
    for block in BLOCKS:
        at = data.find(block)
        if at < 0 or data.find(block, at + 1) >= 0:
            continue
        rest = data[at + len(block):]
        if (at == 0 or data[at - 1:at] == b"\n") and ends_here(rest):
            out = data[:at] + rest
            if not block_present(out):
                return out
    raise Refused("the lights block is not the one this package knows")


def read(cfg: pathlib.Path) -> bytes:
    if not (cfg / FILE).is_file():
        raise Refused("the lights file is not there")
    return (cfg / FILE).read_bytes()


def loaded(states: dict) -> dict:
    """Automations HA is running: {entity_id: rule id}. One removed from YAML stays listed as unavailable."""
    return {e: s["attributes"].get("id") for e, s in states.items()
            if e.startswith("automation.") and s["state"] != "unavailable"}


def rule_state(ha: HA) -> str:
    return next((s["state"] for e, s in ha.states().items() if e.startswith("automation.")
                 and s["attributes"].get("id") == RULE and s["state"] != "unavailable"), "gone")


def reload(ha: HA) -> None:
    ha.post("/api/services/automation/reload", {})
    time.sleep(3)


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    old = read(cfg)
    if not block_present(old):
        if rule_state(ha) == "gone":
            return "OK already absent; nothing changed"
        ha.need_admin()                                   # an earlier run stopped before its reload
        reload(ha)
        rule = rule_state(ha)
        if rule == "gone":
            return "OK already absent; reloaded automations, rule=gone"
        return f"CHECK block=absent but rule={rule} after a reload; it is defined elsewhere"
    new = without_block(old)
    ha.need_admin()
    others = {e for e, rule in loaded(ha.states()).items() if rule != RULE}
    since = time.time()
    before = config_report(cfg, args.hass)
    kept = archive(cfg, [FILE], "067r3-replaced", copy=True)
    if (kept / FILE).read_bytes() != old:
        raise Refused("the copy of the lights file did not read back")
    try:
        write(cfg / FILE, new)
        checked = judge_config(before, config_report(cfg, args.hass))
        reload(ha)
        now = loaded(ha.states())
        if RULE in now.values():
            raise Undo("the rule is still loaded")
        if others - set(now):
            raise Undo(f"{len(others - set(now))} other automations did not come back")
    except BaseException as e:
        write(cfg / FILE, old)
        reload(ha)
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}"
    save_json(cfg / RECORD, {"at": since, "backup": kept.name, "old": sha(old), "new": sha(new)})
    return f"OK chk={checked} block=removed others={len(others)}; no restart needed"


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    data = read(cfg)
    block = "present" if block_present(data) else "absent"
    rule = rule_state(ha)
    record = load_json(cfg / RECORD, None)
    if not record:
        return f"CHECK block={block} rule={rule}; not installed"
    logerr = log_errors(ha, record["at"], ("ranr lights", "ranr_lights"))
    file = "new" if sha(data) == record["new"] else "CHANGED"
    ok = block == "absent" and rule == "gone" and logerr == "0"
    return f"CHECK {'OK' if ok else 'BAD'} LOGERR={logerr} block={block} rule={rule} file={file}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "NOTHING TO ROLL BACK"
    kept = cfg / "ranr_backup" / record["backup"] / FILE
    if not kept.is_file() or sha(kept.read_bytes()) != record["old"]:
        raise Refused("the backup of the lights file is not there")
    if sha(read(cfg)) not in (record["new"], record["old"]):
        raise Refused("the lights file was changed since package 067r3")
    write(cfg / FILE, kept.read_bytes())
    archive(cfg, [RECORD], "067r3-rolledback")
    if ha is None:
        return "ROLLED BACK file; OWED reload automations"
    reload(ha)
    return f"ROLLED BACK block=present rule={rule_state(ha)}"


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
  *) LAST="RESULT: 067r3-lightsloop-off FAILED: no result line (stopped or timed out); diag=work/067r3-lightsloop-off.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "067r3-lightsloop-off" "$LAST" "$SELF_SHA"
echo "package 067r3-lightsloop-off done"
