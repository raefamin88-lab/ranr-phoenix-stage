#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 050-errfix: fixes three errors Home Assistant logs.
#   school  the school-day check stops asking calendars that do not exist; school_day stays off when unsure
#   remind  the two timed to-do reminders are off while their calendar is missing, on again when it is back
#   queue   the suggestion queue clean-up no longer fails, and MOVES old files to archive/ instead of deleting
# Changes only those; keeps the old files in ranr_backup; deletes nothing; reloads, NO restart.
# Source and notes: RANR repo, muse/workers/code/outbox/0051-house-errors.md.
# In Termux on the phone:  bash ~/puller/work/pkg-050-errfix.sh              (run it again: safe)
#   undo:                  bash ~/puller/work/pkg-050-errfix.sh rollback
MODE=""
case "$1" in
  "") ;;
  rollback) MODE="--rollback" ;;
  *) echo "usage: pkg-050-errfix.sh [rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-050-errfix.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-errfix"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/050-errfix.diag"
if ! mkdir -p "$STAGE"; then
  puller_report "050-errfix" "ERR STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/errfix.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Fix three errors Home Assistant logs, and nothing else. Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python errfix.py [--config /opt/haconfig] [--rollback]

school  the school-day automation asks calendars that do not exist. It is replaced by one that reads only the
        calendars that are there, and leaves school_day OFF when the school-holiday calendar cannot be read.
remind  two timed to-do automations watch calendars that do not exist. Each is turned off while its calendar is
        missing; a new automation turns it on again when the calendar is back.
queue   a clean-up shell command fails when its folder is not there. It now succeeds then, and MOVES old queue
        files into archive/ where it used to delete them.

Each item is judged on its own. Anything that does not look exactly as expected is left alone and named.
It changes only those three things, keeps the old files in ranr_backup, deletes nothing, never restarts.
The package is published in a public place, so it carries fingerprints of the originals, never their text.
Lines before the last one are diagnostics; the last line is `RESULT: ...` (185 characters).
"""
import argparse
import asyncio
import contextlib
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

TAG = "050-errfix"
DIAG = f"diag=work/{TAG}.diag"
RECORD_REL = f"ranr_backup/{TAG}.installed.json"
GUARD_REL = "packages/ranr_errfix_todo.yaml"
GUARD_ID = "ranr_errfix_todo_follow_calendar"

SCHOOL_ID = "plan_school_day_flag"
SCHOOL_WAS = "dc5531a753bd205524fef1e2b691412bc1446656c589891a9463a66b78dcaac6"     # canonical JSON of the original
TODO_IDS = ("734b4b2cc63be6fa195a0a0c09f190c3f5b54ff89ca5ef010a7eab505fa2cc8e",     # sha256 of each automation id
            "ff95efd1cc197812b6cf55089c657863f62a29a4be13302aa5c4233ffb1d0972")

FOLDER = "/config/ranr_ollie_suggest"
QUEUE_OLD = (f'"find {FOLDER} -maxdepth 1 -type f -name queue-*.jsonl -mmin +1440 -delete"')
QUEUE_NEW = (f'"[ ! -d {FOLDER} ] || {{ mkdir -p {FOLDER}/archive && find {FOLDER} -maxdepth 1 -type f '
             f"-name 'queue-*.jsonl' -mmin +1440 -exec mv --backup=numbered -t {FOLDER}/archive {{}} + ; }}\"")
QUEUE_KEY = "ollie_suggest_queue_clean"

SCHOOL_NEW = """\
- id: plan_school_day_flag
  alias: Plan - is today a school day?
  description: >-
    On only on a weekday when the school-holiday calendar can be read and no holiday or pupil-free event is on today.
    If that calendar cannot be read the flag is off and a warning is logged.
  mode: restart
  triggers:
    - {trigger: time, at: "00:05:00"}
    - {trigger: homeassistant, event: start}
    - {trigger: state, entity_id: [calendar.school_holidays, calendar.family], to: ["on", "off"]}
  actions:
    - if: "{{ is_state('calendar.school_holidays', ['on', 'off']) }}"
      then:
        - action: calendar.get_events
          target:
            entity_id: "{{ ['calendar.school_holidays', 'calendar.family'] | select('is_state', ['on', 'off']) | list }}"
          data:
            start_date_time: "{{ today_at('00:00') }}"
            end_date_time: "{{ today_at('23:59') }}"
          response_variable: ev
        - variables:
            off_day: >-
              {% set ns = namespace(x=false) %}
              {% for cal in ev.values() %}{% for e in cal.events %}
                {% if (e.summary | lower | regex_search('holiday|pupil.?free|staff development|school closed|no school')) %}{% set ns.x = true %}{% endif %}
              {% endfor %}{% endfor %}{{ ns.x }}
        - action: "input_boolean.turn_{{ 'on' if now().weekday() < 5 and not off_day else 'off' }}"
          target: {entity_id: input_boolean.school_day}
      else:
        - action: input_boolean.turn_off
          target: {entity_id: input_boolean.school_day}
        - action: system_log.write
          data:
            level: warning
            logger: ranr.school_day
            message: "School-day check: no school-holiday calendar to read, school_day left off"
"""


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: put the old files back."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def canonical(item) -> str:
    return sha(json.dumps(item, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode())


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = [urllib.request.ProxyHandler({})] if self.url.startswith("http://127.0.0.1") else []
        self.open = urllib.request.build_opener(*handlers).open

    def req(self, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        headers = {"Authorization": "Bearer " + self.token, "Content-Type": "application/json"}
        with self.open(urllib.request.Request(self.url + path, data=data, headers=headers), timeout=120) as r:
            return json.loads(r.read() or b"null")

    def states(self) -> dict:
        return {s["entity_id"]: s for s in self.req("/api/states")}

    def call(self, domain, service, data=None, response=False):
        return self.req(f"/api/services/{domain}/{service}" + ("?return_response" if response else ""), data or {})

    def ws(self, message: dict):
        """(ok, result) for one websocket command."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession(trust_env=False) as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=0) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    await sock.send_json({"id": 1, **message})
                    while True:
                        reply = await sock.receive_json()
                        if reply.get("id") == 1 and reply.get("type") == "result":
                            return bool(reply.get("success")), reply.get("result")

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())


# ------------------------------------------------------------------------------------------ finding things
def yaml_files(cfg: pathlib.Path) -> list:
    names = [cfg / "configuration.yaml", cfg / "automations.yaml", *sorted(cfg.glob("packages/**/*.yaml"))]
    return [f for f in names if f.is_file() and f.relative_to(cfg).as_posix() != GUARD_REL]


def item_span(lines: list, ident: str):
    """(first, after_last, indent) of the list item `- id: ident`, or None."""
    for n, line in enumerate(lines):
        m = re.match(rf"""^( *)- +id: +['"]?{re.escape(ident)}['"]? *$""", line.rstrip("\r\n"))
        if not m:
            continue
        indent, end = len(m.group(1)), n + 1
        while end < len(lines):
            text = lines[end].rstrip("\r\n")
            if text.strip() and not text.lstrip().startswith("#") and len(text) - len(text.lstrip(" ")) <= indent:
                break
            end += 1
        while end > n + 1 and (not lines[end - 1].strip() or lines[end - 1].lstrip().startswith("#")):
            end -= 1                                             # comments and blank lines belong to what follows
        return n, end, indent
    return None


def parse_item(lines: list, span):
    import yaml

    first, end, indent = span
    text = "".join(line[indent:] if line.strip() else "\n" for line in lines[first:end])
    try:
        parsed = yaml.safe_load(text)
        return parsed[0] if isinstance(parsed, list) and len(parsed) == 1 else None
    except yaml.YAMLError:
        return None


def indented(block: str, indent: int) -> list:
    return [(" " * indent + line) if line.strip() else line for line in block.splitlines(keepends=True)]


def plan_school(cfg: pathlib.Path):
    """(state, rel, new_text). state: 'todo', 'done', or why it is left alone."""
    found = []
    for f in yaml_files(cfg):
        lines = f.read_text(encoding="utf-8").splitlines(keepends=True)
        span = item_span(lines, SCHOOL_ID)
        if span:
            found.append((f, lines, span))
    if len(found) != 1:
        return ("missing" if not found else "twice"), None, None
    f, lines, span = found[0]
    rel, item = f.relative_to(cfg).as_posix(), parse_item(lines, span)
    new = indented(SCHOOL_NEW, span[2])
    if item == parse_item(new, (0, len(new), span[2])):
        return "done", rel, None
    if item is None or canonical(item) != SCHOOL_WAS:
        return "differs", rel, None
    return "todo", rel, "".join(lines[:span[0]] + new + lines[span[1]:])


def plan_queue(cfg: pathlib.Path):
    hits = []
    for f in yaml_files(cfg):
        text = f.read_text(encoding="utf-8")
        for old_new, state in ((QUEUE_OLD, "todo"), (QUEUE_NEW, "done")):
            pattern = rf"(?m)^(\s+{QUEUE_KEY}: ){re.escape(old_new)}[ \t]*(\r?)$"
            for _ in re.finditer(pattern, text):
                hits.append((state, f, text, pattern))
    if len(hits) != 1:
        return ("differs" if not hits else "twice"), None, None
    state, f, text, pattern = hits[0]
    rel = f.relative_to(cfg).as_posix()
    if state == "done":
        return "done", rel, None
    return "todo", rel, re.sub(pattern, lambda m: m.group(1) + QUEUE_NEW + m.group(2), text)


def find_reminders(ha: HA, states: dict):
    """[(automation entity_id, calendar entity_id)] for the two, read from the running configuration."""
    out = []
    for entity_id, s in states.items():
        ident = str(s.get("attributes", {}).get("id", ""))
        if not entity_id.startswith("automation.") or sha(ident.encode()) not in TODO_IDS:
            continue
        ok, value = ha.ws({"type": "automation/config", "entity_id": entity_id})
        triggers = []
        if ok:
            triggers = value["config"].get("triggers") or value["config"].get("trigger") or []
        calendars = [t.get("entity_id") for t in triggers
                     if (t.get("trigger") or t.get("platform")) == "calendar"]
        if len(calendars) == 1 and re.fullmatch(r"calendar\.[a-z0-9_]+", str(calendars[0])):
            out.append((entity_id, calendars[0]))
    return sorted(out)


def guard_text(pairs: list) -> str:
    calendars = ", ".join(c for _, c in pairs)
    each = "".join(f"              - {{cal: {c}, auto: {a}}}\n" for a, c in pairs)
    return f"""\
# Written on this phone by RANR package {TAG}. Remove with: the package's `rollback`.
automation:
  - id: {GUARD_ID}
    alias: RANR - timed to-do reminders follow their calendar
    description: >-
      Each reminder is off while its calendar is missing and on again when the calendar is back.
      To mute a reminder use its own push switch, not this.
    mode: queued
    max: 10
    triggers:
      - {{trigger: homeassistant, event: start, id: start}}
      - {{trigger: state, entity_id: [{calendars}], id: calendar}}
    conditions:
      - condition: template
        value_template: >-
          {{{{ trigger.id == 'start' or
              (trigger.from_state is not none and trigger.from_state.state in ['on', 'off'])
              != (trigger.to_state is not none and trigger.to_state.state in ['on', 'off']) }}}}
    actions:
      - repeat:
          for_each:
{each}          sequence:
            - action: "automation.turn_{{{{ 'on' if is_state(repeat.item.cal, ['on', 'off']) else 'off' }}}}"
              target: {{entity_id: "{{{{ repeat.item.auto }}}}"}}
"""


# ------------------------------------------------------------------------------------------ checks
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


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since this run that name one of the three. HA keeps at most 50 rows, so a full log cannot
    prove there were none: then the count carries a +. Only "0" is clean."""
    words = ("school_day", "school day", "ollie_suggest", "glass_to_do_10_min", "timed to-do", "ranr_errfix",
             "to_do_reminders_follow", "shell_command")
    try:
        ok, rows = ha.ws({"type": "system_log/list"})
        ours = 0
        for r in rows:
            blob = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since and any(w in blob for w in words):
                ours += 1
                diag("logerr", str(r.get("name"))[:80], str(r.get("message"))[:200])
        return f"{ours}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def wait_until(test, seconds: int):
    end = time.time() + seconds
    while True:
        value = test()
        if value or time.time() > end:
            return value
        time.sleep(1)


def readable(states: dict, calendar: str) -> bool:
    return states.get(calendar, {}).get("state") in ("on", "off")


# ------------------------------------------------------------------------------------------ install
def load_record(cfg: pathlib.Path) -> dict:
    path = cfg / RECORD_REL
    return json.loads(path.read_text()) if path.exists() else {"files": {}, "reminders": {}}


def put_back(cfg: pathlib.Path, record: dict, label: str):
    """Old bytes back, only over bytes this package wrote; our own new file moves into ranr_backup."""
    restored, kept = [], []
    arch = cfg / "ranr_backup" / f"{TAG}-{label}-{stamp()}"
    arch.mkdir(parents=True, exist_ok=True)
    for rel, meta in record["files"].items():
        dest = cfg / rel
        if not dest.exists():
            continue
        if sha(dest.read_bytes()) != meta["new"]:
            kept.append(rel)
            continue
        if meta["backup"] is None:                               # our own file
            (arch / rel).parent.mkdir(parents=True, exist_ok=True)
            os.replace(dest, arch / rel)
        else:
            dest.write_bytes((cfg / meta["backup"]).read_bytes())
        restored.append(rel)
    return restored, kept, arch


def reload_all(ha: HA, queue: bool):
    ha.call("automation", "reload")
    if queue:
        ha.call("shell_command", "reload")


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$",
                                           conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    states = ha.states()
    since = time.time()

    # ---- what is there, before anything is touched
    school, school_rel, school_text = plan_school(cfg)
    queue, queue_rel, queue_text = plan_queue(cfg)
    pairs = find_reminders(ha, states)
    record = load_record(cfg)
    writes = {}
    if school == "todo":
        writes[school_rel] = school_text
    if queue == "todo":
        if queue_rel == school_rel:                              # both in one file: apply one on top of the other
            writes[queue_rel] = writes.get(queue_rel, "").replace(QUEUE_OLD, QUEUE_NEW) or queue_text
        else:
            writes[queue_rel] = queue_text
    remind = "todo"
    if len(pairs) != 2:
        remind = f"found={len(pairs)}"
    else:
        text = guard_text(pairs)
        dest = cfg / GUARD_REL
        if dest.exists() and dest.read_text(encoding="utf-8") == text:
            remind = "done"
        elif dest.exists() and record["files"].get(GUARD_REL, {}).get("new") != sha(dest.read_bytes()):
            remind = "file-not-ours"
        else:
            writes[GUARD_REL] = text
    diag("plan school", school, school_rel, "queue", queue, queue_rel, "remind", remind)

    checked, saved = "OK", ""
    if writes:
        before = config_report(cfg, args.hass)
        arch = cfg / "ranr_backup" / f"{TAG}-{stamp()}"
        arch.mkdir(parents=True)
        saved = f"saved=ranr_backup/{arch.name}"
        for rel, text in writes.items():
            dest = cfg / rel
            backup = None
            if dest.exists():
                backup = (arch / rel).relative_to(cfg).as_posix()
                (arch / rel).parent.mkdir(parents=True, exist_ok=True)
                (arch / rel).write_bytes(dest.read_bytes())
            old = record["files"].get(rel)
            if old and dest.exists() and old["new"] == sha(dest.read_bytes()):
                backup = old["backup"]                            # keep the oldest original for rollback
            record["files"][rel] = {"new": sha(text.encode()), "backup": backup}
        for auto, _ in pairs:
            record["reminders"].setdefault(auto, states.get(auto, {}).get("state"))
        (cfg / RECORD_REL).write_text(json.dumps(record))
    try:
        if writes:
            for rel, text in writes.items():
                (cfg / rel).parent.mkdir(parents=True, exist_ok=True)
                (cfg / rel).write_bytes(text.encode("utf-8"))
            after = config_report(cfg, args.hass)
            if before is None:
                checked = "BLIND"
            elif after is None:
                raise Undo("HA config check stopped working")
            elif after - before:
                for row in sorted(after - before):
                    diag("config", *[str(x)[:200] for x in row])
                raise Undo("HA config check: new problem in " + ",".join(sorted({d for _, d, _ in after - before})))
            reload_all(ha, queue == "todo")

        notes = {}
        # ---- remind: off where the calendar is missing, and read back
        if remind in ("todo", "done"):
            guard = wait_until(lambda: [e for e, s in ha.states().items()
                                        if s.get("attributes", {}).get("id") == GUARD_ID and s["state"] == "on"], 30)
            if not guard:
                raise Undo("the reminder guard did not load")
            for auto, calendar in pairs:
                ha.call("automation", "turn_on" if readable(states, calendar) else "turn_off", {"entity_id": auto})
            now = ha.states()
            bits = [now[a]["state"] for a, _ in pairs]
            right = all(now[a]["state"] == ("on" if readable(now, c) else "off") for a, c in pairs)
            notes["remind"] = ("fixed" if right else "WRONG") + f"({','.join(bits)})"
        else:
            notes["remind"] = "SKIP-" + remind

        # ---- school: run it once and read the run
        if school in ("todo", "done"):
            entity = next((e for e, s in ha.states().items() if s.get("attributes", {}).get("id") == SCHOOL_ID), None)
            if not entity:
                raise Undo("the school-day automation did not load")
            if ha.states()[entity]["state"] == "unavailable":       # HA's config check passes a broken automation
                raise Undo("the new school-day automation was rejected")
            started = dt.datetime.now(dt.timezone.utc)
            ha.call("automation", "trigger", {"entity_id": entity, "skip_condition": True})

            def finished():
                ok, traces = ha.ws({"type": "trace/list", "domain": "automation", "item_id": SCHOOL_ID})
                runs = [t for t in traces or [] if t.get("state") == "stopped"
                        and dt.datetime.fromisoformat(t["timestamp"]["start"]) >= started]
                return runs[-1] if runs else None

            run = wait_until(finished, 30)
            ran = bool(run) and run.get("script_execution") == "finished"
            flag = ha.states().get("input_boolean.school_day", {}).get("state", "?")
            diag("school run", run and run.get("script_execution"), run and run.get("error"), "school_day", flag)
            notes["school"] = ("fixed" if ran else "RUNFAIL") + f"({flag})"
        else:
            notes["school"] = "SKIP-" + school

        # ---- queue: run the command once and read its return code
        if queue in ("todo", "done"):
            reply = ha.call("shell_command", QUEUE_KEY, response=True)["service_response"]
            diag("queue rc", reply.get("returncode"), "stderr", str(reply.get("stderr"))[:300])
            folder = "yes" if (cfg / "ranr_ollie_suggest").is_dir() else "no"
            notes["queue"] = ("fixed" if reply.get("returncode") == 0 else "FAIL") + \
                f"(rc{reply.get('returncode')},folder={folder})"
        else:
            notes["queue"] = "SKIP-" + queue
        time.sleep(2)
        logerr = log_errors(ha, since)
    except BaseException as e:
        if not writes:
            raise
        restored, kept, _ = put_back(cfg, record, "undone")
        for rel in restored:
            record["files"].pop(rel, None)
        (cfg / RECORD_REL).write_text(json.dumps(record))
        with contextlib.suppress(Exception):
            reload_all(ha, True)
            for auto, was in record["reminders"].items():
                if was == "on":
                    ha.call("automation", "turn_on", {"entity_id": auto})
        why = str(e) if isinstance(e, Undo) else type(e).__name__[:40]
        return f"ERR UNDONE: {why}; restored={len(restored)} kept={len(kept)}; {DIAG}"

    good = (checked == "OK" and logerr == "0"
            and all(notes[k].startswith("fixed") for k in ("school", "remind", "queue")))
    line = (f"ERR {'OK' if good else 'CHECK'} LOGERR={logerr} chk={checked} school={notes['school']} "
            f"remind={notes['remind']} queue={notes['queue']}")
    return f"{line}; {saved or 'nothing changed'}" if good else f"{line}; {DIAG}"


def rollback(cfg: pathlib.Path, ha) -> str:
    record = load_record(cfg)
    if not record["files"]:
        return "ERR NOTHING TO ROLL BACK"
    restored, kept, arch = put_back(cfg, record, "rolledback")
    os.replace(cfg / RECORD_REL, arch / "installed.json")
    reloaded = "no"
    if ha is not None:
        with contextlib.suppress(Exception):
            reload_all(ha, True)
            for auto, was in record["reminders"].items():
                if was == "on":
                    ha.call("automation", "turn_on", {"entity_id": auto})
            reloaded = "yes"
    return f"ERR ROLLED BACK files={len(restored)} kept={len(kept)} reloaded={reloaded}; queue archive left as is"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--hass", default="/opt/havenv312/bin/hass")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    diag("run", stamp(), "mode", "rollback" if args.rollback else "install")
    try:
        if args.rollback:                                        # the files go back without Home Assistant
            result = rollback(cfg, HA(args.url, token) if token else None)
        else:
            if not token:
                raise Refused("no local HA token")
            ha = HA(args.url, token)
            try:
                info = ha.req("/api/config")
            except Exception:
                raise Refused("the local HA API did not answer")
            if info.get("state") != "RUNNING" or info.get("recovery_mode") or info.get("safe_mode"):
                raise Refused("HA is not fully running (starting, recovery or safe mode)")
            result = install(args, cfg, ha)
    except Refused as e:
        result, code = f"ERR STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                       # type only: a message could quote a config
        result, code = f"ERR FAILED: {type(e).__name__}; {DIAG}", 1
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
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/errfix.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: ERR FAILED: no result line; diag=work/050-errfix.diag" ;;
esac
puller_report "050-errfix" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 050 done"
