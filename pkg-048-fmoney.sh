#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 048-fmoney: RANR Home F, the money feed (balances, bills, debts).
# Places /config/packages/ranr_f_money.yaml, /config/custom_templates/ranr_f_money.jinja and a check page,
# /config/dashboards/ranr_f_money.yaml (admin only, hidden). Reloads them through Home Assistant's local API.
# Undoes itself if the config check finds a new problem or a value shows without a feed. NO restart (the check
# page appears after the next one). Needs S0a. Touches no other file. Self-contained. Carries no value.
# Source and notes: RANR repo, muse/workers/code/outbox/0049-f-feeds.md.
# Undo, in Termux on the phone:  bash ~/puller/work/pkg-048-fmoney.sh rollback
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-048-fmoney.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-fmoney"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/048-fmoney.diag"
MODE=""; [ "$1" = "rollback" ] && MODE="--rollback"
if ! mkdir -p "$STAGE"; then
  puller_report "048-fmoney" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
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
 "tag": "F-MONEY",
 "id": "048-fmoney",
 "prefix": "ranr_f_money",
 "dashboard": "ranr-f-money",
 "files": {
  "dashboards/ranr_f_money.yaml": "dash.yaml",
  "packages/ranr_f_money.yaml": "pkg.yaml",
  "custom_templates/ranr_f_money.jinja": "logic.jinja"
 },
 "units": {
  "balances": "sensor.ranr_money_balances",
  "bills": "sensor.ranr_money_bills",
  "debts": "sensor.ranr_money_debts"
 },
 "voice_off": [
  "sensor.ranr_f_balances_data",
  "sensor.ranr_f_tracker_data",
  "sensor.ranr_money_balances",
  "sensor.ranr_money_bills",
  "sensor.ranr_money_debts"
 ],
 "ready": "input_number.ranr_f_money_ready",
 "stage_note": true
}
RANR_EOF
cat > "$STAGE/pkg.yaml" <<'RANR_EOF'
# RANR Home - F money feed (marker: ranr-f-money). Logic: custom_templates/ranr_f_money.jinja
# Muse sends the values as two HA events (admin login only). HA checks, stores and dates them.
# Freshness: sensor.ranr_feed_balances / bills / debts. Readouts: sensor.ranr_money_balances / bills / debts.
# The recorder leaves out the events and every entity that holds a value. That takes effect at the next restart,
# so nothing is accepted until HA has restarted once with this file (input_number.ranr_f_money_ready).
lovelace:
  dashboards:
    ranr-f-money:
      mode: yaml
      title: RANR F money check
      icon: mdi:flask-outline
      show_in_sidebar: false
      require_admin: true
      filename: dashboards/ranr_f_money.yaml

recorder:
  exclude:
    event_types:
      - ranr_f_balances
      - ranr_f_tracker
    entity_globs:
      - sensor.ranr_f_balances_data
      - sensor.ranr_f_tracker_data
      - sensor.ranr_money_*

input_number:
  ranr_f_balances: {name: 'RANR F balances source time', min: 0, max: 4102444800, step: 1, mode: box}
  ranr_f_bills: {name: 'RANR F bills reader run', min: 0, max: 4102444800, step: 1, mode: box}
  ranr_f_debts: {name: 'RANR F debts reader run', min: 0, max: 4102444800, step: 1, mode: box}
  ranr_f_money_ready: {name: 'RANR F money ready since', min: 0, max: 4102444800, step: 1, mode: box}

automation:
  - id: ranr_f_money_ready
    alias: "RANR F money: ready after a restart"
    triggers:
      - trigger: homeassistant
        event: start
    actions:
      - action: input_number.set_value
        target: {entity_id: input_number.ranr_f_money_ready}
        data: {value: "{{ now().timestamp() | int }}"}

template:
  - triggers:
      - trigger: event
        event_type: ranr_f_balances
    variables:
      clean: "{% from 'ranr_f_money.jinja' import clean_balances %}{{ clean_balances(trigger.event.data) | from_json }}"
    conditions:
      - condition: template
        value_template: "{{ clean.ok }}"
    actions:
      - action: input_number.set_value
        target: {entity_id: input_number.ranr_f_balances}
        data: {value: "{{ clean.t }}"}
    sensor:
      - name: RANR F balances data
        unique_id: ranr_f_balances_data
        icon: mdi:database-import
        state: "{{ clean.t }}"
        attributes:
          rows: "{{ clean.rows }}"
  - triggers:
      - trigger: event
        event_type: ranr_f_tracker
    variables:
      clean: "{% from 'ranr_f_money.jinja' import clean_tracker %}{{ clean_tracker(trigger.event.data) | from_json }}"
    conditions:
      - condition: template
        value_template: "{{ clean.ok }}"
    actions:
      - action: input_number.set_value
        target: {entity_id: input_number.ranr_f_bills}
        data: {value: "{{ clean.t }}"}
      - action: input_number.set_value
        target: {entity_id: input_number.ranr_f_debts}
        data: {value: "{{ clean.t }}"}
    sensor:
      - name: RANR F tracker data
        unique_id: ranr_f_tracker_data
        icon: mdi:database-import
        state: "{{ clean.t }}"
        attributes:
          rows: "{{ clean.rows }}"
  - sensor:
      - name: RANR feed balances
        unique_id: ranr_f_feed_balances
        icon: mdi:timer-sand
        state: "{% from 'ranr_f_money.jinja' import info %}{{ (info('balances') | from_json).state }}"
        attributes:
          last_report: "{% from 'ranr_f_money.jinja' import info %}{{ (info('balances') | from_json).last_report }}"
          stale_since: "{% from 'ranr_f_money.jinja' import info %}{{ (info('balances') | from_json).stale_since }}"
          limit_min: "{% from 'ranr_f_money.jinja' import info %}{{ (info('balances') | from_json).limit_min }}"
          standin: "{% from 'ranr_f_money.jinja' import info %}{{ (info('balances') | from_json).standin }}"
          source: "{% from 'ranr_f_money.jinja' import info %}{{ (info('balances') | from_json).source }}"
      - name: RANR feed bills
        unique_id: ranr_f_feed_bills
        icon: mdi:timer-sand
        state: "{% from 'ranr_f_money.jinja' import info %}{{ (info('bills') | from_json).state }}"
        attributes:
          last_report: "{% from 'ranr_f_money.jinja' import info %}{{ (info('bills') | from_json).last_report }}"
          stale_since: "{% from 'ranr_f_money.jinja' import info %}{{ (info('bills') | from_json).stale_since }}"
          limit_min: "{% from 'ranr_f_money.jinja' import info %}{{ (info('bills') | from_json).limit_min }}"
          standin: "{% from 'ranr_f_money.jinja' import info %}{{ (info('bills') | from_json).standin }}"
          source: "{% from 'ranr_f_money.jinja' import info %}{{ (info('bills') | from_json).source }}"
      - name: RANR feed debts
        unique_id: ranr_f_feed_debts
        icon: mdi:timer-sand
        state: "{% from 'ranr_f_money.jinja' import info %}{{ (info('debts') | from_json).state }}"
        attributes:
          last_report: "{% from 'ranr_f_money.jinja' import info %}{{ (info('debts') | from_json).last_report }}"
          stale_since: "{% from 'ranr_f_money.jinja' import info %}{{ (info('debts') | from_json).stale_since }}"
          limit_min: "{% from 'ranr_f_money.jinja' import info %}{{ (info('debts') | from_json).limit_min }}"
          standin: "{% from 'ranr_f_money.jinja' import info %}{{ (info('debts') | from_json).standin }}"
          source: "{% from 'ranr_f_money.jinja' import info %}{{ (info('debts') | from_json).source }}"
      - name: RANR money balances
        unique_id: ranr_f_money_balances
        icon: mdi:wallet
        state: "{% from 'ranr_f_money.jinja' import balances %}{{ (balances() | from_json)['state'] }}"
        attributes:
          accounts: "{% from 'ranr_f_money.jinja' import balances %}{{ (balances() | from_json)['accounts'] }}"
          total: "{% from 'ranr_f_money.jinja' import balances %}{{ (balances() | from_json)['total'] }}"
          as_of: "{% from 'ranr_f_money.jinja' import balances %}{{ (balances() | from_json)['as_of'] }}"
      - name: RANR money bills
        unique_id: ranr_f_money_bills
        icon: mdi:receipt-text
        state: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['state'] }}"
        attributes:
          rows: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['rows'] }}"
          next_label: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['next_label'] }}"
          next_due: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['next_due'] }}"
          next_amount: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['next_amount'] }}"
          due_7d: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['due_7d'] }}"
          attention: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['attention'] }}"
          complete: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['complete'] }}"
          total: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['total'] }}"
          as_of: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('bills') | from_json)['as_of'] }}"
      - name: RANR money debts
        unique_id: ranr_f_money_debts
        icon: mdi:credit-card-clock
        state: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['state'] }}"
        attributes:
          rows: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['rows'] }}"
          next_label: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['next_label'] }}"
          next_due: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['next_due'] }}"
          next_amount: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['next_amount'] }}"
          due_7d: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['due_7d'] }}"
          attention: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['attention'] }}"
          complete: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['complete'] }}"
          total: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['total'] }}"
          as_of: "{% from 'ranr_f_money.jinja' import owed %}{{ (owed('debts') | from_json)['as_of'] }}"
RANR_EOF
cat > "$STAGE/logic.jinja" <<'RANR_EOF'
{#- RANR Home F - feeds. Four states only: Live / Stale / No feed / Error. Anything not Live shows no reading.
    The stand-in (input_text.ranr_s0a_standin and its helpers) is S0a's; nothing of S0a is changed. -#}
{%- set FLOOR = 946684800 -%}
{%- set UNUSABLE = ['unavailable', 'unknown', 'none', 'None', ''] -%}
{#- Money: balances (6 h), bills and debts (the Gmail reader must have finished a run inside 26 h, and a
    statement older than 35 days reads Stale whatever the reader does). -#}
{%- set UNITS = {
  'balances': {'limit': 360, 'data': 'sensor.ranr_f_balances_data'},
  'bills': {'limit': 1560, 'data': 'sensor.ranr_f_tracker_data'},
  'debts': {'limit': 1560, 'data': 'sensor.ranr_f_tracker_data'},
} -%}
{%- set KINDS = {'bills': 'bill', 'debts': 'debt'} -%}
{%- set STATEMENT_DAYS = 35 -%}
{%- set STATUSES = ['due', 'paid', 'overdue', 'retry', 'unconfirmed'] -%}
{%- set AMOUNT = '-?[0-9]{1,9}([.][0-9]{1,2})?$' -%}
{%- set DAY = '[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$' -%}

{#- ------------------------------------------------------------------------------- what may be stored -#}
{#- the source time of a payload, or 0 when it must be refused: before HA's first restart with this package
    (the history exclusion is not active until then), not newer than the stored one, or in the future -#}
{% macro source_time(v, stamp) -%}
{%- set ready = states('input_number.ranr_f_money_ready') | float(0) -%}
{{- v | int if (ready >= FLOOR and v is number and FLOOR <= v <= now().timestamp() + 300
               and v | int > states(stamp) | float(0)) else 0 -}}
{%- endmacro %}

{% macro clean_balances(d) -%}
{%- set ns = namespace(rows=[], bad=0) -%}
{%- set m = d if d is mapping else {} -%}
{%- set a = m.get('accounts') -%}
{%- set t = source_time(m.get('read_at'), 'input_number.ranr_f_balances') | int -%}
{%- if a is sequence and a is not string and a is not mapping and 1 <= a | count <= 30 -%}
  {%- for r in a -%}
    {%- if r is mapping and r.get('label') is string and 1 <= r.get('label') | length <= 40
          and r.get('balance') is string and r.get('balance') is match(AMOUNT)
          and r.get('role', '') in ['', 'ring']
          and r.get('goal', '') is string and (r.get('goal', '') == '' or r.get('goal') is match(AMOUNT)) -%}
      {%- set ns.rows = ns.rows + [{'label': r.get('label'), 'balance': r.get('balance'),
                                    'role': r.get('role', ''), 'goal': r.get('goal', '')}] -%}
    {%- else -%}{%- set ns.bad = ns.bad + 1 -%}
    {%- endif -%}
  {%- endfor -%}
{%- endif -%}
{%- set ok = t > 0 and ns.bad == 0 and ns.rows | count > 0 and m.get('v') == 1 -%}
{{- {'ok': ok, 't': t, 'rows': ns.rows if ok else []} | to_json -}}
{%- endmacro %}

{% macro clean_tracker(d) -%}
{%- set ns = namespace(rows=[], bad=0) -%}
{%- set m = d if d is mapping else {} -%}
{%- set a = m.get('rows') -%}
{%- set v = m.get('reader_run_at') -%}
{%- set t = source_time(v, 'input_number.ranr_f_bills') | int -%}
{%- if a is sequence and a is not string and a is not mapping and 1 <= a | count <= 60 -%}
  {%- for r in a -%}
    {%- if r is mapping and r.get('kind') in ['bill', 'debt'] and r.get('status') in STATUSES
          and r.get('label') is string and 1 <= r.get('label') | length <= 40
          and r.get('amount') is string and (r.get('amount') == '' or r.get('amount') is match(AMOUNT))
          and r.get('due') is string and (r.get('due') == '' or r.get('due') is match(DAY))
          and r.get('statement_date') is string
          and (r.get('statement_date') == '' or r.get('statement_date') is match(DAY)) -%}
      {%- set ns.rows = ns.rows + [{'kind': r.get('kind'), 'label': r.get('label'), 'amount': r.get('amount'),
                                    'due': r.get('due'), 'status': r.get('status'),
                                    'statement_date': r.get('statement_date')}] -%}
    {%- else -%}{%- set ns.bad = ns.bad + 1 -%}
    {%- endif -%}
  {%- endfor -%}
{%- endif -%}
{%- set ok = t > 0 and ns.bad == 0 and ns.rows | count > 0 and m.get('v') == 1 -%}
{{- {'ok': ok, 't': t, 'rows': ns.rows if ok else []} | to_json -}}
{%- endmacro %}

{#- ------------------------------------------------------------------------------------------ freshness -#}
{% macro stored_rows(sensor) -%}
{{- (state_attr(sensor, 'rows') or []) | to_json -}}
{%- endmacro %}

{#- one bill or debt: how much its own statement can be trusted -#}
{% macro row_state(r) -%}
{%- set today = now().strftime('%Y-%m-%d') -%}
{%- set oldest = (now() - timedelta(days=STATEMENT_DAYS)).strftime('%Y-%m-%d') -%}
{%- if r['status'] == 'unconfirmed' or r['amount'] == '' or r['statement_date'] == ''
      or r['statement_date'] > today -%}No feed
{%- elif r['statement_date'] < oldest -%}Stale
{%- else -%}Live
{%- endif -%}
{%- endmacro %}

{% macro content(u) -%}
{%- set out = {'state': 'Live', 'since': ''} -%}
{%- if u in KINDS -%}
  {%- set ns = namespace(live=0, stale=0, newest='') -%}
  {%- for r in (stored_rows(UNITS[u]['data']) | from_json) if r['kind'] == KINDS[u] -%}
    {%- set s = row_state(r) | trim -%}
    {%- if s == 'Live' -%}{%- set ns.live = ns.live + 1 -%}
    {%- elif s == 'Stale' -%}
      {%- set ns.stale = ns.stale + 1 -%}{%- set ns.newest = [ns.newest, r['statement_date']] | max -%}
    {%- endif -%}
  {%- endfor -%}
  {%- if not ns.live and ns.stale -%}
    {%- set out = {'state': 'Stale', 'since':
                   (as_datetime(ns.newest) + timedelta(days=STATEMENT_DAYS + 1)).strftime('%d/%m %H:%M')} -%}
  {%- elif not ns.live -%}
    {%- set out = {'state': 'No feed', 'since': ''} -%}
  {%- endif -%}
{%- endif -%}
{{- out | to_json -}}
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

{#- ------------------------------------------------------------------------------------------- readouts -#}
{% macro dm(d) -%}
{{- d[8:10] ~ '/' ~ d[5:7] if d else '' -}}
{%- endmacro %}

{#- {state, accounts, total (every account but the ring saver), as_of} -#}
{% macro balances() -%}
{%- set f = info('balances') | from_json -%}
{%- set out = {'state': 'no feed', 'accounts': [], 'total': '', 'as_of': ''} -%}
{%- if f['state'] == 'Live' -%}
  {%- set rows = stored_rows(UNITS['balances']['data']) | from_json -%}
  {%- set ns = namespace(sum=0) -%}
  {%- for r in rows if r['role'] != 'ring' -%}{%- set ns.sum = ns.sum + r['balance'] | float -%}{%- endfor -%}
  {%- set out = {'state': rows | count, 'accounts': rows, 'total': '%.2f' | format(ns.sum),
                 'as_of': f['last_report']} -%}
{%- endif -%}
{{- out | to_json -}}
{%- endmacro %}

{#- {state (unpaid rows), rows, next_*, due_7d, attention, complete, total, as_of}. A row that is not Live
    carries no amount and no due date; total is given only when every unpaid row is Live. -#}
{% macro owed(u) -%}
{%- set f = info(u) | from_json -%}
{%- set out = {'state': 'no feed', 'rows': [], 'next_label': '', 'next_due': '', 'next_amount': '',
               'due_7d': '', 'attention': '', 'complete': false, 'total': '', 'as_of': ''} -%}
{%- if f['state'] == 'Live' -%}
  {%- set today = now().strftime('%Y-%m-%d') -%}
  {%- set week = (now() + timedelta(days=7)).strftime('%Y-%m-%d') -%}
  {%- set ns = namespace(rows=[], unpaid=0, gaps=0, sum=0, due7=0, att=0, nd='9999', nl='', na='') -%}
  {%- for r in (stored_rows(UNITS[u]['data']) | from_json) if r['kind'] == KINDS[u] -%}
    {%- set s = row_state(r) | trim -%}
    {%- set live = s == 'Live' -%}
    {%- set unpaid = r['status'] != 'paid' -%}
    {%- set ns.rows = ns.rows + [{'label': r['label'], 'state': s, 'status': r['status'],
          'statement': dm(r['statement_date']) | trim,
          'amount': r['amount'] if live else '', 'due': dm(r['due']) | trim if live else '',
          'due_passed': live and unpaid and r['due'] != '' and r['due'] < today}] -%}
    {%- if unpaid -%}
      {%- set ns.unpaid = ns.unpaid + 1 -%}
      {%- if r['status'] in ['overdue', 'retry'] -%}{%- set ns.att = ns.att + 1 -%}{%- endif -%}
      {%- if live -%}
        {%- set ns.sum = ns.sum + r['amount'] | float -%}
        {%- if r['due'] >= today and r['due'] <= week -%}{%- set ns.due7 = ns.due7 + 1 -%}{%- endif -%}
        {%- if r['due'] >= today and r['due'] < ns.nd -%}
          {%- set ns.nd = r['due'] -%}{%- set ns.nl = r['label'] -%}{%- set ns.na = r['amount'] -%}
        {%- endif -%}
      {%- else -%}{%- set ns.gaps = ns.gaps + 1 -%}
      {%- endif -%}
    {%- endif -%}
  {%- endfor -%}
  {%- set out = {'state': ns.unpaid, 'rows': ns.rows, 'next_label': ns.nl,
                 'next_due': dm(ns.nd) | trim if ns.nl else '', 'next_amount': ns.na, 'due_7d': ns.due7,
                 'attention': ns.att, 'complete': ns.gaps == 0,
                 'total': '%.2f' | format(ns.sum) if ns.gaps == 0 else '', 'as_of': f['last_report']} -%}
{%- endif -%}
{{- out | to_json -}}
{%- endmacro %}
RANR_EOF
cat > "$STAGE/dash.yaml" <<'RANR_EOF'
# RANR Home - F money check page. Admin only, hidden. Proof page for the F gate, not a family screen.
title: RANR F money check
views:
  - title: Money check
    path: check
    cards:
      - type: markdown
        content: |
          {% set ok = ['Live', 'Stale', 'No feed', 'Error'] %}
          {% for u in ['balances', 'bills', 'debts'] %}
          {% set s = states('sensor.ranr_feed_' ~ u) %}
          **{{ u | capitalize }}: {{ s if s in ok else 'Error' }}**, last report {{ state_attr('sensor.ranr_feed_' ~ u, 'last_report') or 'never' }}{% if state_attr('sensor.ranr_feed_' ~ u, 'stale_since') %}, stale since {{ state_attr('sensor.ranr_feed_' ~ u, 'stale_since') }}{% endif %}

          {% endfor %}
          ### Balances
          {% if states('sensor.ranr_feed_balances') == 'Live' %}
          {% for r in state_attr('sensor.ranr_money_balances', 'accounts') or [] %}
          - {{ r.label }}: ${{ r.balance }}{% if r.goal %} of ${{ r.goal }}{% endif %}

          {% endfor %}
          {% else %}
          no feed
          {% endif %}
          {% for u in ['bills', 'debts'] %}

          ### {{ u | capitalize }}
          {% if states('sensor.ranr_feed_' ~ u) == 'Live' %}
          {% for r in state_attr('sensor.ranr_money_' ~ u, 'rows') or [] %}
          - {{ r.label }}: {% if r.state == 'Live' %}${{ r.amount }} {{ r.status }}{% if r.due %}, due {{ r.due }}{% endif %}{% if r.due_passed %} (date passed){% endif %}{% else %}{{ r.state }}{% endif %}{% if r.statement %}, statement {{ r.statement }}{% endif %}

          {% endfor %}
          {% else %}
          no feed
          {% endif %}
          {% endfor %}

          Version F-money-1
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
  *) LAST="RESULT: F-MONEY FAILED: no result line; diag=work/048-fmoney.diag" ;;
esac
puller_report "048-fmoney" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 048 done"
