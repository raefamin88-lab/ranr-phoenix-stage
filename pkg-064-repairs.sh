#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 064-repairs: dismisses (HA's own "Ignore") Spook's missing-reference warnings in
# Settings -> Repairs, one at a time, and names every one. Every other warning is left and named.
# Dismissed means hidden, not fixed: the automation or script still points at the thing that is gone.
# Spook warnings that are not about a missing reference (empty area, open /local/ files, welcome) stay showing.
# Copies HA's repairs registry into ranr_backup first and STOPS, changing nothing, if it cannot be read.
# Never restarts Home Assistant, never deletes, changes no config, no automation, no dashboard.
# Source and notes: RANR repo, muse/workers/code/outbox/0064-repairs-cleanup.md.
# In Termux on the phone:  bash ~/puller/work/pkg-064-repairs.sh              (run it again: safe)
#   look only:             bash ~/puller/work/pkg-064-repairs.sh check
#   show them again:       bash ~/puller/work/pkg-064-repairs.sh rollback
MODE=""
TAIL=""
case "$1" in
  "") ;;
  check) MODE="--check"; TAIL="-check" ;;
  rollback) MODE="--rollback"; TAIL="-rollback" ;;
  *) echo "usage: pkg-064-repairs.sh [check | rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-064-repairs.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-064-repairs"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/064-repairs.diag"
LIST="$HOME/puller/work/064-repairs-list$TAIL.txt"
mkdir -p "$HOME/puller/work"
if ! mkdir -p "$STAGE"; then
  puller_report "064-repairs" "REPAIRS STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/repairs.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Dismiss Spook's missing-reference repair warnings, one by one. Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python repairs.py [--config /opt/haconfig] [--check | --rollback]

The list to work from is HA's saved repairs registry (.storage/repairs.issue_registry). The file is only ever READ:
HA holds the registry in memory and would write over an edit. Each warning is dismissed through HA's own
`repairs/ignore_issue` command, the same as pressing Ignore, so --rollback can show it again.

Which ones: domain `spook` AND an issue id holding `_unknown_` (something named that is not there: entity, user,
action, icon, tracker). Anything else, Spook or not, is left alone and named.

It never prints the token. Lines before the last one are diagnostics; `DIAG item ...` lines are the per-warning
list; the last line is `RESULT: ...` (185 characters at most).
"""
import argparse
import asyncio
import datetime as dt
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.request

TAG = "064-repairs"
REGISTRY = ".storage/repairs.issue_registry"
RECORD_REL = "ranr_backup/064-repairs.dismissed.json"
DIAG = f"diag=work/{TAG}.diag"
LOG_WORDS = ("repairs", "issue_registry", "issue registry")
SAVE_WAIT_S = 60                                                     # HA writes the registry some seconds after


class Refused(Exception):
    """Stop before anything is changed."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def item(what: str, key, note: str = "") -> None:
    """One line of the per-warning list. An id can never break the line."""
    diag("item", what, " ".join("/".join(key).split()), *([note] if note else []))


class HA:
    changed_one = False                                              # after this, "nothing changed" is untrue

    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def get(self, path):
        request = urllib.request.Request(self.url + path, headers={"Authorization": "Bearer " + self.token})
        with self.open(request, timeout=60) as r:
            return json.loads(r.read() or b"null")

    def session(self, messages, each=None):
        """One websocket session, one message at a time. [(True, result) or (False, HA's error code)]."""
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
                            reply = await asyncio.wait_for(sock.receive_json(), 60)
                            if reply.get("id") == n and reply.get("type") == "result":
                                break
                        ok = bool(reply.get("success"))
                        out.append((ok, reply.get("result") if ok else str((reply.get("error") or {}).get("code"))[:40]))
                        if each:
                            each(n - 1, *out[-1])
                    return out

        async def bounded():
            return await asyncio.wait_for(go(), 600)

        return asyncio.run(bounded())

    def issues(self) -> dict:
        """The live repairs list (only warnings that are showing or ignored), by (domain, issue_id)."""
        ok, value = self.session([{"type": "repairs/list_issues"}])[0]
        if not ok:
            raise Refused(f"HA refused the repairs list ({value})")
        return {(i["domain"], i["issue_id"]): i for i in value["issues"]}


# ------------------------------------------------------------------------------------------ readings
def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def is_target(key) -> bool:
    return key[0] == "spook" and "_unknown_" in key[1]


def read_registry(path: pathlib.Path):
    """(the file's bytes, {(domain, issue_id): dismissed_version}). Anything unexpected stops the run."""
    try:
        data = path.read_bytes()
        rows = json.loads(data)["data"]["issues"]
        entries = {}
        for row in rows:
            domain, issue_id = row["domain"], row["issue_id"]
            if not isinstance(domain, str) or not isinstance(issue_id, str):
                raise TypeError
            entries[(domain, issue_id)] = row.get("dismissed_version")
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        diag("registry", type(e).__name__)
        raise Refused("the repairs registry could not be read")
    return data, entries


def is_ignored(key, entries: dict, live: dict) -> bool:
    """HA's memory when the warning is showing there, else the saved file."""
    return bool(live[key].get("ignored")) if key in live else entries.get(key) is not None


def saved_as(path: pathlib.Path, keys: list, ignored: bool) -> bool:
    """Wait for HA to write the registry, so a sudden stop cannot lose the change."""
    end = time.time() + SAVE_WAIT_S
    while True:
        try:
            entries = read_registry_quietly(path)
            if all((entries[k] is not None) == ignored for k in keys if k in entries):
                return True
        except (OSError, ValueError, KeyError, TypeError):
            pass
        if time.time() > end:
            return False
        time.sleep(1)


def read_registry_quietly(path: pathlib.Path) -> dict:
    return {(i["domain"], i["issue_id"]): i.get("dismissed_version")
            for i in json.loads(path.read_bytes())["data"]["issues"]}


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since this run began that name repairs. HA keeps at most 50 rows, so a full log cannot prove
    there were none: then the count carries a +. Only "0" is clean."""
    try:
        ok, rows = ha.session([{"type": "system_log/list"}])[0]
        bad = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since]
        ours = [r for r in bad if any(w in " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source"))
                                      .lower() for w in LOG_WORDS)]
        for r in ours:
            diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log rows", len(rows), "errors since start", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def left_words(keys: list, room: int) -> str:
    """Name what was left: other integrations in full, Spook as a count. What does not fit becomes +N."""
    names = [f"{d}:{i}" for d, i in sorted(keys) if d != "spook"]
    spook = sum(1 for d, _ in keys if d == "spook")
    if spook:
        names.append(f"spook={spook}")
    out = []
    for n, name in enumerate(names):
        if len(" ".join(out + [name])) + (6 if n + 1 < len(names) else 0) > room:
            return " ".join(out + [f"+{len(names) - n} more"])
        out.append(name)
    return " ".join(out) or "none"


def result_line(head: str, list_name: str, left: list) -> str:
    start = f"{head} list=work/{list_name} left "
    return start + left_words(left, 185 - len(start))


# ------------------------------------------------------------------------------------------ the work
def switch(ha: HA, keys: list, ignore: bool) -> dict:
    """Ignore (or show again) one warning after another. {key: 'done' | 'gone' | 'FAILED'}."""
    state = {}

    def each(n, ok, value):
        key = keys[n]
        state[key] = "done" if ok else "gone" if value == "unknown_issue" else "FAILED"
        ha.changed_one = ha.changed_one or ok
        word = {"done": "dismissed" if ignore else "shown-again", "gone": "gone", "FAILED": "FAILED"}[state[key]]
        item(word, key, "" if ok else str(value))

    if keys:
        ha.session([{"type": "repairs/ignore_issue", "domain": d, "issue_id": i, "ignore": ignore}
                    for d, i in keys], each)
    return state


def save_record(path: pathlib.Path, keys) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".ranr-new")
    tmp.write_text(json.dumps(sorted(map(list, keys)), indent=1))
    os.replace(tmp, path)


def load_record(path: pathlib.Path) -> set:
    if not path.is_file():
        return set()
    try:
        return {(d, i) for d, i in json.loads(path.read_text())}
    except (OSError, ValueError, TypeError) as e:
        diag("record", type(e).__name__)
        raise Refused("the record of earlier dismissals could not be read")


def dismiss(cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    data, entries = read_registry(cfg / REGISTRY)
    live = ha.issues()
    targets = sorted(k for k in entries if is_target(k))
    left = sorted(k for k in entries if not is_target(k))
    already = [k for k in targets if is_ignored(k, entries, live)]
    todo = [k for k in targets if k not in already]
    fresh = sorted(k for k in live if k not in entries)              # raised too recently to be in the file
    others = {k: is_ignored(k, entries, live) for k in left}
    diag("registry", len(entries), "showing", len(live), "spook missing-reference", len(targets), "to do", len(todo))

    if todo:
        # ---- the backup and the record come first
        folder = cfg / "ranr_backup" / f"{TAG}-{stamp()}"
        folder.mkdir(parents=True)
        copy = folder / "repairs.issue_registry"
        copy.write_bytes(data)
        if copy.read_bytes() != data:
            raise Refused("the backup of the registry did not read back")
        diag("backup", f"ranr_backup/{folder.name}/{copy.name}")
        record = cfg / RECORD_REL
        earlier = load_record(record)
        save_record(record, earlier | set(todo))

    state = switch(ha, todo, True)

    # ---- read back
    problems = []
    after = ha.issues() if todo else live
    for key in todo:
        if key in after and not after[key].get("ignored"):
            state[key] = "FAILED"
            item("FAILED", key, "still-showing")
    done = [k for k in todo if state.get(k) == "done"]
    if done and not saved_as(cfg / REGISTRY, done, True):
        problems.append("not-saved-yet")
    if todo:
        save_record(record, earlier | set(done))
    for key in already:
        item("already-dismissed", key)
    for key in left:
        item("left", key, "ignored-earlier" if others[key] else "")
    for key in fresh:
        item("new-not-touched", key)
    saved = read_registry_quietly(cfg / REGISTRY)
    changed = [k for k in left if (k in after and bool(after[k].get("ignored")) != others[k])
               or (k in saved and (saved[k] is not None) != (entries[k] is not None))]
    for key in changed:
        item("CHANGED-BY-SOMETHING", key)
    if changed:
        problems.append(f"left-differ={len(changed)}")
    failed = sum(1 for k in todo if state.get(k) == "FAILED")
    if failed:
        problems.append(f"failed={failed}")

    logerr = log_errors(ha, since)
    counts = f"dismissed={len(done)} already={len(already)}"
    gone = len(todo) - len(done) - failed
    if gone:
        counts += f" gone={gone}"
    if fresh:
        counts += f" new={len(fresh)}"
    good = not problems and logerr == "0"
    words = "" if good else f" {','.join(problems) or 'see-diag'}"
    return result_line(f"REPAIRS {'OK' if good else 'CHECK'} LOGERR={logerr} {counts}{words}",
                       f"{TAG}-list.txt", left)


def check(cfg: pathlib.Path, ha: HA) -> str:
    """Look only."""
    _, entries = read_registry(cfg / REGISTRY)
    live = ha.issues()
    keys = sorted(set(entries) | set(live))
    showing = [k for k in keys if is_target(k) and k in live and not live[k].get("ignored")]
    for key in keys:
        word = "showing" if key in live and not live[key].get("ignored") else \
            "dismissed" if is_ignored(key, entries, live) else "not-showing"
        item(word, key, "" if is_target(key) else "left")
    return result_line(f"REPAIRS CHECK-ONLY spook-missing-showing={len(showing)}", f"{TAG}-list-check.txt",
                       [k for k in keys if not is_target(k)])


def rollback(cfg: pathlib.Path, ha: HA) -> str:
    """Show again exactly what this package dismissed."""
    record = cfg / RECORD_REL
    keys = sorted(load_record(record))
    if not keys:
        return "REPAIRS NOTHING TO ROLL BACK"
    since = time.time()
    read_registry(cfg / REGISTRY)
    state = switch(ha, keys, False)
    after = ha.issues()
    done = [k for k in keys if state.get(k) == "done" and not (k in after and after[k].get("ignored"))]
    failed = sum(1 for k in keys if state.get(k) == "FAILED" or (k in after and after[k].get("ignored")))
    saved = saved_as(cfg / REGISTRY, done, False)
    if not failed:
        os.replace(record, record.with_name(f"064-repairs.dismissed.undone-{stamp()}.json"))
    logerr = log_errors(ha, since)
    good = not failed and saved and logerr == "0"
    return (f"REPAIRS {'ROLLED BACK' if good else 'CHECK rollback:'} LOGERR={logerr} shown-again={len(done)} "
            f"gone={len(keys) - len(done) - failed} failed={failed} list=work/{TAG}-list-rollback.txt")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    group = ap.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true")
    group.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code, ha = 0, None
    diag("run", stamp(), "mode", "check" if args.check else "rollback" if args.rollback else "install")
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
        work = check if args.check else rollback if args.rollback else dismiss
        result = work(cfg, ha)
    except Refused as e:
        if ha and ha.changed_one:
            result, code = f"REPAIRS FAILED: midway, {e}; run check; {DIAG}", 1
        else:
            result, code = f"REPAIRS STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"REPAIRS FAILED: {type(e).__name__}; run check, or run again (safe); {DIAG}", 1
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
# a stuck run must never block the packages behind it: give up after 15 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 900 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/repairs.py" \
  --config /opt/haconfig $MODE 2>&1)
# the diagnostics and the per-warning list stay on the phone; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
ITEMS=$(printf '%s\n' "$OUT" | grep '^DIAG item ' | sed 's/^DIAG item //')
if [ -n "$ITEMS" ]; then
  { echo "064-repairs $(date '+%d/%m/%Y %H:%M')"; printf '%s\n' "$ITEMS"; } > "$LIST"
fi
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: REPAIRS FAILED: no result line (stopped or timed out); run check; diag=work/064-repairs.diag" ;;
esac
puller_report "064-repairs" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 064 done"
