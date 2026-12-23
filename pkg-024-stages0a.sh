#!/data/data/com.termux/files/usr/bin/bash
# Package 024 - S0a freshness machinery (20 units). Home Assistant only. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0028-s0a-build(.md). Built by build.py.
# It places 3 HA files and reports. Zigbee2MQTT is not changed (two settings are read). NO restart of
# anything: report first; the main chat restarts HA. Personal entity ids are matched on the phone by
# fingerprint and are not written here.
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-024-stages0a.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-s0a"
STAGE="$ROOTFS$GUEST_STAGE"
if ! mkdir -p "$STAGE"; then
  puller_report "024-stages0a" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/install.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""RANR Home S0a installer. Runs inside the Debian proot (HA's own Python, which has PyYAML).

  install.py --config DIR --z2m FILE [--hass BIN | --no-hass]     install
  install.py ... --rollback                                       archive our files

Home Assistant only: Zigbee2MQTT is read (two settings), never written. It never restarts anything, never
deletes, never overwrites a file it did not place, never prints the contents of a config file. The last line is always `RESULT: ...` (the report helper keeps 185 characters).
"""
import argparse, datetime, hashlib, json, os, pathlib, re, shutil, subprocess, sys

import yaml

HERE = pathlib.Path(__file__).resolve().parent
FEEDS_REL = "custom_templates/ranr_s0a_feeds.jinja"       # operator-owned after the first install
PKG_REL = "packages/ranr_s0a.yaml"
LOGIC_REL = "custom_templates/ranr_s0a.jinja"
# a helper key or an id/unique_id of ours DEFINED elsewhere; merely reading our entities is fine
DEFINES_OUR_NAMES = r"(?m)^\s*ranr_s0a_\w+\s*:|\b(unique_)?id:\s*['\"]?ranr_s0a_"


def units() -> dict:
    packed = HERE / "units.json"
    if packed.exists():
        return json.loads(packed.read_text())
    import units as source_map
    return source_map.public()


# ------------------------------------------------------------------------------------------ rendering
def resolve(entity_ids) -> dict:
    """{placeholder: entity_id} for every id on this phone whose fingerprint the config asks for."""
    wanted = set(re.findall(r"__FP_[0-9a-f]{24}__", json.dumps(units())))
    out = {}
    for eid in entity_ids:
        fp = "__FP_" + hashlib.sha256(eid.encode()).hexdigest()[:24] + "__"
        if fp in wanted:
            out[fp] = eid
    return out


def resolved_units(found: dict) -> dict:
    out = {}
    for name, cfg in units().items():
        cfg = dict(cfg)
        for key in ("src", "skip"):
            if key in cfg:
                cfg[key] = [found.get(i, i) for i in cfg[key] if not i.startswith("__FP_") or i in found]
        out[name] = cfg
    return out


def render_feeds(found: dict, base_topic: str) -> str:
    lines = [
        "{#- RANR S0a CONFIG. One line per unit; limit = minutes. After an edit, run the action",
        "    homeassistant.reload_custom_templates (no restart). Re-running the installer keeps your edits.",
        "    zigbee units: name = the Zigbee2MQTT friendly name, src = the matching temperature entity. -#}",
        "{% set STANDIN_LIMIT_MIN = 2 %}",
        "{% set BOOT_GRACE_S = 300 %}",
        "{% set FEEDS = {",
    ]
    lines += [f"  '{name}': {cfg!r}," for name, cfg in resolved_units(found).items()]
    lines += ["} %}", ""]
    return "\n".join(lines)


def render_package(base_topic: str) -> str:
    names = list(units())
    helper = lambda key, label: f"  {key}: {{name: '{label}', min: 0, max: 4102444800, step: 1, mode: box}}"
    stamps = "\n".join(helper(f"ranr_s0a_{n}", f"RANR S0a {n} last report") for n in names)
    sensors = []
    for n in names:
        get = lambda field: f"\"{{{{ feeds.{n}.{field} }}}}\""
        attrs = "".join(f"\n          {a}: {get(a)}" for a in ("last_report", "stale_since", "limit_min", "standin", "source"))
        sensors.append(f"      - name: RANR feed {n}\n        unique_id: ranr_s0a_{n}\n        icon: mdi:timer-sand\n        state: {get('state')}\n        attributes:{attrs}")
    repeat = """    conditions:
      - condition: template
        value_template: "{{ due | count > 0 }}"
    actions:
      - repeat:
          for_each: "{{ due }}"
          sequence:
            - action: input_number.set_value
              target: {entity_id: "{{ repeat.item.e }}"}
              data: {value: "{{ repeat.item.t }}"}"""
    return f"""# RANR Home - S0a freshness package (marker: ranr-s0a). Settings: custom_templates/{FEEDS_REL.split('/')[-1]}
# Status sensors: sensor.ranr_feed_<unit>. Stamps: input_number.ranr_s0a_<unit> (epoch seconds, 0 = never).
recorder:
  exclude:
    entity_globs:
      - input_number.ranr_s0a_*

input_number:
{helper('ranr_s0a_boot', 'RANR S0a last HA start')}
{stamps}
{helper('ranr_s0a_standin_stamp', 'RANR S0a stand-in last report')}
  ranr_s0a_standin_value: {{name: 'RANR S0a stand-in value', min: 0, max: 100, step: 1}}

input_boolean:
  ranr_s0a_standin_available: {{name: RANR S0a stand-in available}}

input_text:
  ranr_s0a_standin: {{name: 'RANR S0a stand-in replaces unit', max: 40}}

script:
  ranr_s0a_standin_report:
    alias: "S0a stand-in: report"
    sequence:
      - action: input_number.set_value
        target: {{entity_id: input_number.ranr_s0a_standin_value}}
        data: {{value: "{{{{ states('input_number.ranr_s0a_standin_value') | float(0) }}}}"}}

automation:
  - id: ranr_s0a_boot
    alias: "RANR S0a: record the HA start time"
    triggers:
      - trigger: homeassistant
        event: start
    actions:
      - action: input_number.set_value
        target: {{entity_id: input_number.ranr_s0a_boot}}
        data: {{value: "{{{{ now().timestamp() | int }}}}"}}

  - id: ranr_s0a_stamp
    alias: "RANR S0a: store new reports"
    mode: single
    max_exceeded: silent
    triggers:
      - trigger: time_pattern
        minutes: "/1"
    variables:
      due: "{{% from 'ranr_s0a.jinja' import due %}}{{{{ due() }}}}"
{repeat}

  - id: ranr_s0a_zigbee
    alias: "RANR S0a: store Zigbee last_seen"
    mode: queued
    max: 50
    max_exceeded: silent
    triggers:
      - trigger: mqtt
        topic: "{base_topic}/+"
    variables:
      due: "{{% from 'ranr_s0a.jinja' import zigbee_due %}}{{{{ zigbee_due(trigger.topic, trigger.payload_json | default(none)) }}}}"
{repeat}

template:
  - sensor:
      - name: RANR S0a standin feed
        unique_id: ranr_s0a_standin_feed
        state: "{{{{ states('input_number.ranr_s0a_standin_value') }}}}"
        availability: "{{{{ is_state('input_boolean.ranr_s0a_standin_available', 'on') }}}}"

  - triggers:
      - trigger: time_pattern
        minutes: "/1"
      - trigger: homeassistant
        event: start
      - trigger: state
        entity_id: input_text.ranr_s0a_standin
    variables:
      feeds: "{{% from 'ranr_s0a.jinja' import info_all %}}{{{{ info_all() | from_json }}}}"
    sensor:
""" + "\n".join(sensors) + "\n"


def has_source(cfg: dict, registry: list) -> bool:
    ids = [e["entity_id"] for e in registry]
    if "src" in cfg:
        return any(i in ids for i in cfg["src"])
    found = [e for e in registry if e["entity_id"].startswith(cfg["domain"] + ".")
             and (not cfg.get("match") or re.search(cfg["match"], e["entity_id"]))
             and (not cfg.get("device_class") or cfg["device_class"] in (e.get("device_class"), e.get("original_device_class")))
             and e["entity_id"] not in cfg.get("skip", [])]
    return len(found) == 1 if cfg.get("match") else bool(found)


# ------------------------------------------------------------------------------------------ Zigbee2MQTT, read only
def read_z2m(path: pathlib.Path):
    """(base_topic, last_seen on|OFF|unknown). Only these two settings are read; the file is never written."""
    try:
        data = yaml.safe_load(path.read_text())
        topic = (data.get("mqtt") or {}).get("base_topic") or "zigbee2mqtt"
        seen = (data.get("advanced") or {}).get("last_seen")
        return topic, "OFF" if seen in (None, "disable") else "on"
    except (OSError, yaml.YAMLError, AttributeError, TypeError):      # never echo its contents
        return "zigbee2mqtt", "unknown"


# ------------------------------------------------------------------------------------------ install
def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class Refused(Exception):
    pass


def config_report(cfg: pathlib.Path, hass: str):
    """(died, lines) from HA's own config check. Every output line counts: many HA errors never say "error"."""
    r = subprocess.run([hass, "--script", "check_config", "-c", str(cfg)], capture_output=True, text=True, timeout=900)
    plain = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + r.stderr)
    lines = {re.sub(r"^\d{4}-\d\d-\d\d [0-9:.]+ ", "", l.strip()) for l in plain.splitlines() if l.strip()}
    return "Fatal error while loading config" in plain or "Traceback (most recent" in plain, lines


def install(args, cfg: pathlib.Path) -> str:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$", conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    try:
        registry = [e for e in json.loads((cfg / ".storage/core.entity_registry").read_text())["data"]["entities"] if not e.get("disabled_by")]
    except (OSError, ValueError, KeyError):
        raise Refused("cannot read the entity registry")
    found = resolve(e["entity_id"] for e in registry)
    base_topic, last_seen = read_z2m(pathlib.Path(args.z2m))

    backup_root = cfg / "ranr_backup"
    record_path = backup_root / "S0a.installed.json"
    record = json.loads(record_path.read_text()) if record_path.exists() else {"files": {}}
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    bk = backup_root / f"S0a-{stamp}"

    content = {
        PKG_REL: render_package(base_topic),
        LOGIC_REL: (HERE / "ranr_s0a.jinja").read_text(),
        FEEDS_REL: render_feeds(found, base_topic),
    }
    for f in [*cfg.glob("*.yaml"), *cfg.glob("packages/**/*.yaml")]:
        if f.relative_to(cfg).as_posix() != PKG_REL and re.search(DEFINES_OUR_NAMES, f.read_text(errors="replace")):
            raise Refused(f"names of this package already used in {f.name}")
    plan = {}
    for rel, text in content.items():
        dest = cfg / rel
        if not dest.exists():
            plan[rel] = "new"
        elif dest.read_bytes() == text.encode():
            continue
        elif rel == FEEDS_REL and rel in record["files"]:
            continue                                                  # operator-edited limits stay
        elif record["files"].get(rel) == sha(dest.read_bytes()):
            plan[rel] = "update"
        else:
            raise Refused(f"{rel} exists and is not ours")

    hass = None if args.no_hass else (args.hass or shutil.which("hass") or "/opt/havenv312/bin/hass")
    if hass and not shutil.which(hass):
        hass = None
    died, before = config_report(cfg, hass) if hass else (False, set())

    def undo():
        for rel, how in plan.items():
            dest = cfg / rel
            if how == "update":
                shutil.copy2(bk / "orig" / rel, dest)
            elif dest.exists():
                (bk / "failed" / rel).parent.mkdir(parents=True, exist_ok=True)
                os.replace(dest, bk / "failed" / rel)

    bk.mkdir(parents=True, exist_ok=True)
    try:
        for rel, how in plan.items():
            dest = cfg / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            if how == "update":
                (bk / "orig" / rel).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(dest, bk / "orig" / rel)
            dest.write_text(content[rel])
            dest.chmod(0o644)
        if hass:
            died_after, after = config_report(cfg, hass)
            new = after - before
            if new:
                print("\n".join(sorted(new)[:3])[:400])
                raise Refused("HA config check shows new errors; undone")
    except BaseException:
        undo()
        raise
    for rel, how in plan.items():
        record["files"][rel] = sha(content[rel].encode())
    record_path.write_text(json.dumps(record))

    z2m_note = f"Z2M untouched, last_seen {last_seen}"

    shipped = resolved_units(found)
    wired = [n for n, c in shipped.items() if has_source(c, registry)]
    report = [f"wired ({len(wired)}): {', '.join(wired)}", f"no source yet: {', '.join(n for n in shipped if n not in wired)}", z2m_note]
    (backup_root / "S0a.report.txt").write_text("\n".join(report) + "\n")
    print("\n".join(report))
    check = "SKIPPED" if not hass else "BLIND" if died or died_after else "OK"
    return f"S0a INSTALLED wired {len(wired)}/{len(shipped)} chk={check}; {z2m_note}; OWED: restart HA"


def rollback(args, cfg: pathlib.Path) -> str:
    backup_root = cfg / "ranr_backup"
    record_path = backup_root / "S0a.installed.json"
    if not record_path.exists():
        return "S0a NOTHING TO ROLL BACK"
    record = json.loads(record_path.read_text())
    arch = backup_root / f"S0a-rolledback-{datetime.datetime.now(datetime.timezone.utc):%Y%m%dT%H%M%SZ}"
    arch.mkdir(parents=True)
    moved = 0
    for rel in record["files"]:
        if (cfg / rel).exists():
            (arch / rel).parent.mkdir(parents=True, exist_ok=True)
            os.replace(cfg / rel, arch / rel)
            moved += 1
    os.replace(record_path, arch / record_path.name)
    return f"S0a ROLLED BACK archived={moved}; Z2M untouched; OWED: restart HA"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/config")
    ap.add_argument("--z2m", default="/opt/z2m/data/configuration.yaml")
    ap.add_argument("--hass")
    ap.add_argument("--no-hass", action="store_true")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    try:
        result, code = (rollback if args.rollback else install)(args, pathlib.Path(args.config)), 0
    except Refused as e:
        result, code = f"S0a REFUSED: {e}", 1
    except Exception as e:                                             # type only: a message could quote a config
        result, code = f"S0a FAILED: {type(e).__name__}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
cat > "$STAGE/ranr_s0a.jinja" <<'RANR_EOF'
{#- RANR Home S0a - freshness logic. Settings live in ranr_s0a_feeds.jinja, not here.
    Four states only: Live / Stale / No feed / Error. No feed = no source, unavailable, or never reported.
    Error = the mechanism cannot be trusted (no config, no boot stamp, no limit, or a time in the future).
    2000-01-01 (946684800) is the floor below which a stored time means "never". -#}

{#- when this run of HA started, for the guard. 0 = never saved.
    The later of the saved start time and the helper's own last_reported: HA writes every restored entity anew
    at each start, so one failed save at boot cannot leave an old start time in force (dead feed read Live).
    A later write of the helper only restarts the 5-minute wait, which errs towards Stale. -#}
{% macro boot_time() -%}
{%- set saved = states('input_number.ranr_s0a_boot') | float(0) -%}
{%- set helper = states.input_number.ranr_s0a_boot -%}
{{- [saved, helper.last_reported.timestamp()] | max if saved >= 946684800 and helper is not none else 0 -}}
{%- endmacro %}

{#- the entity ids behind one unit, as JSON -#}
{% macro sources(cfg) -%}
{%- if cfg.get('src') is not none -%}
{{- cfg['src'] | to_json -}}
{%- else -%}
{%- set ns = namespace(l=[]) -%}
{%- for s in states[cfg['domain']] -%}
{%- if (cfg.get('match') is none or s.entity_id is search(cfg['match']))
      and (cfg.get('device_class') is none or s.attributes.get('device_class') == cfg['device_class'])
      and s.entity_id not in cfg.get('skip', []) -%}
{%- set ns.l = ns.l + [s.entity_id] -%}
{%- endif -%}
{%- endfor -%}
{{- ([] if cfg.get('match') is not none and ns.l | count != 1 else ns.l) | to_json -}}
{%- endif -%}
{%- endmacro %}

{#- everything one status sensor shows, as JSON -#}
{% macro info(u) -%}
{%- from 'ranr_s0a_feeds.jinja' import FEEDS, STANDIN_LIMIT_MIN -%}
{%- set cfg = FEEDS.get(u) -%}
{%- set standin = states('input_text.ranr_s0a_standin') == u -%}
{%- set kind = 'report' if standin else (cfg['kind'] if cfg else '') -%}
{%- set limit = STANDIN_LIMIT_MIN if standin else (cfg.get('limit') if cfg else none) -%}
{%- set ids = ['sensor.ranr_s0a_standin_feed'] if standin else ((sources(cfg) | from_json) if cfg else []) -%}
{%- set stamp = 'input_number.ranr_s0a_standin_stamp' if standin else 'input_number.ranr_s0a_' ~ u -%}
{%- set ns = namespace(avail=[]) -%}
{%- for e in ids if states(e) not in ['unavailable', 'unknown', 'none', ''] -%}{%- set ns.avail = ns.avail + [e] -%}{%- endfor -%}
{%- set ts = 0 -%}
{%- if kind in ['report', 'zigbee'] -%}
{%- set ts = states(stamp) | float(0) -%}
{%- elif kind in ['value', 'today'] and ns.avail -%}
{%- set e = ns.avail[0] -%}
{%- set ts = (state_attr(e, 'timestamp') if e.startswith('input_datetime.') else as_timestamp(states(e), 0)) | float(0) -%}
{%- endif -%}
{%- set boot = boot_time() | float(0) -%}
{%- set t = now().timestamp() -%}
{%- if cfg is none -%}{%- set state = 'Error' -%}
{%- elif kind in ['report', 'zigbee'] and (boot < 946684800 or limit is none or states(stamp) in ['unavailable', 'unknown']) -%}{%- set state = 'Error' -%}
{#- a dead sensor is marked unavailable by Zigbee2MQTT: once past its limit that is Stale, not "no feed" -#}
{%- elif kind in ['report', 'zigbee'] and ids and 946684800 <= ts <= t + 300 and t - ts > limit * 60 -%}{%- set state = 'Stale' -%}
{%- elif not ns.avail or (kind == 'link' and ns.avail | count != ids | count) -%}{%- set state = 'No feed' -%}
{%- elif kind == 'link' -%}{%- set state = 'Live' -%}
{%- elif ts < 946684800 -%}{%- set state = 'No feed' -%}
{%- elif kind == 'today' -%}{%- set state = 'Stale' if ts | timestamp_custom('%Y-%m-%d', true) < now().strftime('%Y-%m-%d') else 'Live' -%}
{%- elif limit is none or ts > t + 300 -%}{%- set state = 'Error' -%}
{%- elif t - ts > limit * 60 -%}{%- set state = 'Stale' -%}
{%- else -%}{%- set state = 'Live' -%}
{%- endif -%}
{%- set since = '' -%}
{%- if state == 'Stale' and kind == 'today' -%}
{#- it went stale at the midnight that ended the value's own day -#}
{%- set day = (ts | timestamp_local | as_datetime).replace(hour=0, minute=0, second=0, microsecond=0) -%}
{%- set since = (day + timedelta(days=1)).strftime('%d/%m %H:%M') -%}
{%- elif state == 'Stale' -%}{%- set since = (ts + limit * 60) | timestamp_custom('%d/%m %H:%M', true) -%}
{%- endif -%}
{{- {'state': state,
     'last_report': (ts | timestamp_custom('%d/%m %H:%M', true)) if ts >= 946684800 else ('' if kind == 'link' else 'never'),
     'stale_since': since,
     'limit_min': limit if limit is not none else '',
     'standin': standin,
     'source': ids | join(', ') if ids | count <= 3 else ids | count ~ ' entities'} | to_json -}}
{%- endmacro %}

{#- all units at once, as JSON {unit: info}: the status sensors render this once per trigger -#}
{% macro info_all() -%}
{%- from 'ranr_s0a_feeds.jinja' import FEEDS -%}
{%- set ns = namespace(out={}) -%}
{%- for u in FEEDS -%}
{%- set ns.out = dict(ns.out, **{u: info(u) | from_json}) -%}
{%- endfor -%}
{{- ns.out | to_json -}}
{%- endmacro %}

{#- report-kind stamps that are due, as JSON [{e: helper, t: time}]. Once a minute.
    BOOT GUARD: at start-up HA re-creates restored entities (and Zigbee2MQTT re-sends cached values
    ~30 s later), which would make a dead feed look fresh; nothing before boot + BOOT_GRACE_S counts. -#}
{% macro due() -%}
{%- from 'ranr_s0a_feeds.jinja' import FEEDS, BOOT_GRACE_S -%}
{%- set boot = boot_time() | float(0) -%}
{%- set ns = namespace(out=[], best=0) -%}
{%- if boot >= 946684800 -%}
{%- set floor = boot + BOOT_GRACE_S -%}
{%- set jobs = namespace(l=[]) -%}
{%- for u, cfg in FEEDS.items() if cfg['kind'] == 'report' -%}
{%- set jobs.l = jobs.l + [[u, sources(cfg) | from_json]] -%}
{%- endfor -%}
{%- if is_state('input_boolean.ranr_s0a_standin_available', 'on') -%}
{%- set jobs.l = jobs.l + [['standin_stamp', ['input_number.ranr_s0a_standin_value']]] -%}
{%- endif -%}
{%- for u, ids in jobs.l -%}
{%- set ns.best = 0 -%}
{%- for e in ids -%}
{%- set s = expand(e) | first | default(none) -%}
{%- if s is not none and s.state not in ['unavailable', 'unknown', 'none', ''] -%}
{%- set lr = s.last_reported.timestamp() | int(0) -%}
{%- if lr > floor and lr > ns.best -%}{%- set ns.best = lr -%}{%- endif -%}
{%- endif -%}
{%- endfor -%}
{%- if ns.best > states('input_number.ranr_s0a_' ~ u) | float(0) -%}
{%- set ns.out = ns.out + [{'e': 'input_number.ranr_s0a_' ~ u, 't': ns.best}] -%}
{%- endif -%}
{%- endfor -%}
{%- endif -%}
{{- ns.out | to_json -}}
{%- endmacro %}

{#- zigbee-kind stamps due for one Zigbee2MQTT message. Only the device's own last_seen counts, so a cached
    or retained re-send cannot refresh a dead sensor. No last_seen: no stamp (the unit reads No feed). -#}
{% macro zigbee_due(topic, payload) -%}
{%- from 'ranr_s0a_feeds.jinja' import FEEDS -%}
{%- set name = topic.split('/', 1)[-1] -%}
{%- set t = now().timestamp() -%}
{%- set ns = namespace(out=[]) -%}
{%- for u, cfg in FEEDS.items() if cfg['kind'] == 'zigbee' and cfg.get('name') == name and payload is mapping -%}
{%- set seen = payload.get('last_seen') -%}
{%- if seen is number -%}{%- set ts = seen / 1000 if seen > 1000000000000 else seen -%}
{%- elif seen -%}{%- set ts = as_timestamp(seen, 0) -%}
{%- else -%}{%- set ts = 0 -%}
{%- endif -%}
{%- if 946684800 <= ts <= t + 300 and ts >= (states('input_number.ranr_s0a_' ~ u) | float(0)) + 30 -%}
{%- set ns.out = ns.out + [{'e': 'input_number.ranr_s0a_' ~ u, 't': ts | int}] -%}
{%- endif -%}
{%- endfor -%}
{{- ns.out | to_json -}}
{%- endmacro %}
RANR_EOF
cat > "$STAGE/units.json" <<'RANR_EOF'
{
 "weather": {
  "kind": "report",
  "limit": 60,
  "src": [
   "__FP_582c429786a911299bd74ea7__"
  ]
 },
 "temp_living": {
  "kind": "zigbee",
  "limit": 120,
  "name": "Living area temperature",
  "src": [
   "sensor.living_area_temperature_temperature"
  ]
 },
 "temp_bedroom": {
  "kind": "zigbee",
  "limit": 120,
  "name": "Bedroom temperature",
  "src": [
   "sensor.bedroom_temperature_temperature"
  ]
 },
 "temp_kitchen": {
  "kind": "zigbee",
  "limit": 120,
  "name": "",
  "src": []
 },
 "temp_hallway": {
  "kind": "zigbee",
  "limit": 120,
  "name": "",
  "src": []
 },
 "temp_bathroom": {
  "kind": "zigbee",
  "limit": 120,
  "name": "",
  "src": []
 },
 "temp_deck": {
  "kind": "zigbee",
  "limit": 120,
  "name": "",
  "src": []
 },
 "daily_times": {
  "kind": "today",
  "src": [
   "__FP_74d2c1812bc5bf1a5baa62dd__"
  ]
 },
 "presence": {
  "kind": "report",
  "limit": 360,
  "src": [
   "__FP_cd947e948b76d25ebdf94744__"
  ]
 },
 "phone_battery": {
  "kind": "report",
  "limit": 120,
  "src": [
   "__FP_959b66448c8910eb956cf730__",
   "__FP_0b384aaf00b42dee91a97bd7__",
   "__FP_d7fe43698cd62fce9e5a2b2d__"
  ]
 },
 "cal_own": {
  "kind": "link",
  "src": []
 },
 "cal_family": {
  "kind": "link",
  "domain": "calendar",
  "match": "family"
 },
 "cal_routines": {
  "kind": "link",
  "domain": "calendar",
  "match": "routine"
 },
 "cal_girls": {
  "kind": "link",
  "domain": "calendar",
  "match": "girls"
 },
 "meals": {
  "kind": "value",
  "limit": 1440,
  "src": [
   "input_datetime.lifeos_meals_last_copy"
  ]
 },
 "steps": {
  "kind": "report",
  "limit": 1440,
  "domain": "sensor",
  "match": "_(daily_steps|steps_sensor)$"
 },
 "sleep": {
  "kind": "report",
  "limit": 1800,
  "domain": "sensor",
  "match": "_sleep_duration$"
 },
 "batteries": {
  "kind": "report",
  "limit": 4320,
  "domain": "sensor",
  "device_class": "battery",
  "skip": [
   "__FP_959b66448c8910eb956cf730__",
   "__FP_0b384aaf00b42dee91a97bd7__",
   "__FP_d7fe43698cd62fce9e5a2b2d__"
  ]
 },
 "updates": {
  "kind": "report",
  "limit": 2880,
  "domain": "update"
 },
 "backups": {
  "kind": "report",
  "limit": 2160,
  "src": [
   "input_text.ha_backup_result"
  ]
 }
}
RANR_EOF
OUT=$(proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install.py" \
  --config /opt/haconfig --z2m /opt/z2m/data/configuration.yaml --hass /opt/havenv312/bin/hass 2>&1)
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
puller_report "024-stages0a" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 024 done"
