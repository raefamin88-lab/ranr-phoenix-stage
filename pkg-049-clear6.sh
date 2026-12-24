#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 049-clear6: clears SIX old warnings in Settings -> Repairs, and nothing else.
# Each is matched on the live repairs list by identity (domain + issue id), held here as sha256, never by title.
# "Clear" is the Submit button: the warning comes back if the fault happens again. It is not "Ignore".
# A phone warning is KEPT if that phone's action is missing at the time of the run (then the warning is true).
# Records the six in ranr_backup first. A cleared warning cannot be put back by hand: there is no rollback.
# Changes no config, no automation, no dashboard. NO restart, nothing is stopped.
# Source and notes: RANR repo, muse/workers/code/outbox/0050-clear-six-warnings.md.
# In Termux on the phone:  bash ~/puller/work/pkg-049-clear6.sh              (run it again: safe)
if [ -n "$1" ]; then
  echo "usage: pkg-049-clear6.sh   (no rollback: a cleared warning returns only if the fault happens again)"; exit 2
fi
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-049-clear6.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-clear6"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/049-clear6.diag"
if ! mkdir -p "$STAGE"; then
  puller_report "049-clear6" "RPR STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/clear6.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Clear six old Home Assistant Repairs warnings, and nothing else. Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python clear6.py [--config /opt/haconfig]

Each warning is picked from the LIVE repairs list by its identity, domain + issue id, never by title or description.
The package is published in a public place and the ids hold a name, so it carries sha256("domain/issue_id") of the
six, not the ids.

"Clear" is what Submit does in Settings -> Repairs: HA deletes the warning, and raises it again if the fault happens
again. It is NOT "Ignore": an ignored warning stays hidden when the fault comes back.
It never restarts, never edits a file of HA's, never prints the token.
Lines before the last one are the diagnostics; the last line is `RESULT: ...` (185 characters).
"""
import argparse
import datetime as dt
import asyncio
import hashlib
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.request

TARGETS = (  # short name, sha256 of "domain/issue_id", the phone action named in the warning must exist
    ("bins", "99564ab947e3df278c1775924a008312c670816b870d6e6c01e593e04d75750e", True),
    ("heater", "84ae37c0c093f80b10d26d4c461acbf4164babb272b66b946521271748afc6a5", True),
    ("checks", "191f1cc01350f6cda9619072d4cec09984d3b956abfa6f113b133258a523558b", False),
    ("burst", "9946e87ecf4c2f1976ab3793f86aaf25c1c4518eb7ac1fb444e9c398d4db7970", False),
    ("zback", "33be39c3d585038bd82b5244a79b866150ea62a9e21a19fbcda95789f4df117f", False),
    ("zdrop", "0e16c732f5d81ada9db7cad983bec792a1983e94e26c4a1f3479885a7bfb5780", False),
)
KIND = "service_not_found"
REGISTRY = ".storage/repairs.issue_registry"
DIAG = "diag=work/049-clear6.diag"
LOG_WORDS = ("repairs", "issue_registry", "issue registry", "data_entry_flow")
SAVE_WAIT_S = 60                                                     # HA writes the registry 10 s after a change


class Refused(Exception):
    """Stop before anything is changed."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


class HA:
    cleared_one = False                                              # after this, "nothing changed" is untrue

    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def http(self, method: str, path: str, data=None):
        """(status, body). A refusal is an answer, not a crash."""
        headers = {"Authorization": "Bearer " + self.token, "Content-Type": "application/json"}
        body = None if data is None else json.dumps(data).encode()
        request = urllib.request.Request(self.url + path, data=body, headers=headers, method=method)
        try:
            with self.open(request, timeout=60) as r:
                return r.status, json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, None

    def get(self, path):
        status, body = self.http("GET", path)
        if status != 200:
            raise Refused(f"HA answered {status} to {path}")
        return body

    def ws(self, message: dict):
        """(True, result) or (False, HA's error code)."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=32 * 1024 * 1024) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    await sock.send_json({"id": 1, **message})
                    while True:
                        reply = await sock.receive_json()
                        if reply.get("id") == 1 and reply.get("type") == "result":
                            break
                    if reply.get("success"):
                        return True, reply.get("result")
                    return False, str((reply.get("error") or {}).get("code"))[:40]

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())

    def issues(self) -> dict:
        """The live repairs list, by (domain, issue_id)."""
        ok, value = self.ws({"type": "repairs/list_issues"})
        if not ok:
            raise Refused(f"HA refused the repairs list ({value})")
        return {(i["domain"], i["issue_id"]): i for i in value["issues"]}


# ------------------------------------------------------------------------------------------ readings
def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def identity(key) -> str:
    return hashlib.sha256("/".join(key).encode()).hexdigest()


def action_of(issue: dict) -> str:
    """The missing action an automation warning names, e.g. notify.x."""
    return issue["issue_id"].rsplit(f"_{KIND}_", 1)[1]


def saved_keys(path: pathlib.Path) -> set:
    """The warnings HA has written to disk."""
    return {(i["domain"], i["issue_id"]) for i in json.loads(path.read_text())["data"]["issues"]}


def log_errors(ha: HA, since: float, names: list) -> str:
    """LOGERR: errors since this run began that name repairs or one of the warnings. HA keeps at most 50 rows, so a
    full log cannot prove there were none: then the count carries a +. Only "0" is clean."""
    try:
        ok, rows = ha.ws({"type": "system_log/list"})
        bad = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since]
        ours = []
        for r in bad:
            text = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if any(w in text for w in (*LOG_WORDS, *names)):
                ours.append(r)
                diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log rows", len(rows), "errors since start", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def saved_without(path: pathlib.Path, keys: set) -> bool:
    """Wait for HA to write the registry without the cleared warnings, so a sudden stop cannot bring them back."""
    end = time.time() + SAVE_WAIT_S
    while True:
        try:
            if not keys & saved_keys(path):
                return True
        except (OSError, ValueError, KeyError, TypeError):
            pass
        if time.time() > end:
            return False
        time.sleep(1)


# ------------------------------------------------------------------------------------------ the work
def submit(ha: HA, key) -> str:
    """Press Submit on one warning. 'cleared', 'gone' or 'FAILED'."""
    status, form = ha.http("POST", "/api/repairs/issues/fix", {"handler": key[0], "issue_id": key[1]})
    if status in (401, 403):
        raise Refused(f"HA refused the token ({status}); it needs admin rights")
    if status != 200:
        diag("open", status)
        return "gone" if key not in ha.issues() else "FAILED"
    flow = f"/api/repairs/issues/fix/{form.get('flow_id')}"
    # only the plain "are you sure" step, which changes nothing but the warning; any other fix is left alone
    if form.get("type") != "form" or form.get("step_id") != "confirm" or form.get("data_schema"):
        diag("unexpected fix step", form.get("type"), form.get("step_id"))
        ha.http("DELETE", flow)
        return "FAILED"
    status, done = ha.http("POST", flow, {})
    if status != 200 or done.get("type") != "create_entry":
        diag("submit", status)
        return "FAILED"
    ha.cleared_one = True
    return "cleared"


def clear(cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    before = ha.issues()
    by_id = {identity(k): k for k in before}
    actions = {f"{d['domain']}.{name}" for d in ha.get("/api/services") for name in d["services"]}

    # ---- which of the six are there, before anything is touched
    state, todo = {}, {}
    for name, digest, need_action in TARGETS:
        key = by_id.get(digest)
        if key is None:
            state[name] = "gone"
            continue
        issue = before[key]
        diag(name, "present", "/".join(key), "ignored", issue.get("ignored"))
        if not issue.get("is_fixable") or issue.get("translation_key") != KIND:
            diag(name, "kept: not the kind of warning expected")
            state[name] = "KEPT"
        elif need_action and action_of(issue) not in actions:
            diag(name, "kept: its phone action is missing right now, so the warning is true")
            state[name] = "KEPT"
        else:
            todo[name] = key
    others = {k: v.get("ignored") for k, v in before.items() if identity(k) not in {t[1] for t in TARGETS}}
    diag("listed", len(before), "targets present", len(todo), "others", len(others))

    saved = ""
    if todo:
        # ---- a record first (a cleared warning cannot be put back by hand)
        folder = cfg / "ranr_backup" / f"049-clear6-{stamp()}"
        folder.mkdir(parents=True)
        source = cfg / REGISTRY
        if not source.is_file():
            raise Refused("HA's saved list of warnings was not found")
        data = source.read_bytes()
        (folder / source.name).write_bytes(data)
        (folder / "cleared.json").write_text(json.dumps([before[k] for k in todo.values()], indent=1, default=str))
        if (folder / source.name).read_bytes() != data or not (folder / "cleared.json").stat().st_size:
            raise Refused("the record did not read back")
        saved = f" saved=ranr_backup/{folder.name}"
        diag("record", folder.name)
        for name, key in todo.items():
            state[name] = submit(ha, key)

    # ---- read back
    after = ha.issues() if todo else before
    problems = []
    for name, key in todo.items():
        if key in after:
            state[name] = "FAILED"
    cleared = {todo[n] for n in todo if state[n] == "cleared"}
    if cleared and not saved_without(cfg / REGISTRY, cleared):
        problems.append("not-saved-yet")
    changed = [k for k, ignored in others.items() if k not in after or after[k].get("ignored") != ignored]
    for key in changed:
        diag("other warning changed", "/".join(key))
    if changed:
        problems.append(f"others-differ={len(changed)}")
    # action warnings on automations that are not one of the six, so a renamed one cannot hide behind "gone"
    left = [k for k, v in after.items() if k[0] == "automation" and v.get("translation_key") == KIND
            and identity(k) not in {t[1] for t in TARGETS}]
    for key in left:
        diag("another action warning, not touched", "/".join(key))
    if "KEPT" in state.values():
        problems.append("kept")
    if "FAILED" in state.values():
        problems.append("failed")

    names = [k[1].split(f"_{KIND}_")[0] for k in todo.values()]
    logerr = log_errors(ha, since, names)
    items = " ".join(f"{name}={state[name]}" for name, _, _ in TARGETS)
    tail = f"others={len(others) - len(changed)} same autoleft={len(left)}"
    if problems or logerr != "0":
        return f"RPR CHECK LOGERR={logerr} {items}; {','.join(problems) or 'see log'}; {DIAG}"
    if not todo:
        return f"RPR OK LOGERR=0 {items}; {tail}; nothing changed"
    return f"RPR OK LOGERR=0 {items}; {tail};{saved}"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code, ha = 0, None
    diag("run", stamp())
    try:
        if not token:
            raise Refused("no local HA token")
        ha = HA(args.url, token)
        try:
            info = ha.get("/api/config")
        except Exception:
            raise Refused("the local HA API did not answer")
        if info.get("state") != "RUNNING" or info.get("recovery_mode") or info.get("safe_mode"):
            raise Refused("HA is not fully running (starting, recovery or safe mode)")
        result = clear(cfg, ha)
    except Refused as e:
        if ha and ha.cleared_one:
            result, code = f"RPR FAILED: midway, {e}; look at Repairs before anything else; {DIAG}", 1
        else:
            result, code = f"RPR STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"RPR FAILED: {type(e).__name__}; look at Repairs before anything else; {DIAG}", 1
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
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/clear6.py" \
  --config /opt/haconfig 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: RPR FAILED: no result line; diag=work/049-clear6.diag" ;;
esac
puller_report "049-clear6" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 049 done"
