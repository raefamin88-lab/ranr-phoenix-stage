#!/data/data/com.termux/files/usr/bin/bash
# Package 027 - S0a battery feed fix (follows 024). Home Assistant only. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0029-s0a-battery-fix(.md). Built by build.py.
# It replaces ONE file package 024 placed (the freshness logic), after backing it up. Zigbee2MQTT is not
# touched. NO restart of anything: after the report, run the action homeassistant.reload_custom_templates.
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-027-s0abatt.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-s0afix"
STAGE="$ROOTFS$GUEST_STAGE"
if ! mkdir -p "$STAGE"; then
  puller_report "027-s0abatt" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/install.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Package 027: swap package 024's freshness logic file for the fixed one. Runs inside the Debian proot.

  install.py --config DIR               install
  install.py --config DIR --rollback    put 024's file back

Touches one file, custom_templates/ranr_s0a.jinja, and only if it is byte for byte what 024 placed. The limits
file, the package YAML, the stored report times and Zigbee2MQTT are left alone. Nothing is restarted or
deleted. The last line is always `RESULT: ...` (the report helper keeps 185 characters).
"""
import argparse, datetime, hashlib, json, os, pathlib, sys

HERE = pathlib.Path(__file__).resolve().parent
LOGIC_REL = "custom_templates/ranr_s0a.jinja"
OLD_SHA = "33c3d43ab6c52ec70083f9f6ae2136e219d5ee9395959f92544189842094c9b4"      # as shipped in pkg-024


class Refused(Exception):
    pass


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def put(dest: pathlib.Path, data: bytes):
    """Whole file or nothing: HA may re-read custom_templates at any moment."""
    tmp = dest.with_name(dest.name + ".tmp")
    tmp.write_bytes(data)
    tmp.chmod(0o644)
    os.replace(tmp, dest)


def read_record(cfg: pathlib.Path):
    path = cfg / "ranr_backup/S0a.installed.json"
    try:
        record = json.loads(path.read_text())
        record["files"][LOGIC_REL]
    except (OSError, ValueError, KeyError, TypeError):
        raise Refused("package 024 is not installed here; nothing changed")
    return path, record


def install(cfg: pathlib.Path) -> str:
    record_path, record = read_record(cfg)
    new = (HERE / "ranr_s0a.jinja").read_bytes()
    dest = cfg / LOGIC_REL
    current = dest.read_bytes() if dest.is_file() else b""
    if current == new:
        return "S0a FIX027 ALREADY in place; nothing changed"
    if sha(current) != OLD_SHA:
        raise Refused(f"{LOGIC_REL} is not package 024's file; nothing changed")

    backup = cfg / "ranr_backup" / f"S0a-fix027-{datetime.datetime.now(datetime.timezone.utc):%Y%m%dT%H%M%SZ}"
    (backup / LOGIC_REL).parent.mkdir(parents=True, exist_ok=True)
    (backup / LOGIC_REL).write_bytes(current)
    put(dest, new)
    record["files"][LOGIC_REL] = sha(new)                 # so 024's own rollback still owns the file
    put(record_path, json.dumps(record).encode())
    return "S0a FIX027 OK battery feed fixed; no restart; OWED: run homeassistant.reload_custom_templates"


def rollback(cfg: pathlib.Path) -> str:
    record_path, record = read_record(cfg)
    dest = cfg / LOGIC_REL
    if not dest.is_file() or sha(dest.read_bytes()) == OLD_SHA:
        return "S0a FIX027 NOTHING TO ROLL BACK"
    if dest.read_bytes() != (HERE / "ranr_s0a.jinja").read_bytes():
        raise Refused(f"{LOGIC_REL} was edited after 027; nothing changed")
    kept = [p for p in sorted((cfg / "ranr_backup").glob("S0a-fix027-*/" + LOGIC_REL)) if sha(p.read_bytes()) == OLD_SHA]
    if not kept:
        raise Refused("no backup of 024's file found; nothing changed")
    put(dest, kept[-1].read_bytes())
    record["files"][LOGIC_REL] = OLD_SHA
    put(record_path, json.dumps(record).encode())
    return "S0a FIX027 ROLLED BACK; OWED: run homeassistant.reload_custom_templates"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/config")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    try:
        result, code = (rollback if args.rollback else install)(pathlib.Path(args.config)), 0
    except Refused as e:
        result, code = f"S0a FIX027 REFUSED: {e}", 1
    except Exception as e:                                             # type only: a message could quote a config
        result, code = f"S0a FIX027 FAILED: {type(e).__name__}", 1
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
{%- set ids = sources(cfg) | from_json -%}
{#- an MQTT battery entity's last_reported is HA's write time, not a report: no write when the % repeats, and
    a write when Zigbee2MQTT re-sends an old value. Those are stamped by zigbee_due instead. -#}
{%- if cfg.get('device_class') == 'battery' -%}{%- set ids = ids | reject('in', integration_entities('mqtt')) | list -%}{%- endif -%}
{%- set jobs.l = jobs.l + [[u, ids]] -%}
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

{#- stamps due for one Zigbee2MQTT message: the room's temperature unit, and batteries when the message carries
    a battery reading (the same % again still counts). Only the device's own last_seen counts, so a cached or
    retained re-send cannot refresh a dead sensor. No last_seen: no stamp (the unit reads No feed). -#}
{% macro zigbee_due(topic, payload) -%}
{%- from 'ranr_s0a_feeds.jinja' import FEEDS -%}
{%- set name = topic.split('/', 1)[-1] -%}
{%- set t = now().timestamp() -%}
{%- set ns = namespace(out=[]) -%}
{%- for u, cfg in FEEDS.items() if payload is mapping and ((cfg['kind'] == 'zigbee' and cfg.get('name') == name)
      or (cfg.get('device_class') == 'battery' and payload.get('battery') is number)) -%}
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
OUT=$(proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install.py" --config /opt/haconfig 2>&1)
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
puller_report "027-s0abatt" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 027 done"
