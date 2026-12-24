#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 047-fmuse: RANR Home F, the Muse status feed.
# Places /config/packages/ranr_f_muse.yaml, /config/custom_templates/ranr_f_muse.jinja and a check page,
# /config/dashboards/ranr_f_muse.yaml (admin only, hidden). Reloads them through Home Assistant's local API.
# Undoes itself if the config check finds a new problem or a value shows without a feed. NO restart (the check
# page appears after the next one). Needs S0a. Touches no other file. Self-contained. Carries no value.
# Source and notes: RANR repo, muse/workers/code/outbox/0049-f-feeds.md.
# Undo, in Termux on the phone:  bash ~/puller/work/pkg-047-fmuse.sh rollback
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-047-fmuse.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-fmuse"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/047-fmuse.diag"
MODE=""; [ "$1" = "rollback" ] && MODE="--rollback"
if ! mkdir -p "$STAGE"; then
  puller_report "047-fmuse" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/install.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""RANR Home F: one feed's installer. Runs inside the Debian proot with HA's own Python. spec.json says which.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install.py [--config /opt/haconfig] [--rollback]

install   places three files of its own (a package, its template, a check page), runs Home Assistant's own config
          check, reloads them, keeps the new sensors away from voice assistants and checks that nothing reads Live
          or shows a value without a feed. A new config problem takes the three files out again.
--rollback moves the three files into ranr_backup.

It never restarts, never deletes, never touches a file it did not place, never prints a token, an address, a
config line or a value. Lines before the last one are diagnostics (the shell part keeps them in a file on the
phone); the last line is `RESULT: ...` (185 characters).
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

HERE = pathlib.Path(__file__).resolve().parent
SPEC = json.loads((HERE / "spec.json").read_text())
TAG = SPEC["tag"]
RECORD_REL = f"ranr_backup/{TAG}.installed.json"
DIAG = f"diag=work/{SPEC['id']}.diag"
S0A_FILES = ("custom_templates/ranr_s0a.jinja", "custom_templates/ranr_s0a_feeds.jinja")
S0A_ENTITIES = ("sensor.ranr_feed_weather", "input_text.ranr_s0a_standin", "sensor.ranr_s0a_standin_feed")
STATES = ("Live", "Stale", "No feed", "Error")
ASSISTANTS = ["conversation", "cloud.alexa", "cloud.google_assistant"]
RELOADS = [("homeassistant", "reload_custom_templates"), ("input_number", "reload"), ("automation", "reload"),
           ("template", "reload")]


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: take our files out again."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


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

    def call(self, domain, service, data=None):
        return self.req(f"/api/services/{domain}/{service}", data or {})

    def reload(self, removing=False):
        """Template files first when adding, last when removing: a sensor must never outlive its template."""
        for domain, service in reversed(RELOADS) if removing else RELOADS:
            self.call(domain, service)

    def ws(self, *messages):
        """One websocket session; returns (ok, result) for each message."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession(trust_env=False) as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=0) as sock:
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
                        out.append((bool(reply.get("success")), reply.get("result")))
                    return out

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())


# ------------------------------------------------------------------------------------------ files
def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def load_record(cfg: pathlib.Path) -> dict:
    path = cfg / RECORD_REL
    return json.loads(path.read_text()) if path.exists() else {"files": {}}


def move_out(cfg: pathlib.Path, rels, label: str) -> int:
    """Move our files into ranr_backup (never delete), and forget them."""
    arch = cfg / "ranr_backup" / f"{TAG}-{label}-{stamp()}"
    moved = 0
    for rel in rels:
        if (cfg / rel).exists():
            (arch / rel).parent.mkdir(parents=True, exist_ok=True)
            os.replace(cfg / rel, arch / rel)
            moved += 1
    record = cfg / RECORD_REL
    if record.exists():
        arch.mkdir(parents=True, exist_ok=True)
        os.replace(record, arch / record.name)
    return moved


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


def prerequisites(cfg: pathlib.Path, states: dict) -> None:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$",
                                           conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    missing = [f for f in S0A_FILES if not (cfg / f).is_file()] + [e for e in S0A_ENTITIES if e not in states]
    if missing:
        diag("missing S0a", *missing)
        raise Refused(f"S0a is not in place ({len(missing)} parts missing)")


def check_ours(cfg: pathlib.Path, record: dict, wanted: dict) -> dict:
    """{rel: bytes} of what has to be written; refuses anything that is not ours."""
    defines = rf"(?m)^\s+({SPEC['dashboard']}|{SPEC['prefix']}\w*)\s*:|\bid:\s*['\"]?{SPEC['prefix']}"
    for f in [*cfg.glob("*.yaml"), *cfg.glob("packages/**/*.yaml")]:
        if f.relative_to(cfg).as_posix() not in wanted and re.search(defines, f.read_text(errors="replace")):
            raise Refused(f"names of this package are already used in {f.name}")
    writes = {}
    for rel, data in wanted.items():
        dest = cfg / rel
        if dest.exists() and dest.read_bytes() == data:
            continue
        if dest.exists() and record["files"].get(rel) != sha(dest.read_bytes()):
            raise Refused(f"{rel} exists and is not ours")
        writes[rel] = data
    return writes


# ------------------------------------------------------------------------------------------ after the reload
def wait_for(ha: HA, ids: list, seconds: int) -> dict:
    end = time.time() + seconds
    while True:
        states = ha.states()
        missing = [i for i in ids if i not in states or states[i]["state"] == "unavailable"]
        if not missing:
            return states
        if time.time() > end:
            diag("not there", *missing)
            raise Undo(f"{len(missing)} sensors did not appear")
        time.sleep(2)


def hide_from_voice(ha: HA) -> str:
    try:
        ok = ha.ws({"type": "homeassistant/expose_entity", "assistants": ASSISTANTS,
                    "entity_ids": SPEC["voice_off"], "should_expose": False})[0][0]
    except Exception as e:
        diag("voice", type(e).__name__)
        ok = False
    return "off" if ok else "UNSET"


def readings(states: dict):
    """One (unit, state) per feed; undoes the install if a readout shows anything while its unit is not Live."""
    out = []
    for unit, readout in SPEC["units"].items():
        s = states[f"sensor.ranr_feed_{unit}"]
        a = s.get("attributes", {})
        diag("feed", unit, s["state"], "last", a.get("last_report", "-"), "limit_min", a.get("limit_min", "-"))
        if s["state"] not in STATES:
            raise Undo(f"{unit} reads something that is not one of the four states")
        if s["state"] != "Live" and states[readout]["state"] != "no feed":
            raise Undo(f"{unit} is not Live but its readout shows a value")
        out.append((unit, s["state"]))
    return out


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since the install that name this package. HA keeps at most 50 rows, so a full log cannot
    prove there were none: then the count carries a +. Only "0" is clean."""
    words = (SPEC["prefix"], SPEC["dashboard"], *(f"ranr_feed_{u}" for u in SPEC["units"]))
    try:
        rows = ha.ws({"type": "system_log/list"})[0][1]
        ours = 0
        for r in rows:
            blob = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since and any(w in blob for w in words):
                ours += 1
                diag("logerr", str(r.get("name"))[:60])          # the name only: a message could quote a value
        return f"{ours}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def staging_gate(ha: HA) -> str:
    """Plan Amendment 3(a): P-1's staging page is gated or removed before any real feed. Reported, not changed."""
    try:
        rows = ha.ws({"type": "lovelace/dashboards/list"})[0][1]
        found = [d for d in rows if d.get("url_path") == "ranr-stage"]
        return "gone" if not found else "gated" if found[0].get("require_admin") else "OPEN"
    except Exception as e:
        diag("stage-unread", type(e).__name__)
        return "unread"


# ------------------------------------------------------------------------------------------ the two modes
def install(args, cfg: pathlib.Path, ha: HA) -> str:
    states = ha.states()
    prerequisites(cfg, states)
    record = load_record(cfg)
    wanted = {rel: (HERE / name).read_bytes() for rel, name in SPEC["files"].items()}
    writes = check_ours(cfg, record, wanted)
    since = record.setdefault("installed_at", time.time())
    sensors = [f"sensor.ranr_feed_{u}" for u in SPEC["units"]] + list(SPEC["units"].values())
    checked = "OK"
    try:
        if writes:
            before = config_report(cfg, args.hass)
            record["files"] = {rel: sha(data) for rel, data in wanted.items()}
            (cfg / RECORD_REL).parent.mkdir(parents=True, exist_ok=True)
            (cfg / RECORD_REL).write_text(json.dumps(record))
            for rel, data in writes.items():
                (cfg / rel).parent.mkdir(parents=True, exist_ok=True)
                (cfg / rel).write_bytes(data)
                (cfg / rel).chmod(0o644)
            after = config_report(cfg, args.hass)
            if before is None:
                checked = "BLIND"
            elif after is None:
                raise Undo("HA config check stopped working")
            elif after - before:
                for row in sorted(after - before):
                    diag("config", *[str(x)[:200] for x in row])
                raise Undo("HA config check: new problem in " + ",".join(sorted({d for _, d, _ in after - before})))
        states = ha.states()
        if writes or any(s not in states or states[s]["state"] == "unavailable" for s in sensors):
            ha.reload()
        states = wait_for(ha, sensors, 90)
        ready = SPEC.get("ready")
        if ready and writes:                        # a new or changed file: its history exclusion waits for a restart
            states = wait_for(ha, [ready], 30)
            ha.call("input_number", "set_value", {"entity_id": ready, "value": 0})
            states = ha.states()
        voice = hide_from_voice(ha)
        found = readings(states)
        logerr = log_errors(ha, since)
    except BaseException as e:
        move_out(cfg, SPEC["files"], "undone")
        with contextlib.suppress(Exception):
            ha.reload(removing=True)
        why = str(e) if isinstance(e, Undo) else type(e).__name__[:40]
        return f"{TAG} UNDONE: {why}; no restart; {DIAG}"
    restart = "done" if ready and float(states.get(ready, {}).get("state", 0) or 0) > 0 else "OWED"
    if not ready:
        restart = "page-only"
    verdict = "OK" if (checked == "OK" and logerr == "0" and voice == "off"
                       and all(s in ("Live", "No feed") for _, s in found)) else "CHECK"
    units = ",".join(f"{u}={s}" for u, s in found)
    line = f"{TAG} {verdict} LOGERR={logerr} chk={checked} voice={voice} {units} restart={restart}"
    if SPEC.get("stage_note"):
        line += f" stage={staging_gate(ha)}"
    return f"{line}; {DIAG}"


def rollback(cfg: pathlib.Path, ha) -> str:
    record = load_record(cfg)
    if not record["files"]:
        return f"{TAG} NOTHING TO ROLL BACK"
    moved = move_out(cfg, record["files"], "rolledback")
    reloaded = "no"
    if ha is not None:
        with contextlib.suppress(Exception):
            ha.reload(removing=True)
            reloaded = "yes"
    return f"{TAG} ROLLED BACK files={moved} reloaded={reloaded}; OWED restart HA to drop the check page"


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
        if args.rollback:                                    # works without Home Assistant
            result = rollback(cfg, HA(args.url, token) if token else None)
        else:
            if not token:
                raise Refused("no local HA token")
            ha = HA(args.url, token)
            try:
                ha.req("/api/")
            except Exception:
                raise Refused("the local HA API did not answer")
            result = install(args, cfg, ha)
    except Refused as e:
        result, code = f"{TAG} STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                   # type only: a message could quote a config
        result, code = f"{TAG} FAILED: {type(e).__name__}; {DIAG}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
cat > "$STAGE/spec.json" <<'RANR_EOF'
{
 "tag": "F-MUSE",
 "id": "047-fmuse",
 "prefix": "ranr_f_muse",
 "dashboard": "ranr-f-muse",
 "files": {
  "dashboards/ranr_f_muse.yaml": "dash.yaml",
  "packages/ranr_f_muse.yaml": "pkg.yaml",
  "custom_templates/ranr_f_muse.jinja": "logic.jinja"
 },
 "units": {
  "muse": "sensor.ranr_muse_status"
 },
 "voice_off": [
  "sensor.ranr_f_muse_data",
  "sensor.ranr_muse_status"
 ],
 "ready": null,
 "stage_note": false
}
RANR_EOF
cat > "$STAGE/pkg.yaml" <<'RANR_EOF'
# RANR Home - F Muse status feed (marker: ranr-f-muse). Logic: custom_templates/ranr_f_muse.jinja
# Muse sends its status as one HA event (admin login only). HA checks, stores and dates it.
# Freshness: sensor.ranr_feed_muse. Readout: sensor.ranr_muse_status.
lovelace:
  dashboards:
    ranr-f-muse:
      mode: yaml
      title: RANR F Muse check
      icon: mdi:flask-outline
      show_in_sidebar: false
      require_admin: true
      filename: dashboards/ranr_f_muse.yaml

input_number:
  ranr_f_muse: {name: 'RANR F Muse status time', min: 0, max: 4102444800, step: 1, mode: box}

template:
  - triggers:
      - trigger: event
        event_type: ranr_f_muse
    variables:
      clean: "{% from 'ranr_f_muse.jinja' import clean_muse %}{{ clean_muse(trigger.event.data) | from_json }}"
    conditions:
      - condition: template
        value_template: "{{ clean.ok }}"
    actions:
      - action: input_number.set_value
        target: {entity_id: input_number.ranr_f_muse}
        data: {value: "{{ clean.t }}"}
    sensor:
      - name: RANR F muse data
        unique_id: ranr_f_muse_data
        icon: mdi:database-import
        state: "{{ clean.t }}"
        attributes:
          data: "{{ clean.data }}"
  - sensor:
      - name: RANR feed muse
        unique_id: ranr_f_feed_muse
        icon: mdi:timer-sand
        state: "{% from 'ranr_f_muse.jinja' import info %}{{ (info('muse') | from_json).state }}"
        attributes:
          last_report: "{% from 'ranr_f_muse.jinja' import info %}{{ (info('muse') | from_json).last_report }}"
          stale_since: "{% from 'ranr_f_muse.jinja' import info %}{{ (info('muse') | from_json).stale_since }}"
          limit_min: "{% from 'ranr_f_muse.jinja' import info %}{{ (info('muse') | from_json).limit_min }}"
          standin: "{% from 'ranr_f_muse.jinja' import info %}{{ (info('muse') | from_json).standin }}"
          source: "{% from 'ranr_f_muse.jinja' import info %}{{ (info('muse') | from_json).source }}"
      - name: RANR muse status
        unique_id: ranr_f_muse_status
        icon: mdi:creation
        state: "{% from 'ranr_f_muse.jinja' import status %}{{ (status() | from_json)['state'] }}"
        attributes:
          waiting: "{% from 'ranr_f_muse.jinja' import status %}{{ (status() | from_json)['waiting'] }}"
          week_used_pct: "{% from 'ranr_f_muse.jinja' import status %}{{ (status() | from_json)['week_used_pct'] }}"
          last_job: "{% from 'ranr_f_muse.jinja' import status %}{{ (status() | from_json)['last_job'] }}"
          last_job_at: "{% from 'ranr_f_muse.jinja' import status %}{{ (status() | from_json)['last_job_at'] }}"
          as_of: "{% from 'ranr_f_muse.jinja' import status %}{{ (status() | from_json)['as_of'] }}"
RANR_EOF
cat > "$STAGE/logic.jinja" <<'RANR_EOF'
{#- RANR Home F - feeds. Four states only: Live / Stale / No feed / Error. Anything not Live shows no reading.
    The stand-in (input_text.ranr_s0a_standin and its helpers) is S0a's; nothing of S0a is changed. -#}
{%- set FLOOR = 946684800 -%}
{%- set UNUSABLE = ['unavailable', 'unknown', 'none', 'None', ''] -%}
{#- Muse status (6 h). -#}
{%- set UNITS = {'muse': {'limit': 360, 'data': 'sensor.ranr_f_muse_data'}} -%}
{%- set WORDS = {'quiet': 'Quiet', 'working': 'Working', 'waiting': 'Waiting on you'} -%}

{#- what may be stored. "quiet" with something waiting is refused: it would be a false all-clear.
    A job name with a dollar sign is refused: this tile is on the staging page, where money never appears -#}
{% macro clean_muse(d) -%}
{%- set m = d if d is mapping else {} -%}
{%- set t = m.get('read_at') -%}
{%- set s = m.get('state') -%}
{%- set n = m.get('waiting') -%}
{%- set pct = m.get('week_used_pct') -%}
{%- set job = m.get('last_job') -%}
{%- set at = m.get('last_job_at') -%}
{%- set ok = m.get('v') == 1
    and t is number and FLOOR <= t <= now().timestamp() + 300 and t | int > states('input_number.ranr_f_muse') | float(0)
    and s is string and s in WORDS
    and n is integer and 0 <= n <= 99 and (s != 'quiet' or n == 0) and (s != 'waiting' or n > 0)
    and (pct == '' or (pct is integer and 0 <= pct <= 100))
    and job is string and job | length <= 60 and '$' not in job
    and (at == '' or (at is number and FLOOR <= at <= now().timestamp() + 300)) -%}
{{- {'ok': ok, 't': t | int if ok else 0,
     'data': {'state': s, 'waiting': n, 'week_used_pct': pct, 'last_job': job,
              'last_job_at': at | int if at is number else ''} if ok else {}} | to_json -}}
{%- endmacro %}

{% macro content(u) -%}
{{- {'state': 'Live', 'since': ''} | to_json -}}
{%- endmacro %}

{#- everything one freshness sensor shows, as JSON. The stamp is the time the SOURCE was read, stored in a
    helper. Events are not replayed by a restart, so a restart cannot make a dead feed look fresh. -#}
{% macro info(u) -%}
{%- from 'ranr_s0a_feeds.jinja' import STANDIN_LIMIT_MIN -%}
{%- set standin = states('input_text.ranr_s0a_standin') == u -%}
{%- set src = 'sensor.ranr_s0a_standin_feed' if standin else UNITS[u]['data'] -%}
{%- set stamp = 'input_number.ranr_s0a_standin_stamp' if standin else 'input_number.ranr_f_' ~ u -%}
{%- set limit = STANDIN_LIMIT_MIN if standin else UNITS[u]['limit'] -%}
{%- set ts = states(stamp) | float(0) -%}
{%- set t = now().timestamp() -%}
{%- set since = '' -%}
{%- if states(stamp) in ['unavailable', 'unknown'] -%}{%- set state = 'Error' -%}
{%- elif FLOOR <= ts <= t + 300 and t - ts > limit * 60 -%}
  {%- set state = 'Stale' -%}{%- set since = (ts + limit * 60) | timestamp_custom('%d/%m %H:%M', true) -%}
{%- elif states(src) in UNUSABLE -%}{%- set state = 'No feed' -%}
{%- elif ts < FLOOR -%}{%- set state = 'No feed' -%}
{%- elif ts > t + 300 -%}{%- set state = 'Error' -%}
{#- the stored values must be the ones this stamp was written for -#}
{%- elif not standin and states(src) | float(0) != ts -%}{%- set state = 'No feed' -%}
{%- else -%}
  {%- set c = content(u) | from_json -%}
  {%- set state = c['state'] -%}{%- set since = c['since'] -%}
{%- endif -%}
{{- {'state': state,
     'last_report': (ts | timestamp_custom('%d/%m %H:%M', true)) if ts >= FLOOR else 'never',
     'stale_since': since,
     'limit_min': limit,
     'standin': standin,
     'source': src} | to_json -}}
{%- endmacro %}

{#- {state, waiting, week_used_pct, last_job, last_job_at, as_of} -#}
{% macro status() -%}
{%- set f = info('muse') | from_json -%}
{%- set d = state_attr(UNITS['muse']['data'], 'data') or {} -%}
{%- set out = {'state': 'no feed', 'waiting': '', 'week_used_pct': '', 'last_job': '', 'last_job_at': '', 'as_of': ''} -%}
{%- if f['state'] == 'Live' and d.get('state') in WORDS -%}
  {%- set at = d.get('last_job_at') -%}
  {%- set out = {'state': WORDS[d['state']], 'waiting': d['waiting'], 'week_used_pct': d['week_used_pct'],
                 'last_job': d['last_job'],
                 'last_job_at': (at | timestamp_custom('%d/%m %H:%M', true)) if at is number else '',
                 'as_of': f['last_report']} -%}
{%- endif -%}
{{- out | to_json -}}
{%- endmacro %}
RANR_EOF
cat > "$STAGE/dash.yaml" <<'RANR_EOF'
# RANR Home - F Muse check page. Admin only, hidden. Proof page for the F gate, not a family screen.
title: RANR F Muse check
views:
  - title: Muse check
    path: check
    cards:
      - type: markdown
        content: |
          {% set ok = ['Live', 'Stale', 'No feed', 'Error'] %}
          {% set s = states('sensor.ranr_feed_muse') %}
          **Muse feed: {{ s if s in ok else 'Error' }}**, last report {{ state_attr('sensor.ranr_feed_muse', 'last_report') or 'never' }}{% if state_attr('sensor.ranr_feed_muse', 'stale_since') %}, stale since {{ state_attr('sensor.ranr_feed_muse', 'stale_since') }}{% endif %}

          {% set m = 'sensor.ranr_muse_status' %}
          {% if s == 'Live' and states(m) in ['Quiet', 'Working', 'Waiting on you'] %}
          - {{ states(m) }}, waiting: {{ state_attr(m, 'waiting') }}
          {% if state_attr(m, 'week_used_pct') | string not in ['', 'None'] %}
          - Week used: {{ state_attr(m, 'week_used_pct') }}%
          {% endif %}
          {% if state_attr(m, 'last_job') %}
          - Last job: {{ state_attr(m, 'last_job') }} {{ state_attr(m, 'last_job_at') }}
          {% endif %}
          {% else %}
          no feed
          {% endif %}

          Version F-muse-1
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: F-MUSE FAILED: no result line; diag=work/047-fmuse.diag" ;;
esac
puller_report "047-fmuse" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 047 done"
