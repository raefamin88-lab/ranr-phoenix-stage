#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 069-calsync: the house half of the recurring one-way calendar copy.
# Never restarts Home Assistant, never deletes. Self-contained. Needs package 024 and the four local calendars.
# HA's config check runs before and after; anything new puts the old files back.
# OWED AFTER IT: one restart of Home Assistant, then: check.
# Source and notes: RANR repo, muse/workers/code/outbox/0069-calsync.md.
# In Termux on the phone:  bash ~/puller/work/pkg-069-calsync.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-069-calsync.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-069-calsync"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/069-calsync.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE/component"; then
  puller_report "069-calsync" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/component/__init__.py" <<'RANR_EOF'
"""RANR calendar copy, the Home Assistant half. One way only.

Ranr's scheduled job reads Google and calls `ranr_calsync.apply` with one calendar's events. This makes that Local
Calendar match, inside the given days, and then stamps the time with Home Assistant's own clock. It never talks to
Google, writes only the Local Calendars named in YAML, and keeps title and times only (no place, no notes).
Errors, logs and responses carry counts and positions, never an event's title or time.
"""
from __future__ import annotations

import asyncio
from collections import Counter
from datetime import date, datetime, time, timedelta

import voluptuous as vol

from homeassistant.components.calendar.const import DATA_COMPONENT
from homeassistant.core import HomeAssistant, ServiceCall, SupportsResponse
from homeassistant.exceptions import HomeAssistantError, ServiceValidationError
from homeassistant.helpers import config_validation as cv, entity_registry as er
from homeassistant.helpers.discovery import async_load_platform
from homeassistant.helpers.service import async_register_admin_service
from homeassistant.util import dt as dt_util

DOMAIN = "ranr_calsync"
CONFIG_SCHEMA = vol.Schema(
    {DOMAIN: vol.Schema({vol.Required("calendars"): [cv.entity_domain("calendar")]})}, extra=vol.ALLOW_EXTRA)
# No field rules here on purpose: a schema error can quote the value it rejects, and the values are event titles.
ANY_FIELDS = vol.Schema({}, extra=vol.ALLOW_EXTRA)

PULL_MAX_AGE = timedelta(minutes=30)
AHEAD_SLACK = timedelta(minutes=5)
MAX_DAYS = 62
MAX_EVENTS = 2000


def _refuse(why: str) -> ServiceValidationError:
    return ServiceValidationError(f"calendar copy refused: {why}")


def _day(value, name: str) -> date:
    try:
        return date.fromisoformat(value)
    except (TypeError, ValueError):
        raise _refuse(f"{name} must be YYYY-MM-DD") from None


def _moment(value) -> date | datetime | None:
    """'YYYY-MM-DD', an ISO time, or Google's {"date": ..} / {"dateTime": ..}; a time comes back in house time."""
    if isinstance(value, dict):
        value = value.get("date") or value.get("dateTime")
    if not isinstance(value, str):
        return None
    try:
        if len(value) == 10:
            return date.fromisoformat(value)
        moment = datetime.fromisoformat(value)
    except ValueError:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=dt_util.get_default_time_zone())
    return dt_util.as_local(moment).replace(microsecond=0)


def _key(summary: str, start, end) -> tuple:
    mark = lambda v: v.timestamp() if isinstance(v, datetime) else v.isoformat()
    return summary, mark(start), mark(end)


def _midnight(day: date) -> datetime:
    return datetime.combine(day, time.min, tzinfo=dt_util.get_default_time_zone())


def _wanted(events: list, first: date, last: date) -> tuple[list, int]:
    """[(summary, start, end)] that fall in the days asked for, and how many fell outside."""
    rows, outside = [], 0
    for n, item in enumerate(events):
        if not isinstance(item, dict):
            raise _refuse(f"event {n} is not a mapping")
        if item.get("status") == "cancelled":
            continue
        start, end = _moment(item.get("start")), _moment(item.get("end"))
        if start is None or end is None or isinstance(start, datetime) != isinstance(end, datetime):
            raise _refuse(f"event {n} has no usable start and end")
        if end < start:
            raise _refuse(f"event {n} ends before it starts")
        if end == start:                      # a calendar file cannot hold an event with no length
            end = start + (timedelta(minutes=1) if isinstance(start, datetime) else timedelta(days=1))
        summary = item.get("summary")
        summary = (summary.strip()[:255] if isinstance(summary, str) else "") or "(no title)"
        if isinstance(start, datetime):
            inside = end > _midnight(first) and start < _midnight(last)
        else:
            inside = end > first and start < last
        if inside:
            rows.append((summary, start, end))
        else:
            outside += 1
    return rows, outside


async def async_setup(hass: HomeAssistant, config) -> bool:
    if DOMAIN not in config:
        return True
    calendars = config[DOMAIN]["calendars"]
    data = hass.data[DOMAIN] = {"calendars": calendars, "sensors": {}}
    lock = asyncio.Lock()

    async def apply(call: ServiceCall) -> dict:
        args = call.data
        target = args.get("calendar")
        if target not in calendars:
            raise _refuse("not one of the calendars this copies")
        registered = er.async_get(hass).async_get(target)
        if registered is None or registered.platform != "local_calendar":
            raise _refuse("only a Local Calendar can be written")
        entity = hass.data[DATA_COMPONENT].get_entity(target)
        sensor = data["sensors"].get(target)
        if entity is None or sensor is None:
            raise _refuse("that calendar is not there")

        now = dt_util.now()
        try:
            pulled = datetime.fromisoformat(args.get("pulled_at"))
        except (TypeError, ValueError):
            pulled = None
        if pulled is None or pulled.tzinfo is None:
            raise _refuse("pulled_at must be an ISO time with its UTC offset")
        if not now - PULL_MAX_AGE <= pulled <= now + AHEAD_SLACK:
            raise _refuse("pulled_at is not from the last 30 minutes")
        first, last = _day(args.get("window_start"), "window_start"), _day(args.get("window_end"), "window_end")
        if not 1 <= (last - first).days <= MAX_DAYS or not first <= now.date() < last:
            raise _refuse(f"the window must be 1 to {MAX_DAYS} days and hold today (the end day is left out)")
        events = args.get("events")
        if not isinstance(events, list) or len(events) > MAX_EVENTS:
            raise _refuse(f"events must be a list of at most {MAX_EVENTS}")
        if args.get("count") != len(events):
            raise _refuse("count does not match the number of events received")
        rows, outside = _wanted(events, first, last)

        async with lock:
            have = await entity.async_get_events(hass, _midnight(first), _midnight(last))
            spare = Counter(_key(*row) for row in rows)
            drop, kept = [], 0
            for event in have:
                key = _key(event.summary, event.start, event.end)
                # an event that still carries a place or notes is written again without them
                if spare[key] > 0 and not event.location and not event.description:
                    spare[key] -= 1
                    kept += 1
                else:
                    drop.append(event)
            add = []
            for row in rows:
                key = _key(*row)
                if spare[key] > 0:
                    spare[key] -= 1
                    add.append(row)
            if have and not rows and args.get("allow_empty") is not True:
                raise _refuse(f"no events sent but {len(have)} are there; send allow_empty true if that is right")
            if rows and len(drop) > max(10, len(have) // 2) and args.get("allow_big_change") is not True:
                raise _refuse(f"it would remove {len(drop)} of {len(have)}; check it is the right calendar, "
                              "then send allow_big_change true")
            done = 0
            try:
                for event in drop:
                    await entity.async_delete_event(event.uid, recurrence_id=event.recurrence_id)
                    done += 1
                for summary, start, end in add:
                    await entity.async_create_event(summary=summary, dtstart=start, dtend=end)
                    done += 1
            except Exception as err:          # type only: a message could quote an event
                raise HomeAssistantError(
                    f"calendar copy stopped after {done} changes ({type(err).__name__}); not stamped") from None
            stamped = dt_util.now().replace(microsecond=0)
            sensor.stamp(stamped)
        return {"calendar": target, "added": len(add), "removed": len(drop), "kept": kept, "outside": outside,
                "stamped": stamped.isoformat()}

    hass.async_create_task(async_load_platform(hass, "sensor", DOMAIN, {}, config))
    async_register_admin_service(hass, DOMAIN, "apply", apply, schema=ANY_FIELDS,
                                 supports_response=SupportsResponse.OPTIONAL)
    return True
RANR_EOF
cat > "$STAGE/component/manifest.json" <<'RANR_EOF'
{
  "domain": "ranr_calsync",
  "name": "RANR calendar copy",
  "version": "1.0.0",
  "dependencies": ["calendar"],
  "codeowners": [],
  "iot_class": "local_push",
  "requirements": []
}
RANR_EOF
cat > "$STAGE/component/sensor.py" <<'RANR_EOF'
"""One "last good copy" time per calendar. Only a finished copy moves it; it survives a restart."""
from __future__ import annotations

from datetime import datetime

from homeassistant.components.sensor import RestoreSensor, SensorDeviceClass
from homeassistant.core import HomeAssistant, callback
from homeassistant.helpers.event import async_track_state_change_event
from homeassistant.helpers.start import async_at_started


async def async_setup_platform(hass: HomeAssistant, config, async_add_entities, discovery_info=None) -> None:
    if discovery_info is None:
        return
    data = hass.data["ranr_calsync"]
    async_add_entities(CopyStamp(data, calendar) for calendar in data["calendars"])


class CopyStamp(RestoreSensor):
    """Unavailable when its calendar is gone, so a removed calendar reads "No feed" and not "Live"."""

    _attr_device_class = SensorDeviceClass.TIMESTAMP
    _attr_should_poll = False

    def __init__(self, data: dict, calendar: str) -> None:
        name = calendar.split(".", 1)[1]
        self._data, self._calendar = data, calendar
        self.entity_id = f"sensor.ranr_calsync_{name}"
        self._attr_unique_id = f"ranr_calsync_{name}"
        self._attr_name = f"RANR calsync {name}"

    async def async_added_to_hass(self) -> None:
        await super().async_added_to_hass()
        last = await self.async_get_last_sensor_data()
        if last is not None and isinstance(last.native_value, datetime):
            self._attr_native_value = last.native_value
        self._data["sensors"][self._calendar] = self
        self.async_on_remove(async_track_state_change_event(self.hass, [self._calendar], self._calendar_changed))
        self.async_on_remove(async_at_started(self.hass, self._started))

    @callback
    def _calendar_changed(self, event) -> None:
        self.async_write_ha_state()

    @callback
    def _started(self, hass: HomeAssistant) -> None:
        self.async_write_ha_state()

    @property
    def available(self) -> bool:
        state = self.hass.states.get(self._calendar)
        return state is not None and state.state != "unavailable"

    @callback
    def stamp(self, when: datetime) -> None:
        self._attr_native_value = when
        self.async_write_ha_state()
RANR_EOF
cat > "$STAGE/component/services.yaml" <<'RANR_EOF'
apply:
  fields:
    calendar:
      required: true
      selector:
        entity:
          domain: calendar
          integration: local_calendar
    pulled_at:
      required: true
      example: "2026-12-25T18:20:00+11:00"
      selector:
        text:
    window_start:
      required: true
      example: "2026-12-25"
      selector:
        date:
    window_end:
      required: true
      example: "2027-01-15"
      selector:
        date:
    count:
      required: true
      selector:
        number:
          min: 0
          max: 2000
          mode: box
    events:
      required: true
      selector:
        object:
    allow_empty:
      selector:
        boolean:
    allow_big_change:
      selector:
        boolean:
RANR_EOF
cat > "$STAGE/ranr_calsync.yaml" <<'RANR_EOF'
# RANR calendar copy, house half (marker: ranr-calsync). Ranr's job calls ranr_calsync.apply.
# Off switch for the copied events: delete the four Local Calendar entries (never the bins one).
# Removing the package: its rollback (moves files, never deletes).
ranr_calsync:
  calendars:
    - calendar.own
    - calendar.family
    - calendar.routines
    - __FP_270372bc24773b463fa80e87__
RANR_EOF
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "label": "069-calsync",
 "calendars": [
  "calendar.own",
  "calendar.family",
  "calendar.routines",
  "__FP_270372bc24773b463fa80e87__"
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
cat > "$STAGE/install_069.py" <<'RANR_EOF'
"""Package 069: the house half of the recurring calendar copy.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install_069.py [--config /opt/haconfig] [--check | --rollback]

It adds the ranr_calsync integration and its package file, and turns the four calendar feeds from "the calendar
exists" into "the last good copy is recent enough". HA's own config check runs before and after; anything new puts
the old files back. It never restarts Home Assistant: the restart is owed. Until the restart nothing changes; after
it the four feeds read "No feed" until the first copy.
"""
import json
import pathlib
import re
import time

from common import (HA, Refused, Undo, archive, config_report, diag, judge_config, load_json, log_errors, resolve,
                    run, save_json, sha, write)

HERE = pathlib.Path(__file__).resolve().parent
FEEDS_REL = "custom_templates/ranr_s0a_feeds.jinja"
PKG_REL = "packages/ranr_calsync.yaml"
COMPONENT = "custom_components/ranr_calsync"
RECORD = "ranr_backup/069.installed.json"
LIMIT_MIN = 480                       # "Stale" after this: the copy runs every 3 hours, so two missed runs


def spec() -> dict:
    return json.loads((HERE / "stage.json").read_text())


def calendars(states: dict) -> list:
    return [resolve(c, states) for c in spec()["calendars"]]


def name_of(calendar: str) -> str:
    return calendar.split(".", 1)[1]


def feeds_of(text: str) -> dict:
    import jinja2
    return dict(jinja2.Environment().from_string(text).module.FEEDS)


def new_feed(name: str) -> dict:
    return {"kind": "value", "limit": LIMIT_MIN, "src": [f"sensor.ranr_calsync_{name}"]}


def rewrite_feeds(text: str, names: list) -> str:
    old = feeds_of(text)
    out = text
    for name in names:
        key = f"cal_{name}"
        line = re.compile(rf"(?m)^([ \t]*'{key}':[ \t]*)\{{[^{{}}\n]*\}}(,?[ \t]*)$")
        if old.get(key, {}).get("kind") != "link" or len(line.findall(out)) != 1:
            raise Refused(f"the feed settings line for calendar {names.index(name) + 1} is not as expected")
        out = line.sub(lambda m: m.group(1) + repr(new_feed(name)) + m.group(2), out)
    want = dict(old, **{f"cal_{n}": new_feed(n) for n in names})
    if feeds_of(out) != want:
        raise Refused("the edited feed settings do not read back as intended")
    return out


def our_files(names: list, states: dict) -> dict:
    out = {f"{COMPONENT}/{p.name}": p.read_bytes() for p in sorted((HERE / "component").iterdir())}
    out[PKG_REL] = resolve((HERE / "ranr_calsync.yaml").read_text(), states).encode()
    return out


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    ha.need_admin()
    states = ha.states()
    cals = calendars(states)
    missing = [c for c in cals if c not in states]
    if missing:
        raise Refused(f"{len(missing)} of the four calendars are not there")
    for n, cal in enumerate(cals, 1):
        entry = ha.ws("config/entity_registry/get", entity_id=cal) or {}
        if entry.get("platform") != "local_calendar":
            raise Refused(f"calendar {n} is not a Local Calendar")
    names = [name_of(c) for c in cals]
    if not (cfg / FEEDS_REL).is_file():
        raise Refused("the feed settings file is not there")

    wanted = our_files(names, states)
    record = load_json(cfg / RECORD, None)
    if record and all((cfg / r).is_file() and sha((cfg / r).read_bytes()) == h for r, h in record["files"].items()):
        return "OK already in place; nothing changed"
    for rel, data in wanted.items():
        if (cfg / rel).exists() and (cfg / rel).read_bytes() != data:
            raise Refused(f"{rel} exists and is not ours")
    feeds = (cfg / FEEDS_REL).read_bytes()
    wanted[FEEDS_REL] = rewrite_feeds(feeds.decode(), names).encode()

    since = time.time()
    before = config_report(cfg, args.hass)
    kept = archive(cfg, [FEEDS_REL], "069-replaced", copy=True)
    added = [r for r in wanted if r != FEEDS_REL]
    try:
        for rel, data in wanted.items():
            write(cfg / rel, data)
        checked = judge_config(before, config_report(cfg, args.hass))
    except BaseException as e:
        write(cfg / FEEDS_REL, feeds)
        archive(cfg, added, "069-undone")
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}; no restart"

    save_json(cfg / RECORD, {"at": since, "backup": kept.name, "previous": sha(feeds), "names": names,
                             "files": {r: sha(d) for r, d in wanted.items()}})
    return f"OK chk={checked} files={len(wanted)}; OWED restart HA, then: check; feeds read No feed until the first copy"


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "CHECK: not installed"
    changed = [r for r, h in record["files"].items() if not (cfg / r).is_file() or sha((cfg / r).read_bytes()) != h]
    for rel in changed:
        diag("changed", rel)
    action = "ready" if any(d.get("domain") == "ranr_calsync" and "apply" in d.get("services", {})
                            for d in ha.get("/api/services")) else "MISSING"
    states = ha.states()
    words = [states.get(f"sensor.ranr_feed_cal_{n}", {}).get("state", "MISSING") for n in record["names"]]
    live = words.count("Live")
    diag("feeds", *words)
    sensors = sum(f"sensor.ranr_calsync_{n}" in states for n in record["names"])
    logerr = log_errors(ha, record["at"], ("ranr_calsync", "calendar copy"))
    # "Live" from the old "calendar exists" settings would mean the edit never loaded
    old = sum(states.get(f"sensor.ranr_feed_cal_{n}", {}).get("state") == "Live"
              and states.get(f"sensor.ranr_calsync_{n}", {}).get("state") in (None, "unknown", "unavailable")
              for n in record["names"])
    ok = not changed and action == "ready" and sensors == 4 and not old and logerr == "0"
    return (f"RESTART-CHECK {'OK' if ok else 'CHECK'} LOGERR={logerr} action={action} stamps={sensors}/4 "
            f"feeds-live={live}/4 changed={len(changed)}")


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "NOTHING TO ROLL BACK"
    kept = cfg / "ranr_backup" / record["backup"]
    if not (kept / FEEDS_REL).is_file() or sha((kept / FEEDS_REL).read_bytes()) != record["previous"]:
        raise Refused("the backup of the feed settings is not there")
    now = sha((cfg / FEEDS_REL).read_bytes()) if (cfg / FEEDS_REL).is_file() else ""
    if now not in (record["files"][FEEDS_REL], record["previous"]):
        raise Refused(f"{FEEDS_REL} was changed since package 069")
    archive(cfg, [r for r in record["files"] if r != FEEDS_REL] + [RECORD], "069-rolledback")
    write(cfg / FEEDS_REL, (kept / FEEDS_REL).read_bytes())
    return "ROLLED BACK; OWED restart HA"


def main(argv=None) -> int:
    return run(spec()["label"], {"": install, "check": check, "rollback": rollback}, argv=argv)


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
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install_069.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 069-calsync FAILED: no result line (stopped or timed out); diag=work/069-calsync.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "069-calsync" "$LAST" "$SELF_SHA"
echo "package 069-calsync done"
