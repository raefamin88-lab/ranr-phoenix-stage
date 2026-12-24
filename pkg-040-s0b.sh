#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 040-s0b: RANR Home S0b, register Fire + Bins.
# Places /config/packages/ranr_s0b.yaml and /config/custom_templates/ranr_s0b.jinja, reloads them through Home
# Assistant's local API, and proves each readout against its source. Undoes itself if a readout does not match.
# NO restart. Touches no other file and no Zigbee2MQTT. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0035-s0b-build.md.
# Undo, in Termux on the phone:  bash ~/puller/work/pkg-040-s0b.sh rollback
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-040-s0b.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-s0b"
STAGE="$ROOTFS$GUEST_STAGE"
MODE=""; [ "$1" = "rollback" ] && MODE="--rollback"
if ! mkdir -p "$STAGE"; then
  puller_report "040-s0b" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/install.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""RANR Home S0b: register Fire + Bins. Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install.py [--config /opt/haconfig] [--rollback]

Places two files of its own (a package and a template file), reloads them through Home Assistant's local API
(no restart), then proves each readout against its source. A readout that does not match its own source entity
or calendar undoes the whole install. A source that is down, old or in disagreement with itself is reported,
not treated as a fault of the package. It never restarts, never deletes, never touches a file it did not
place, never prints the token, the address or a config line. The last line is `RESULT: ...` (185 characters).
"""
import argparse
import asyncio
import contextlib
import datetime as dt
import hashlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from zoneinfo import ZoneInfo

HERE = pathlib.Path(__file__).resolve().parent
OURS = {"custom_templates/ranr_s0b.jinja": "ranr_s0b.jinja", "packages/ranr_s0b.yaml": "ranr_s0b.yaml"}
RECORD_REL = "ranr_backup/S0b.installed.json"
DEFINES_OUR_NAMES = (r"(?m)^\s*ranr_s0b_\w+\s*:|\b(unique_)?id:\s*['\"]?ranr_s0b_"
                     r"|name:\s*['\"]?RANR (feed (fire|bins)|fire (today|ban)|bins next)\b")
FIRE = "sensor.nsw_fire_danger_greater_sydney_region_rating_today"
BAN = "sensor.nsw_fire_danger_greater_sydney_region_total_fire_ban_today"
BINS = "sensor.bins_next_types"
CALENDAR = "calendar.bins"
SENSORS = ("feed_fire", "feed_bins", "fire_today", "fire_ban", "bins_next")
RELOADS = (("homeassistant", "reload_custom_templates"), ("input_number", "reload"), ("input_text", "reload"),
           ("template", "reload"), ("automation", "reload"))
COLOURS = {"Garbage": "red", "Recycling": "yellow", "Organic": "green"}     # the proof's own copy, on purpose
RATINGS = {"MODERATE": "Moderate", "HIGH": "High", "EXTREME": "Extreme", "CATASTROPHIC": "Catastrophic",
           "NONE": "No rating", "NO RATING": "No rating"}
HOLIDAY_WEEK = (dt.date(2026, 12, 28), dt.date(2027, 1, 3))                 # the open public-holiday question
HOLIDAYS = ["2026-12-25", "2026-12-26", "2026-12-28", "2027-01-01", "2027-01-26", "2027-03-26", "2027-03-27",
            "2027-03-28", "2027-03-29", "2027-04-25", "2027-04-26", "2027-06-14", "2027-10-04", "2027-12-25",
            "2027-12-26", "2027-12-27", "2027-12-28"]                       # the proof's own copy, on purpose
HOLIDAYS_TO = "2027-12-31"
LOG_WORDS = ("ranr_s0b", "ranr_feed_fire", "ranr_feed_bins", "ranr_fire_today", "ranr_fire_ban", "ranr_bins_next")
BAD = (None, "", "unavailable", "unknown", "none", "None")


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: take our files out again."""


def opener(url: str):
    local = url.startswith("http://127.0.0.1")
    return urllib.request.build_opener(urllib.request.ProxyHandler({} if local else None))


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token

    def _req(self, path, body=None):
        req = urllib.request.Request(self.url + path, data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": "Bearer " + self.token,
                                              "Content-Type": "application/json"})
        with opener(self.url).open(req, timeout=120) as r:
            return json.loads(r.read() or b"null")

    def get(self, path):
        return self._req(path)

    def state(self, entity_id):
        """The state object, or None when HA has no such entity."""
        try:
            return self._req(f"/api/states/{entity_id}")
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            raise

    def value(self, entity_id):
        s = self.state(entity_id)
        return s["state"] if s else None

    def call(self, domain, service, data=None):
        return self._req(f"/api/services/{domain}/{service}", data or {})

    def reload(self, removing=False):
        """Template files first when adding, last when removing: a sensor must never outlive its template."""
        for domain, service in reversed(RELOADS) if removing else RELOADS:
            self.call(domain, service)


async def _system_log(url: str, token: str) -> list:
    import aiohttp

    async with aiohttp.ClientSession(trust_env=False) as session:
        async with session.ws_connect(url + "/api/websocket", max_msg_size=0) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "auth", "access_token": token})
            if (await ws.receive_json()).get("type") != "auth_ok":
                raise PermissionError
            await ws.send_json({"id": 1, "type": "system_log/list"})
            while True:
                reply = await ws.receive_json()
                if reply.get("id") == 1 and reply.get("type") == "result":
                    return reply["result"]


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since the install that name this package. HA keeps at most 50 lines, so a full log
    cannot prove there were none: then the count carries a +. Only "0" is clean."""
    try:
        rows = asyncio.run(asyncio.wait_for(_system_log(ha.url, ha.token), 30))
        hits = []
        for e in rows:
            blob = " ".join(str(x) for x in (e.get("name"), e.get("exception"), e.get("source"), *e.get("message", [])))
            if e.get("level") in ("ERROR", "CRITICAL") and e.get("timestamp", 0) >= since:
                hits += [w for w in LOG_WORDS if w in blob][:1]
    except Exception:
        return "unread"
    text = f"{len(hits)}{'+' if len(rows) >= 50 else ''}"
    named = sorted({w if w == "ranr_s0b" else w[len("ranr_"):] for w in hits})
    return text + (f"({','.join(named)[:30]})" if hits else "")


def compose(verdict, logerr, checked, fire, updated, bins, holiday) -> str:
    """The report line in 185 characters: what a clean run is judged on comes first and is never dropped.
    When it is too long these go, in order: RFS time, holiday week, the names after LOGERR, "no restart"."""
    count = logerr.split("(")[0]
    line = ""
    for log, upd, week, tail in ((logerr, updated, holiday, True), (logerr, "", holiday, True),
                                 (logerr, "", "", True), (count, "", "", True), (count, "", "", False)):
        head = f"S0B {verdict} LOGERR={log} chk={checked} {fire} {upd}".rstrip()
        line = "; ".join(x for x in (head, bins, week, "no restart" if tail else "") if x)
        if len(line) <= 185:
            break
    return line


# ------------------------------------------------------------------------------------------ files
def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def load_record(cfg: pathlib.Path) -> dict:
    path = cfg / RECORD_REL
    return json.loads(path.read_text()) if path.exists() else {"files": {}}


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def move_out(cfg: pathlib.Path, rels, label: str) -> int:
    """Move our files into ranr_backup (never delete), and forget them."""
    arch = cfg / "ranr_backup" / f"S0b-{label}-{stamp()}"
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


def prerequisites(cfg: pathlib.Path, ha: HA) -> None:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$",
                                           conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    logic = cfg / "custom_templates/ranr_s0a.jinja"
    if (not logic.is_file() or "macro boot_time" not in logic.read_text()
            or not (cfg / "custom_templates/ranr_s0a_feeds.jinja").is_file()
            or ha.state("input_number.ranr_s0a_boot") is None):
        raise Refused("S0a is not in place")
    if ha.state(FIRE) is None or ha.state(BAN) is None:
        raise Refused("the fire sensors are not there")
    if ha.state(BINS) is None:
        raise Refused("sensor.bins_next_types is not there")


def check_ours(cfg: pathlib.Path, ha: HA, record: dict) -> dict:
    """{rel: text} of what has to be written; refuses anything that is not ours."""
    for f in [*cfg.glob("*.yaml"), *cfg.glob("packages/**/*.yaml")]:
        if f.relative_to(cfg).as_posix() not in OURS and re.search(DEFINES_OUR_NAMES, f.read_text(errors="replace")):
            raise Refused(f"names of this package already used in {f.name}")
    writes = {}
    for rel, name in OURS.items():
        text = (HERE / name).read_bytes()
        dest = cfg / rel
        if dest.exists() and dest.read_bytes() == text:
            continue
        if dest.exists() and record["files"].get(rel) != sha(dest.read_bytes()):
            raise Refused(f"{rel} exists and is not ours")
        writes[rel] = text
    if not record["files"] and any(ha.state(f"sensor.ranr_{s}") not in (None,) and
                                   ha.value(f"sensor.ranr_{s}") != "unavailable" for s in SENSORS):
        raise Refused("a sensor of this package already exists")
    return writes


# ------------------------------------------------------------------------------------------ proof
def readouts(ha: HA) -> dict:
    out = {}
    for name in SENSORS:
        s = ha.state(f"sensor.ranr_{name}") or {"state": None, "attributes": {}}
        out[name] = (s["state"], s["attributes"])
    return out


def wait_for_sensors(ha: HA, seconds: int) -> None:
    end = time.monotonic() + seconds
    while any(ha.value(f"sensor.ranr_{s}") in BAD for s in SENSORS):
        if time.monotonic() > end:
            raise Undo("the new sensors did not appear")
        time.sleep(1)


def wait_for_live(ha: HA, seconds: int) -> None:
    ha.call("homeassistant", "update_entity", {"entity_id": FIRE})
    end = time.monotonic() + seconds
    while True:
        ha.call("automation", "trigger", {"entity_id": "automation.ranr_s0b_stamp", "skip_condition": True})
        time.sleep(3)
        if all(ha.value(f"sensor.ranr_{u}") == "Live" for u in ("feed_fire", "feed_bins")):
            return
        if time.monotonic() > end:
            return


def prove_fire(cfg: pathlib.Path, ha: HA, out: dict) -> str:
    live = out["feed_fire"][0] == "Live"
    rating, ban = ha.state(FIRE), ha.state(BAN)
    want_rating = RATINGS.get(str(rating["state"]).upper(), "no feed") if live else "no feed"
    want_ban = ban["state"] if live and ban["state"] in ("Yes", "No") else "no feed"
    if out["fire_today"][0] != want_rating or out["fire_ban"][0] != want_ban:
        raise Undo("fire readout differs from its source entity")

    attrs = rating["attributes"]
    try:
        code = (cfg / "custom_components/nsw_fire_danger/sensor.py").read_text()
        url = re.search(r"API_URL\s*=\s*\(?\s*[\"']([^\"']+)[\"']", code)
        url = url.group(1) if url else None
        if url is None:
            return "rfs=unread(no-url)"
        req = urllib.request.Request(url, headers={"User-Agent": "HomeAssistant/NSWFireDanger"})
        with opener(url).open(req, timeout=30) as r:
            feed = json.loads(r.read())
        area = next(a for a in feed["fireWeatherAreaRatings"] if str(a["areaId"]) == str(attrs.get("area_id", "4")))
    except urllib.error.HTTPError as e:
        return f"rfs=unread({e.code})"
    except Exception as e:
        return f"rfs=unread({type(e).__name__[:12]})"
    if feed.get("lastUpdatedIso") != attrs.get("last_updated"):
        return "rfs=newer"
    same = (str(area.get("ratingToday")).upper() == str(rating["state"]).upper()
            and str(area.get("tobanToday")) == str(ban["state"]))
    return "rfs=match" if same else "rfs=DIFFERS"


def calendar_days(ha: HA, today: dt.date) -> dict:
    """{date: {type}} from the bins calendar, from today for five weeks."""
    end = today + dt.timedelta(days=36)
    events = ha.get(f"/api/calendars/{CALENDAR}?start={today}T00:00:00Z&end={end}T00:00:00Z")
    days = {}
    for e in events:
        d = dt.date.fromisoformat(str(e["start"].get("date") or e["start"].get("dateTime"))[:10])
        if d >= today:
            days.setdefault(d, set()).add(e["summary"])
    return days


def council_days(cfg: pathlib.Path) -> dict:
    """{date: {type}} from a fresh council read, with the source and settings Home Assistant is configured with.
    Raises on any failure; a message can hold the address, so callers print the type name only."""
    from homeassistant.util.yaml import Secrets, load_yaml

    conf = load_yaml(str(cfg / "configuration.yaml"), Secrets(cfg))
    blocks = [conf, *((conf.get("homeassistant") or {}).get("packages") or {}).values()]
    sources = [s for b in blocks if isinstance(b, dict)
               for s in (b.get("waste_collection_schedule") or {}).get("sources", [])]
    if len(sources) != 1:
        raise LookupError("not one source")
    sys.path.insert(0, str(cfg / "custom_components/waste_collection_schedule"))
    import importlib

    module = importlib.import_module(f"waste_collection_schedule.source.{sources[0]['name']}")
    alias = {c["type"]: c["alias"] for c in sources[0].get("customize", []) if c.get("alias")}
    got = {}

    def fetch():
        try:
            got["list"] = module.Source(**dict(sources[0].get("args") or {})).fetch()
        except BaseException as e:
            got["error"] = e

    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        worker = threading.Thread(target=fetch, daemon=True)
        worker.start()
        worker.join(90)
    if "error" in got:
        raise got["error"]
    if not got.get("list"):
        raise TimeoutError("no answer")
    days = {}
    for c in got["list"]:
        days.setdefault(c.date, set()).add(alias.get(c.type, c.type))
    return days


def colours(types) -> set:
    return {COLOURS.get(t, t) for t in types}


def prove_bins(cfg: pathlib.Path, ha: HA, out: dict, today: dt.date):
    """(report text for the readout and its two checks, the holiday week)."""
    state, attrs = out["bins_next"]
    live = out["feed_bins"][0] == "Live"
    if not live and state != "no feed":
        raise Undo("bins readout shows a value while not Live")
    day = shown = None
    if live and state != "no feed":
        day = dt.date.fromisoformat(str(attrs["date"]))
        stated, _, note = state.partition(" (")
        shown = set(stated.split(" ", 2)[2].split(" + "))
        unsure = day.isoformat() in HOLIDAYS or day.isoformat() > HOLIDAYS_TO
        if unsure != ("check council" in note) or (day.isoformat() in HOLIDAYS and attrs.get("holiday") is not True):
            raise Undo("bins readout and the holiday list differ")

    try:
        cal = calendar_days(ha, today)
    except Exception:
        cal = None
    check_cal = "unread"
    if cal:
        check_cal = "-"
        if day is not None:
            if colours(cal.get(day, ())) != shown or any(today < d < day for d in cal):
                raise Undo("bins readout differs from the bins calendar")
            check_cal = "match"

    council = None
    try:
        council = council_days(cfg)
        check_council = "-"
        if day is not None:
            earlier = any(today < d < day for d in council)
            check_council = "match" if colours(council.get(day, ())) == shown and not earlier else "DIFFERS"
    except Exception as e:
        check_council = f"unread({type(e).__name__[:12]})"

    week, source = (council, "") if council else (cal or {}, "(cal)")
    holiday = ",".join(f"{d:%a}{d.day}{'(hol?)' if d.isoformat() in HOLIDAYS else ''} "
                       + "+".join(c for c in ("red", "yellow", "green") if c in colours(week[d]))
                       for d in sorted(week) if HOLIDAY_WEEK[0] <= d <= HOLIDAY_WEEK[1])
    text = f"BINS={out['feed_bins'][0]}"
    if day is not None:
        mark = "(hol)" if unsure else ""
        text += f" {day:%a}{day:%d/%m}{mark} " + stated.split(" ", 2)[2].replace(" + ", "+")
    return f"{text} cal={check_cal} council={check_council}", f"XMAS={holiday or 'none-listed'}{source}"


# ------------------------------------------------------------------------------------------ install
def install(args, cfg: pathlib.Path, ha: HA) -> str:
    prerequisites(cfg, ha)
    record = load_record(cfg)
    writes = check_ours(cfg, ha, record)
    record.setdefault("installed_at", time.time())
    since = record["installed_at"]
    checked = "OK"
    try:
        if writes:
            before = config_report(cfg, args.hass)
            for rel, data in writes.items():
                (cfg / rel).parent.mkdir(parents=True, exist_ok=True)
                (cfg / rel).write_bytes(data)
                (cfg / rel).chmod(0o644)
            record["files"] = {rel: sha((HERE / name).read_bytes()) for rel, name in OURS.items()}
            (cfg / RECORD_REL).parent.mkdir(parents=True, exist_ok=True)
            (cfg / RECORD_REL).write_text(json.dumps(record))
            after = config_report(cfg, args.hass)
            if before is None:
                checked = "BLIND"
            elif after is None:
                raise Undo("HA config check stopped working")
            elif after - before:
                raise Undo("HA config check: new problem in " + ",".join(sorted({d for _, d, _ in after - before})))
        if writes or any(ha.value(f"sensor.ranr_{s}") in BAD for s in SENSORS):
            ha.reload()
        wait_for_sensors(ha, 60)
        wait_for_live(ha, args.wait)
        today = dt.datetime.now(ZoneInfo(ha.get("/api/config")["time_zone"])).date()
        out = readouts(ha)
        fire_check = prove_fire(cfg, ha, out)
        bins_text, holiday = prove_bins(cfg, ha, out, today)
        logerr = log_errors(ha, since)
    except BaseException as e:
        move_out(cfg, OURS, "undone")
        with contextlib.suppress(Exception):
            ha.reload(removing=True)
        why = str(e) if isinstance(e, Undo) else type(e).__name__[:40]
        return f"S0B UNDONE: {why}; no restart"

    fire_state = out["feed_fire"][0]
    updated = str((ha.state(FIRE) or {}).get("attributes", {}).get("last_updated") or "")
    updated = f"{updated[8:10]}/{updated[5:7]} {updated[11:16]}" if len(updated) >= 16 else "-"
    fire_text = f"FIRE={fire_state}"
    if fire_state == "Live":
        fire_text += f" {out['fire_today'][0]} ban={out['fire_ban'][0]}"
    verdict = "OK" if fire_state == out["feed_bins"][0] == "Live" and logerr == "0" else "CHECK"
    return compose(verdict, logerr, checked, f"{fire_text} {fire_check}", f"upd={updated}", bins_text, holiday)


def rollback(cfg: pathlib.Path, ha) -> str:
    record = load_record(cfg)
    if not record["files"]:
        return "S0B NOTHING TO ROLL BACK"
    moved = move_out(cfg, record["files"], "rolledback")
    reloaded = "no"
    if ha is not None:
        with contextlib.suppress(Exception):
            ha.reload(removing=True)
            reloaded = "yes"
    return f"S0B ROLLED BACK files={moved} reloaded={reloaded}; S0a untouched; no restart"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--hass", default="/opt/havenv312/bin/hass")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--wait", type=int, default=90)
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    try:
        ha = HA(args.url, token) if token else None
        if ha is not None:
            try:
                ha.get("/api/")
            except Exception:
                ha = None
        if args.rollback:
            result = rollback(cfg, ha)
        elif ha is None:
            raise Refused("no local HA token or the HA API did not answer")
        else:
            result = install(args, cfg, ha)
    except Refused as e:
        result, code = f"S0B STOP: {e}; nothing changed", 1
    except Exception as e:                                             # type only: a message could quote a config
        result, code = f"S0B FAILED: {type(e).__name__}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
cat > "$STAGE/ranr_s0b.jinja" <<'RANR_EOF'
{#- RANR Home S0b - Fire and Bins: freshness and readouts. Uses S0a's helpers; changes none of them.
    Four states only, as in S0a: Live / Stale / No feed / Error. Anything that is not Live reads "no feed".
    BOM FALLBACK (Duet, condition H; not in use): set 'rating' to the BOM day-0 sensor, 'ban' to '' and
    'date_attr' to its date attribute, then run homeassistant.reload_custom_templates. The ban then reads
    "no feed", never "No". -#}
{%- set FIRE = {
  'limit': 1440,
  'rating': 'sensor.nsw_fire_danger_greater_sydney_region_rating_today',
  'ban': 'sensor.nsw_fire_danger_greater_sydney_region_total_fire_ban_today',
  'date_attr': 'last_updated',
} -%}
{%- set BINS = {'limit': 1800, 'src': 'sensor.bins_next_types'} -%}
{%- set COLOURS = {'Garbage': 'red', 'Recycling': 'yellow', 'Organic': 'green'} -%}
{%- set RATINGS = {'MODERATE': 'Moderate', 'HIGH': 'High', 'EXTREME': 'Extreme', 'CATASTROPHIC': 'Catastrophic',
                   'NONE': 'No rating', 'NO RATING': 'No rating'} -%}
{#- NSW public holidays, read from nsw.gov.au/about-nsw/public-holidays on 24/12/2026. The schedule source
    ignores holidays, so a bin day on one of these, or past the end of the list, is never stated as firm. -#}
{%- set HOLIDAYS = ['2026-12-25', '2026-12-26', '2026-12-28', '2027-01-01', '2027-01-26', '2027-03-26', '2027-03-27',
  '2027-03-28', '2027-03-29', '2027-04-25', '2027-04-26', '2027-06-14', '2027-10-04', '2027-12-25', '2027-12-26',
  '2027-12-27', '2027-12-28'] -%}
{%- set HOLIDAYS_TO = '2027-12-31' -%}
{%- set FLOOR = 946684800 -%}
{%- set UNUSABLE = ['unavailable', 'unknown', 'none', 'None', ''] -%}

{#- the collection dates the bins sensor lists, soonest first: its attributes named like 2026-12-28 -#}
{% macro bin_dates() -%}
{%- set s = expand(BINS['src']) | first | default(none) -%}
{{- ((s.attributes.keys() | select('match', '^\d{4}-\d\d-\d\d$') | sort | list) if s is not none else []) | to_json -}}
{%- endmacro %}

{#- the next date that is today or later, else the latest one listed, else '' -#}
{% macro bin_day() -%}
{%- set all = bin_dates() | from_json -%}
{%- set ahead = all | select('ge', now().strftime('%Y-%m-%d')) | list -%}
{{- ahead[0] if ahead else (all[-1] if all else '') -}}
{%- endmacro %}

{#- the Sydney day the source's data is for, as 2026-12-23, or '' -#}
{% macro source_day(u) -%}
{%- if u == 'fire' -%}
{%- set d = as_datetime(state_attr(FIRE['rating'], FIRE['date_attr']) | default('', true), none) -%}
{{- as_local(d).strftime('%Y-%m-%d') if d is not none else '' -}}
{%- else -%}
{{- bin_day() -}}
{%- endif -%}
{%- endmacro %}

{#- everything one freshness sensor shows, as JSON -#}
{% macro info(u) -%}
{%- from 'ranr_s0a_feeds.jinja' import STANDIN_LIMIT_MIN -%}
{%- set standin = states('input_text.ranr_s0a_standin') == u -%}
{%- if standin -%}
  {%- set ids = ['sensor.ranr_s0a_standin_feed'] -%}
  {%- set stamp = 'input_number.ranr_s0a_standin_stamp' -%}
  {%- set limit = STANDIN_LIMIT_MIN -%}
{%- else -%}
  {%- set ids = ([FIRE['rating']] + ([FIRE['ban']] if FIRE['ban'] else [])) if u == 'fire' else [BINS['src']] -%}
  {%- set stamp = 'input_number.ranr_s0b_' ~ u -%}
  {%- set limit = FIRE['limit'] if u == 'fire' else BINS['limit'] -%}
{%- endif -%}
{%- set ns = namespace(ok=0) -%}
{%- for e in ids if states(e) not in UNUSABLE -%}{%- set ns.ok = ns.ok + 1 -%}{%- endfor -%}
{%- set ts = states(stamp) | float(0) -%}
{%- set t = now().timestamp() -%}
{#- the date check always reads the real source, also while a stand-in replaces its reports -#}
{%- set day = source_day(u) -%}
{%- set today = now().strftime('%Y-%m-%d') -%}
{%- set since = '' -%}
{%- if states(stamp) in ['unavailable', 'unknown'] -%}{%- set state = 'Error' -%}
{%- elif FLOOR <= ts <= t + 300 and t - ts > limit * 60 -%}
  {%- set state = 'Stale' -%}{%- set since = (ts + limit * 60) | timestamp_custom('%d/%m %H:%M', true) -%}
{%- elif ns.ok != ids | count -%}{%- set state = 'No feed' -%}
{%- elif ts < FLOOR -%}{%- set state = 'No feed' -%}
{%- elif ts > t + 300 -%}{%- set state = 'Error' -%}
{%- elif not day -%}{%- set state = 'No feed' -%}
{%- elif day < today -%}
  {%- set state = 'Stale' -%}{%- set since = (as_datetime(day) + timedelta(days=1)).strftime('%d/%m %H:%M') -%}
{%- elif u == 'fire' and day > today -%}{%- set state = 'Error' -%}
{%- else -%}{%- set state = 'Live' -%}
{%- endif -%}
{{- {'state': state,
     'last_report': (ts | timestamp_custom('%d/%m %H:%M', true)) if ts >= FLOOR else 'never',
     'stale_since': since,
     'limit_min': limit,
     'standin': standin,
     'source': ids | join(', '),
     'source_date': day} | to_json -}}
{%- endmacro %}

{#- ------------------------------------------------------------------------------------------- readouts -#}
{% macro fire_today() -%}
{%- if (info('fire') | from_json)['state'] == 'Live' -%}
{{- RATINGS.get(states(FIRE['rating']) | upper, 'no feed') -}}
{%- else -%}no feed{%- endif -%}
{%- endmacro %}

{% macro fire_as_of() -%}
{%- set d = as_datetime(state_attr(FIRE['rating'], FIRE['date_attr']) | default('', true), none) -%}
{{- as_local(d).strftime('%d/%m %H:%M') if d is not none else '' -}}
{%- endmacro %}

{#- "No" is only ever said by the integration itself, fresh. Every other case is "no feed". -#}
{% macro fire_ban() -%}
{%- set v = states(FIRE['ban']) if FIRE['ban'] else '' -%}
{%- if (info('fire') | from_json)['state'] == 'Live' and FIRE['rating'].startswith('sensor.nsw_fire_danger_')
      and v in ['Yes', 'No'] -%}
{{- v -}}
{%- else -%}no feed{%- endif -%}
{%- endmacro %}

{#- what to add after a date that may not be the real collection day -#}
{% macro holiday_note(d) -%}
{%- if d in HOLIDAYS %} (public holiday, check council)
{%- elif d > HOLIDAYS_TO %} (holidays not listed, check council)
{%- endif -%}
{%- endmacro %}

{#- {state, date, days, tonight, holiday, following} -#}
{% macro bins_next() -%}
{%- set out = {'state': 'no feed', 'date': '', 'days': '', 'tonight': false, 'holiday': '', 'following': ''} -%}
{%- if (info('bins') | from_json)['state'] == 'Live' -%}
  {%- set today = now().strftime('%Y-%m-%d') -%}
  {%- set ns = namespace(l=[]) -%}
  {%- for d in (bin_dates() | from_json) | select('ge', today) -%}
    {%- set kinds = (state_attr(BINS['src'], d) | string).split(', ') -%}
    {%- set c = namespace(l=[]) -%}
    {%- for k in COLOURS if k in kinds -%}{%- set c.l = c.l + [COLOURS[k]] -%}{%- endfor -%}
    {%- for k in kinds if k not in COLOURS -%}{%- set c.l = c.l + [k] -%}{%- endfor -%}
    {%- set ns.l = ns.l + [[d, as_datetime(d).strftime('%a %d/%m') ~ ' ' ~ c.l | join(' + ') ~ holiday_note(d)]] -%}
  {%- endfor -%}
  {%- if ns.l -%}
    {%- set days = (as_datetime(ns.l[0][0]).date() - now().date()).days -%}
    {%- set first = ns.l[0][0] -%}
    {%- set out = {'state': ns.l[0][1], 'date': first, 'days': days,
                   'tonight': days == 1 and not holiday_note(first),
                   'holiday': (first in HOLIDAYS) if first <= HOLIDAYS_TO else '',
                   'following': ns.l[1:3] | map('last') | join('; ')} -%}
  {%- endif -%}
{%- endif -%}
{{- out | to_json -}}
{%- endmacro %}

{#- --------------------------------------------------------------------------------------------- stamps -#}
{#- Fire: the integration writes its sensors on every 30-minute refresh, so last_reported is a heartbeat.
    BOOT GUARD: nothing before the saved HA start time + S0a's grace counts, as a restart re-creates restored
    entities. The saved value is used, not the helper's last_reported: this package reloads input_number, and
    that write must not look like a restart. Returns the new stamp, or 0. -#}
{% macro fire_due() -%}
{%- from 'ranr_s0a_feeds.jinja' import BOOT_GRACE_S -%}
{%- set boot = states('input_number.ranr_s0a_boot') | float(0) -%}
{%- set s = expand(FIRE['rating']) | first | default(none) -%}
{%- set out = 0 -%}
{%- if boot >= FLOOR and s is not none and s.state not in UNUSABLE -%}
  {%- set lr = s.last_reported.timestamp() | int(0) -%}
  {%- if lr > boot + BOOT_GRACE_S and lr > states('input_number.ranr_s0b_fire') | float(0) -%}
    {%- set out = lr -%}
  {%- endif -%}
{%- endif -%}
{{- out -}}
{%- endmacro %}

{#- Bins: the add-on keeps its old list when a council fetch fails, and only a successful fetch moves its
    "Last update" text. A change of that text is the report. The text is the HA process clock, which is UTC on
    this phone; it is used only the first time, when there is nothing to compare with. -#}
{% macro bins_due() -%}
{%- set s = expand(BINS['src']) | first | default(none) -%}
{%- set attr = (s.attributes.get('attribution') or '') if s is not none and s.state not in ['unavailable'] else '' -%}
{%- set out = {'seen': '', 't': 0} -%}
{%- if attr.startswith('Last update: ') -%}
  {%- set rest = attr[13:] -%}
  {%- set seen = states('input_text.ranr_s0b_bins_seen') -%}
  {#- no stored time = nothing to compare with, whatever text was restored -#}
  {%- set first = seen in UNUSABLE or states('input_number.ranr_s0b_bins') | float(0) < FLOOR -%}
  {%- if rest and (first or rest != seen) -%}
    {%- set t = now().timestamp() | int -%}
    {%- if first -%}
      {%- set d = strptime(rest ~ ' +0000', '%m/%d/%y %H:%M:%S %z', none) -%}
      {%- set t = [t, as_timestamp(d) | int] | min if d is not none else 0 -%}
    {%- endif -%}
    {%- set out = {'seen': rest, 't': t} -%}
  {%- endif -%}
{%- endif -%}
{{- out | to_json -}}
{%- endmacro %}
RANR_EOF
cat > "$STAGE/ranr_s0b.yaml" <<'RANR_EOF'
# RANR Home - S0b package (marker: ranr-s0b): Fire and Bins. Logic: custom_templates/ranr_s0b.jinja
# Freshness: sensor.ranr_feed_fire, sensor.ranr_feed_bins (Live / Stale / No feed / Error).
# Readouts:  sensor.ranr_fire_today, sensor.ranr_fire_ban, sensor.ranr_bins_next ("no feed" unless Live).
# Needs the S0a package (start time, stand-in and boot grace are shared with it).
input_number:
  ranr_s0b_fire: {name: 'RANR S0b fire last report', min: 0, max: 4102444800, step: 1, mode: box}
  ranr_s0b_bins: {name: 'RANR S0b bins last report', min: 0, max: 4102444800, step: 1, mode: box}

input_text:
  ranr_s0b_bins_seen: {name: 'RANR S0b bins update last seen', max: 100}

automation:
  - id: ranr_s0b_stamp
    alias: "RANR S0b stamp"
    mode: single
    max_exceeded: silent
    triggers:
      - trigger: time_pattern
        minutes: "/1"
    actions:
      - variables:
          fire: "{% from 'ranr_s0b.jinja' import fire_due %}{{ fire_due() | int(0) }}"
      - if: "{{ fire | int(0) > 0 }}"
        then:
          - action: input_number.set_value
            target: {entity_id: input_number.ranr_s0b_fire}
            data: {value: "{{ fire }}"}
      - variables:
          bins: "{% from 'ranr_s0b.jinja' import bins_due %}{{ bins_due() | from_json }}"
      - if: "{{ bins.seen != '' }}"
        then:
          - action: input_text.set_value
            target: {entity_id: input_text.ranr_s0b_bins_seen}
            data: {value: "{{ bins.seen }}"}
          - if: "{{ bins.t | int(0) > 0 }}"
            then:
              - action: input_number.set_value
                target: {entity_id: input_number.ranr_s0b_bins}
                data: {value: "{{ bins.t }}"}

template:
  - sensor:
      - name: RANR feed fire
        unique_id: ranr_s0b_feed_fire
        icon: mdi:timer-sand
        state: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).state }}"
        attributes:
          last_report: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).last_report }}"
          stale_since: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).stale_since }}"
          limit_min: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).limit_min }}"
          standin: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).standin }}"
          source: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).source }}"
          source_date: "{% from 'ranr_s0b.jinja' import info %}{{ (info('fire') | from_json).source_date }}"

      - name: RANR feed bins
        unique_id: ranr_s0b_feed_bins
        icon: mdi:timer-sand
        state: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).state }}"
        attributes:
          last_report: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).last_report }}"
          stale_since: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).stale_since }}"
          limit_min: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).limit_min }}"
          standin: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).standin }}"
          source: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).source }}"
          source_date: "{% from 'ranr_s0b.jinja' import info %}{{ (info('bins') | from_json).source_date }}"

      - name: RANR fire today
        unique_id: ranr_s0b_fire_today
        icon: mdi:fire
        state: "{% from 'ranr_s0b.jinja' import fire_today %}{{ fire_today() }}"
        attributes:
          as_of: "{% from 'ranr_s0b.jinja' import fire_as_of %}{{ fire_as_of() }}"

      - name: RANR fire ban
        unique_id: ranr_s0b_fire_ban
        icon: mdi:campfire
        state: "{% from 'ranr_s0b.jinja' import fire_ban %}{{ fire_ban() }}"

      - name: RANR bins next
        unique_id: ranr_s0b_bins_next
        icon: mdi:trash-can
        state: "{% from 'ranr_s0b.jinja' import bins_next %}{{ (bins_next() | from_json).state }}"
        attributes:
          date: "{% from 'ranr_s0b.jinja' import bins_next %}{{ (bins_next() | from_json).date }}"
          days: "{% from 'ranr_s0b.jinja' import bins_next %}{{ (bins_next() | from_json).days }}"
          tonight: "{% from 'ranr_s0b.jinja' import bins_next %}{{ (bins_next() | from_json).tonight }}"
          holiday: "{% from 'ranr_s0b.jinja' import bins_next %}{{ (bins_next() | from_json).holiday }}"
          following: "{% from 'ranr_s0b.jinja' import bins_next %}{{ (bins_next() | from_json).following }}"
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
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: S0B FAILED: no result line; check work/040-s0b.out" ;;
esac
puller_report "040-s0b" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 040 done"
