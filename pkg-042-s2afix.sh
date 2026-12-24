#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 042-s2afix: RANR Home S2a with the fixes owed on package 041. It REPLACES 041, which was
# never published. The dashboard chassis and the Now tab.
# Stops, changing nothing, if another dashboard or page already uses the address /ranr-home.
# Places /config/dashboards/ranr_home.yaml, /config/packages/ranr_home_s2a.yaml and
# /config/www/ranr/ranr-home-cards.js. Undoes itself if Home Assistant's config check finds a new problem or the
# card file is not served. NO restart (the dashboard appears after the next one). Touches no other file.
# Needs S0a and S0b in place; stops, changing nothing, if not. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0040-s2a-fix.md.
# In Termux on the phone:  bash ~/puller/work/pkg-042-s2afix.sh check       (after the restart)
#                          bash ~/puller/work/pkg-042-s2afix.sh rollback    (undo)
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-042-s2afix.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-s2a"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/042-s2afix.diag"
case "$1" in rollback) MODE="--rollback" ;; check) MODE="--check" ;; *) MODE="" ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "042-s2afix" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/install.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""RANR Home S2a: the dashboard chassis and the Now tab. Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install.py [--config /opt/haconfig] [--rollback | --check]

install   first makes sure nothing else is at the address /ranr-home (a dashboard made in the HA screens, one set up
          in YAML, or any other page); if something is, it stops and changes nothing. Then places three files of its own (a dashboard, a package that registers it, one card file), runs Home
          Assistant's own config check and reads the card file back through Home Assistant. A new config problem,
          or a card file that is not served as written, takes the three files out again.
--check   after the restart: is the dashboard loaded, the card file listed, the feeds there, the log clean.
--rollback moves the three files into ranr_backup.

It never restarts, never deletes, never touches a file it did not place, never prints the token, the address or
a config line. Lines before the last one are the diagnostics (the shell part keeps them in a file on the phone);
the last line is `RESULT: ...` (185 characters).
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

HERE = pathlib.Path(__file__).resolve().parent
DASH_REL = "dashboards/ranr_home.yaml"
PKG_REL = "packages/ranr_home_s2a.yaml"
CARD_REL = "www/ranr/ranr-home-cards.js"
ADDRESS = "ranr-home"                                                # the dashboard's url_path
OURS = {DASH_REL: "ranr_home.yaml", PKG_REL: "ranr_home_s2a.yaml", CARD_REL: "ranr-home-cards.js"}
RECORD_REL = "ranr_backup/S2a.installed.json"
CARD_URL = "/local/ranr/ranr-home-cards.js?v=S2a-2"
DIAG = "diag=work/042-s2afix.diag"
FEEDS = ("weather", "presence", "daily_times", "updates", "backups", "fire", "bins")
NEEDS = {"S0a": [f"sensor.ranr_feed_{u}" for u in FEEDS[:5]],
         "S0b": ["sensor.ranr_feed_fire", "sensor.ranr_feed_bins", "sensor.ranr_fire_today", "sensor.ranr_fire_ban",
                 "sensor.ranr_bins_next"]}
LOG_WORDS = ("ranr_home", "ranr-home", "lovelace", "bubble")


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: take our files out again."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def raw(self, path, auth=True) -> bytes:
        headers = {"Authorization": "Bearer " + self.token} if auth else {}
        with self.open(urllib.request.Request(self.url + path, headers=headers), timeout=60) as r:
            return r.read()

    def get(self, path):
        return json.loads(self.raw(path) or b"null")

    def states(self) -> dict:
        return {s["entity_id"]: s for s in self.get("/api/states")}

    def ws(self, *messages):
        """One websocket session; returns the answer to each message (None where HA refused it)."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=32 * 1024 * 1024) as sock:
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
                        out.append(reply.get("result") if reply.get("success") else None)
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
    arch = cfg / "ranr_backup" / f"S2a-{label}-{stamp()}"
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


def resolve(text: str, entity_ids) -> str:
    """Put the phone's real ids where the package has fingerprints."""
    wanted = set(re.findall(r"__FP_[0-9a-f]{24}__", text))
    for eid in entity_ids:
        fp = "__FP_" + sha(eid.encode())[:24] + "__"
        if fp in wanted:
            text = text.replace(fp, eid)
            wanted.discard(fp)
    if wanted:
        raise Refused(f"{len(wanted)} of the dashboard's entities are not in HA")
    return text


def entities_of(dashboard: str) -> list:
    """Every entity id the dashboard names."""
    found = re.findall(r"\b(?:sensor|binary_sensor|light|person|weather)\.[a-z0-9_]+\b", dashboard)
    return sorted(set(found))


def prerequisites(cfg: pathlib.Path, ha: HA, states: dict) -> None:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$",
                                           conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    for stage, ids in NEEDS.items():
        missing = [i for i in ids if i not in states]
        if missing:
            diag("missing", stage, *missing)
            raise Refused(f"{stage} is not in place ({len(missing)} sensors missing)")
    resources = ha.ws({"type": "lovelace/resources"})[0]
    if not resources or not any("bubble-card" in str(r.get("url", "")).lower() for r in resources):
        raise Refused("Bubble Card is not a registered resource")


def ui_dashboard(cfg: pathlib.Path, ha: HA):
    """The dashboard made in the HA screens that sits at our address, or None. HA's live list also names YAML
    dashboards (ours too, once loaded), and no longer names a screen-made one that ours is shown in front of,
    so HA's saved list on disk is read as well."""
    listed = ha.ws({"type": "lovelace/dashboards/list"})[0]
    if listed is None:
        raise Refused("HA's dashboard list could not be read")
    store = cfg / ".storage" / "lovelace_dashboards"
    try:
        kept = json.loads(store.read_text())["data"]["items"] if store.is_file() else []
    except (OSError, ValueError, KeyError, TypeError):
        raise Refused("HA's saved list of dashboards could not be read")
    return next((d for d in [*kept, *listed] if d.get("url_path") == ADDRESS and d.get("mode") != "yaml"), None)


def address_is_free(cfg: pathlib.Path, ha: HA, record: dict) -> None:
    """Refuse unless /ranr-home is unused, or is already our own dashboard."""
    theirs = ui_dashboard(cfg, ha)
    if theirs is not None:
        saved = (cfg / ".storage" / f"lovelace.{theirs.get('id')}").exists()
        diag("address-clash", "ui-dashboard", "id", theirs.get("id"), "title", theirs.get("title"), "layout_saved", saved)
        raise Refused(f"/{ADDRESS} is already a dashboard made in HA (layout saved: {'yes' if saved else 'no'})")
    panels = ha.ws({"type": "get_panels"})[0]
    if panels is None:
        raise Refused("HA's page list could not be read")
    if ADDRESS in panels:
        panel = panels[ADDRESS]
        ours = (panel.get("component_name") == "lovelace" and (panel.get("config") or {}).get("mode") == "yaml"
                and (cfg / PKG_REL).is_file() and record["files"].get(PKG_REL) == sha((cfg / PKG_REL).read_bytes()))
        if not ours:
            diag("address-clash", "panel", panel.get("component_name"), (panel.get("config") or {}).get("mode"))
            raise Refused(f"/{ADDRESS} is already used by another page (restart HA first if you just rolled back)")


def check_ours(cfg: pathlib.Path, record: dict, wanted: dict) -> dict:
    """{rel: bytes} of what has to be written; refuses anything that is not ours."""
    for f in [*cfg.glob("*.yaml"), *cfg.glob("packages/**/*.yaml")]:
        if f.relative_to(cfg).as_posix() != PKG_REL and re.search(r"""(?m)^\s+["']?ranr-home["']?\s*:""", f.read_text(errors="replace")):
            raise Refused(f"/{ADDRESS} is already set up in the file {f.name}")
    writes = {}
    for rel, data in wanted.items():
        dest = cfg / rel
        if dest.exists() and dest.read_bytes() == data:
            continue
        if dest.exists() and record["files"].get(rel) != sha(dest.read_bytes()):
            raise Refused(f"{rel} exists and is not ours")
        writes[rel] = data
    return writes


# ------------------------------------------------------------------------------------------ readings
def readings(states: dict, ids: list):
    """(feeds Live, sources present, sources named) with one diagnostics line each."""
    live = 0
    for unit in FEEDS:
        s = states.get(f"sensor.ranr_feed_{unit}")
        a = (s or {}).get("attributes", {})
        live += bool(s) and s["state"] == "Live"
        diag("feed", unit, s["state"] if s else "MISSING", "last", a.get("last_report", "-"), "limit_min", a.get("limit_min", "-"))
    present = 0
    for eid in ids:
        s = states.get(eid)
        present += s is not None
        diag("source", eid, "MISSING" if s is None else "unavailable" if s["state"] == "unavailable" else "unknown"
             if s["state"] == "unknown" else "present")
    return live, present, len(ids)


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since the install that name this package or what draws it. HA keeps at most 50 rows,
    so a full log cannot prove there were none: then the count carries a +. Only "0" is clean."""
    try:
        rows = ha.ws({"type": "system_log/list"})[0]
        bad = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since]
        ours = []
        for r in bad:
            text = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if any(w in text for w in LOG_WORDS):
                ours.append(r)
                diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log rows", len(rows), "errors since install", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def served(ha: HA, want: bytes) -> bool:
    try:
        return ha.raw(CARD_URL, auth=False) == want
    except urllib.error.URLError as e:
        diag("card-url", type(e).__name__, getattr(e, "code", ""))
        return False


# ------------------------------------------------------------------------------------------ the three modes
def install(args, cfg: pathlib.Path, ha: HA) -> str:
    states = ha.states()
    prerequisites(cfg, ha, states)
    record = load_record(cfg)
    wanted = {rel: (HERE / name).read_bytes() for rel, name in OURS.items()}
    dashboard = resolve(wanted[DASH_REL].decode(), states)
    wanted[DASH_REL] = dashboard.encode()
    writes = check_ours(cfg, record, wanted)
    address_is_free(cfg, ha, record)
    since = record.setdefault("installed_at", time.time())
    checked = "OK"
    try:
        if writes:
            before = config_report(cfg, args.hass)
            record["files"] = {rel: sha(data) for rel, data in wanted.items()}
            (cfg / RECORD_REL).parent.mkdir(parents=True, exist_ok=True)
            (cfg / RECORD_REL).write_text(json.dumps(record))
            older = cfg / "ranr_backup" / f"S2a-replaced-{stamp()}"
            for rel, data in writes.items():
                if (cfg / rel).exists():                             # an earlier S2a of ours: keep its copy
                    (older / rel).parent.mkdir(parents=True, exist_ok=True)
                    (older / rel).write_bytes((cfg / rel).read_bytes())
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
        from homeassistant.util.yaml import load_yaml_dict
        views = load_yaml_dict(str(cfg / DASH_REL)).get("views")
        if not views or views[0].get("path") != "now":
            raise Undo("the dashboard file does not load")
        if not served(ha, wanted[CARD_REL]):
            raise Undo("Home Assistant does not serve the card file")
        live, present, named = readings(states, entities_of(dashboard))
        logerr = log_errors(ha, since)
    except BaseException as e:
        move_out(cfg, OURS, "undone")
        why = str(e) if isinstance(e, Undo) else type(e).__name__[:40]
        return f"S2A UNDONE: {why}; no restart; {DIAG}"
    verdict = "OK" if checked == "OK" and logerr == "0" and present == named and live == len(FEEDS) else "CHECK"
    return (f"S2A {verdict} LOGERR={logerr} chk={checked} js=served files={len(OURS)} live={live}/{len(FEEDS)} "
            f"src={present}/{named}; {DIAG}; OWED restart HA, then run: check")


def check(cfg: pathlib.Path, ha: HA) -> str:
    """After the restart. Changes nothing."""
    record = load_record(cfg)
    if not record["files"]:
        return f"S2A CHECK: not installed; {DIAG}"
    changed = [rel for rel, h in record["files"].items() if not (cfg / rel).is_file() or sha((cfg / rel).read_bytes()) != h]
    for rel in changed:
        diag("changed", rel)
    states = ha.states()
    config = ha.ws({"type": "lovelace/config", "url_path": "ranr-home", "force": True})[0]
    dash = "loaded" if config and config.get("views", [{}])[0].get("path") == "now" else "NOT-LOADED"
    module = "listed" if CARD_URL in ha.raw("/", auth=False).decode(errors="replace") else "NOT-LISTED"
    js = "served" if (cfg / CARD_REL).is_file() and served(ha, (cfg / CARD_REL).read_bytes()) else "NOT-SERVED"
    live, present, named = readings(states, entities_of((cfg / DASH_REL).read_text() if (cfg / DASH_REL).is_file() else ""))
    hidden = ui_dashboard(cfg, ha)
    if hidden is not None:
        diag("address-clash", "ui-dashboard", "id", hidden.get("id"), "title", hidden.get("title"))
    logerr = log_errors(ha, record.get("installed_at", 0))
    ok = (not changed and dash == "loaded" and module == "listed" and js == "served" and logerr == "0"
          and present == named and live == len(FEEDS) and hidden is None)
    return (f"S2A RESTART-CHECK {'OK' if ok else 'CHECK'} LOGERR={logerr} dash={dash} module={module} js={js} "
            f"changed={len(changed)} live={live}/{len(FEEDS)} src={present}/{named} addr={'ok' if hidden is None else 'TAKEN'}; {DIAG}")


def rollback(cfg: pathlib.Path) -> str:
    record = load_record(cfg)
    if not record["files"]:
        return "S2A NOTHING TO ROLL BACK"
    moved = move_out(cfg, record["files"], "rolledback")
    return f"S2A ROLLED BACK files={moved}; OWED restart HA to drop the dashboard; {DIAG}"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--hass", default="/opt/havenv312/bin/hass")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--rollback", action="store_true")
    mode.add_argument("--check", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    diag("run", stamp(), "mode", "rollback" if args.rollback else "check" if args.check else "install")
    try:
        if args.rollback:                                   # needs no Home Assistant
            result = rollback(cfg)
        else:
            if not token:
                raise Refused("no local HA token")
            ha = HA(args.url, token)
            try:
                ha.get("/api/")
            except Exception:
                raise Refused("the local HA API did not answer")
            result = check(cfg, ha) if args.check else install(args, cfg, ha)
    except Refused as e:
        result, code = f"S2A STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"S2A FAILED: {type(e).__name__}; {DIAG}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
cat > "$STAGE/ranr_home.yaml" <<'RANR_EOF'
# RANR Home - stage S2a: the dashboard (YAML mode). Chassis + the Now tab only.
# Admin only and hidden from the sidebar until it is promoted. Look: muse/design/DESIGN.md (RANR repo).
# Words like __FP_...__ are filled in on the phone by the installer, which knows each entity only by its
# fingerprint; no entity that could name a person or a place is written in the public package.
title: RANR Home
views:
  - title: Now
    path: now
    icon: mdi:home
    type: panel
    background: '#05070f'
    cards:
      - type: vertical-stack
        cards:
          - type: custom:ranr-home-now
            expect_version: S2a-2
            entities: &entities
              feeds:
                weather: sensor.ranr_feed_weather
                presence: sensor.ranr_feed_presence
                daily: sensor.ranr_feed_daily_times
                fire: sensor.ranr_feed_fire
                bins: sensor.ranr_feed_bins
                updates: sensor.ranr_feed_updates
                backups: sensor.ranr_feed_backups
              weather: __FP_582c429786a911299bd74ea7__
              people:
                - entity: __FP_ed3f4e1d71083617333e643d__
                  feed: presence
                - entity: __FP_ddcdca23cec001aa4c9d4db4__      # no freshness unit of its own yet: always Unknown
                  feed: null
              lights:
                - light.back_door_light
                - light.bathroom_light_1
                - light.bathroom_light_2
                - light.dining_light
                - light.front_door_light
                - light.hallway_light
                - light.kitchen_light_1
                - light.kitchen_light_2
                - light.living_area_light_1
                - light.living_area_light_2
              bridge: binary_sensor.zigbee2mqtt_bridge_connection_state
              daily:
                - __FP_1941ff04c241c499800afa66__
                - __FP_1ac964da4d3da192a18067b1__
                - __FP_870a994d9b504b6244bb4424__
                - __FP_8abb3f8a58cda636cfd373aa__
                - __FP_74d2c1812bc5bf1a5baa62dd__
                - __FP_3ef58b6b47f951e57a14bc13__
              daily_chip: __FP_74d2c1812bc5bf1a5baa62dd__
              fire:
                today: sensor.ranr_fire_today
                ban: sensor.ranr_fire_ban
                next:
                  - sensor.nsw_fire_danger_greater_sydney_region_rating_tomorrow
                  - sensor.nsw_fire_danger_greater_sydney_region_rating_day_3
                  - sensor.nsw_fire_danger_greater_sydney_region_rating_day_4
              bins: sensor.ranr_bins_next
              problems:
                - binary_sensor.zigbee_keeper_blind

          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-weather'
            name: Weather
            icon: mdi:weather-partly-cloudy
            bg_blur: 0
            styles: &sheet |
              :host {
                --bubble-backdrop-background-color: rgba(17,17,17,.8);
              }
              .bubble-pop-up {
                --bubble-pop-up-main-background-color: rgba(22,28,54,.78);
                --bubble-pop-up-border: 1px solid rgba(255,255,255,.14);
                --bubble-pop-up-border-radius: 28px;
                backdrop-filter: none !important;
                -webkit-backdrop-filter: none !important;
                --card-background-color: #1c1c1c;
                --ha-card-background: #1c1c1c;
                --primary-text-color: #e1e1e1;
                --secondary-text-color: #9b9b9b;
              }
            cards:
              - type: custom:ranr-home-popup
                kind: weather
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-alerts'
            name: Alerts
            icon: mdi:bell-outline
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: alerts
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-people'
            name: Who's home
            icon: mdi:account-multiple
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: people
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-lights'
            name: Lights
            icon: mdi:lightbulb
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: lights
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-doors'
            name: Doors
            icon: mdi:door
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: doors
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-daily'
            name: Daily times
            icon: mdi:clock-outline
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: daily
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-fire'
            name: Fire danger
            icon: mdi:fire
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: fire
                entities: *entities
          - type: custom:bubble-card
            card_type: pop-up
            hash: '#ranr-bins'
            name: Bins
            icon: mdi:trash-can
            bg_blur: 0
            styles: *sheet
            cards:
              - type: custom:ranr-home-popup
                kind: bins
                entities: *entities

          - type: custom:ranr-home-nav
            hide_top_bar: true
            backdrop: '#05070f'
RANR_EOF
cat > "$STAGE/ranr_home_s2a.yaml" <<'RANR_EOF'
# RANR Home - S2a package (marker: ranr-home-s2a): registers the dashboard and its one card file.
# Needs a Home Assistant restart to take effect (dashboards: and frontend: are read at start-up).
# Admin only and hidden from the sidebar until the dashboard is promoted to the family.
# No credentials, no names, no address. Removing it: the package's rollback (moves files, never deletes).
lovelace:
  dashboards:
    ranr-home:
      mode: yaml
      title: RANR Home
      icon: mdi:home
      show_in_sidebar: false
      require_admin: true
      filename: dashboards/ranr_home.yaml

frontend:
  extra_module_url:
    - /local/ranr/ranr-home-cards.js?v=S2a-2
RANR_EOF
cat > "$STAGE/ranr-home-cards.js" <<'RANR_EOF'
/* RANR Home — stage S2a: chassis and the Now tab. Own code, no dependencies.
 *
 * Elements:
 *   custom:ranr-home-now    the whole Now tab (clock, alerts strip, who is home, six chips, footer)
 *   custom:ranr-home-popup  the inside of one popup (`kind:`), placed inside a Bubble Card pop-up
 *   custom:ranr-home-nav    the chassis: the bottom bar, and Home Assistant's top bar hidden while it is on screen
 *
 * Rules this file keeps (the unit tests check them):
 *   - four feed states only (Live / Stale / No feed / Error); anything not Live shows no reading;
 *   - a value must also be usable, and a date must still be current, or it reads No feed;
 *   - green only for something checked right now; the all-clear needs every input behind it;
 *   - the only actions are light on / off / toggle on the listed lights;
 *   - entity ids come from the card configuration, names from Home Assistant at run time.
 * Colours and sizes: muse/design/DESIGN.md (the package lint checks this file against it).
 */

export const VERSION = 'S2a-2';

/* ------------------------------------------------------------------ pure logic (unit-tested in node) */

const UNUSABLE = [undefined, null, '', 'unavailable', 'unknown', 'none', 'None', 'no feed'];
const STATES = ['Live', 'Stale', 'No feed', 'Error'];
const usable = (e) => !!e && !UNUSABLE.includes(e.state);
const nameOf = (e, fallback) => (e && e.attributes && e.attributes.friendly_name) || fallback;
const plural = (k, one, many) => `${k} ${k === 1 ? one : many}`;
export const esc = (t) => String(t == null ? '' : t).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

/** One freshness sensor, as {state, since, last}. */
export function feedState(states, id) {
  const e = states[id];
  if (!e) return { state: 'No feed', since: '', last: '' };
  const a = e.attributes || {};
  return { state: STATES.includes(e.state) ? e.state : 'Error', since: a.stale_since || '', last: a.last_report || '' };
}

function parts(ms, tz) {
  const f = new Intl.DateTimeFormat('en-AU', {
    timeZone: tz, weekday: 'long', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  });
  const p = {};
  for (const x of f.formatToParts(new Date(ms))) p[x.type] = x.value;
  p.h = Number(p.hour) % 24;
  return p;
}
const dateKey = (ms, tz) => { const p = parts(ms, tz); return `${p.year}-${p.month}-${p.day}`; };
const addDays = (key, k) => new Date(Date.parse(key + 'T00:00:00Z') + k * 86400000).toISOString().slice(0, 10);
const WEEK = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const dayLabel = (key) => `${WEEK[new Date(key + 'T00:00:00Z').getUTCDay()]} ${key.slice(8, 10)}/${key.slice(5, 7)}`;
const hm = (p) => `${((p.h + 11) % 12) + 1}:${p.minute}`;
const timeText = (ms, tz) => { const p = parts(ms, tz); return `${hm(p)} ${p.h < 12 ? 'am' : 'pm'}`; };

export function clockModel(nowMs, tz) {
  const p = parts(nowMs, tz);
  const phase = p.h >= 5 && p.h < 12 ? 'Morning' : p.h >= 12 && p.h < 17 ? 'Afternoon' : p.h >= 17 && p.h < 21 ? 'Evening' : 'Night';
  return { time: hm(p), ampm: p.h < 12 ? 'am' : 'pm', date: `${p.weekday} ${p.day}/${p.month}`, phase };
}

/** HA's stale_since stamp ("19/12 00:00", house time) in the design's words: a time today, a date before that.
 *  A stamp in any other shape is left out rather than shown raw. */
export function sinceText(stamp, nowMs, tz) {
  const m = /^(\d\d)\/(\d\d) (\d\d):(\d\d)$/.exec(stamp || '');
  if (!m) return '';
  const [, day, month, hour, minute] = m;
  const now = parts(nowMs, tz);
  if (day !== now.day || month !== now.month) return `${day}/${month}`;
  return `${((Number(hour) + 11) % 12) + 1}:${minute} ${Number(hour) < 12 ? 'am' : 'pm'}`;
}

/** The same rule for a moment in time (a person's last change). */
function sinceMoment(ms, nowMs, tz) {
  if (dateKey(ms, tz) === dateKey(nowMs, tz)) return timeText(ms, tz);
  const p = parts(ms, tz);
  return `${p.day}/${p.month}`;
}

function context(states, cfg, nowMs, tz, connected) {
  const feed = (name) => {
    if (!connected) return { state: 'No feed', since: '', last: '' };
    const f = feedState(states, cfg.feeds[name]);
    return { ...f, since: sinceText(f.since, nowMs, tz) };
  };
  return { states, cfg, nowMs, tz, connected, feed, today: dateKey(nowMs, tz) };
}

const RATINGS = { MODERATE: 'Moderate', HIGH: 'High', EXTREME: 'Extreme', CATASTROPHIC: 'Catastrophic', NONE: 'No rating', 'NO RATING': 'No rating' };
const RATING_TONE = { Moderate: 'green', High: 'amber', Extreme: 'red', Catastrophic: 'red', 'No rating': 'plain' };
const CONDITIONS = {
  'clear-night': 'Clear', cloudy: 'Cloudy', exceptional: 'Unusual', fog: 'Fog', hail: 'Hail', lightning: 'Lightning',
  'lightning-rainy': 'Storms', partlycloudy: 'Partly cloudy', pouring: 'Heavy rain', rainy: 'Rain', snowy: 'Snow',
  'snowy-rainy': 'Sleet', sunny: 'Sunny', windy: 'Windy', 'windy-variant': 'Windy',
};

/* ---- shared readings ---- */
function lightsModel(x) {
  const rows = x.cfg.lights.map((entity) => {
    const e = x.states[entity];
    const state = e && (e.state === 'on' || e.state === 'off') ? e.state : 'offline';
    return { entity, name: nameOf(e, entity.split('.')[1].replace(/_/g, ' ')), state };
  });
  const offline = rows.filter((r) => r.state === 'offline').length;
  const bridge = x.states[x.cfg.bridge];
  const ok = x.connected && !!bridge && bridge.state === 'on' && rows.length > offline;
  const order = { on: 0, off: 1, offline: 2 };
  rows.sort((a, b) => order[a.state] - order[b.state]);
  return { ok, rows, on: rows.filter((r) => r.state === 'on').length, offline, bridgeOn: !!bridge && bridge.state === 'on' };
}

function personModel(x, cfg) {
  const e = x.states[cfg.entity];
  const first = String(nameOf(e, 'Person')).split(/\s+/)[0];
  const name = first.charAt(0).toUpperCase() + first.slice(1).toLowerCase();
  const out = { name, word: 'Unknown', tone: 'grey', since: '' };
  if (!x.connected) return { ...out, word: 'No feed' };
  if (!cfg.feed) return out;                                       // no freshness unit: never shown as fresh
  const f = x.feed(cfg.feed);
  if (f.state !== 'Live') return { ...out, word: f.state };
  if (!usable(e)) return out;
  const home = e.state === 'home';                                 // any other zone is only "Away": no places on screen
  const since = e.last_changed ? sinceMoment(Date.parse(e.last_changed), x.nowMs, x.tz) : '';
  return { name, word: home ? 'Home' : 'Away', tone: home ? 'green' : 'plain', since };
}

function weatherNow(x) {
  const f = x.feed('weather');
  const e = x.states[x.cfg.weather];
  const t = e && e.attributes ? Number(e.attributes.temperature) : NaN;
  if (f.state !== 'Live') return { state: f.state, since: f.since };
  if (!usable(e) || !Number.isFinite(t)) return { state: 'No feed', since: '' };
  return { state: 'Live', temp: `${Math.round(t)}°`, condition: CONDITIONS[e.state] || '', last: f.last };
}

/** "Daily Times Second call" -> "Second": the second-last word of the friendly name. */
function timeLabel(e) {
  const w = String(nameOf(e, '')).trim().split(/\s+/);
  const s = w.length > 1 ? w[w.length - 2] : w[0];
  return s ? s.charAt(0).toUpperCase() + s.slice(1) : 'Time';
}
/** A time is shown only when its date is today or tomorrow. */
function timeValue(x, e) {
  if (!usable(e)) return null;
  const ms = Date.parse(e.state);
  if (!Number.isFinite(ms)) return null;
  const day = dateKey(ms, x.tz);
  if (day === x.today) return { ms, text: timeText(ms, x.tz), tomorrow: false };
  if (day === addDays(x.today, 1)) return { ms, text: timeText(ms, x.tz), tomorrow: true };
  return null;
}

function fireModel(x) {
  const f = x.feed('fire');
  if (f.state !== 'Live') return { state: f.state, since: f.since };
  const today = x.states[x.cfg.fire.today];
  const word = today && Object.values(RATINGS).includes(today.state) ? today.state : null;
  if (!word) return { state: 'No feed', since: '' };
  const ban = x.states[x.cfg.fire.ban];
  return { state: 'Live', word, ban: ban && (ban.state === 'Yes' || ban.state === 'No') ? ban.state : null, asOf: (today.attributes || {}).as_of || f.last };
}

function binsModel(x) {
  const f = x.feed('bins');
  if (f.state !== 'Live') return { state: f.state, since: f.since };
  const e = x.states[x.cfg.bins];
  const a = (e && e.attributes) || {};
  if (!usable(e) || !/^\d{4}-\d\d-\d\d$/.test(a.date || '') || a.date < x.today) return { state: 'No feed', since: '' };
  // S0b adds "(..., check council)" on a public holiday: such a date is never called tonight or today
  const [stated, note = ''] = String(e.state).split(' (');
  const check = note.includes('check council');
  return {
    state: 'Live', next: e.state, colours: stated.split(' ').slice(2).join(' '), date: a.date, check,
    today: !check && a.date === x.today, tonight: !check && a.date === addDays(x.today, 1),
    following: String(a.following || '').split('; ').filter(Boolean),
  };
}

function alertsModel(x, lights) {
  const items = [], cantTell = [];
  if (!x.connected) return { items, cantTell };
  if (!lights.bridgeOn) {
    const b = x.states[x.cfg.bridge];
    if (b && b.state === 'off') items.push({ text: 'Zigbee is offline', tone: 'red' });
    else cantTell.push('Zigbee');
  } else if (lights.offline) {
    items.push({ text: plural(lights.offline, 'light offline', 'lights offline'), tone: 'amber' });
  }
  for (const id of x.cfg.problems) {
    const e = x.states[id];
    if (e && e.state === 'on') items.push({ text: nameOf(e, id), tone: 'amber' });
    else if (!e || e.state !== 'off') cantTell.push(nameOf(e, id.split('.')[1].replace(/_/g, ' ')));
  }
  const pending = Object.keys(x.states).filter((id) => id.startsWith('update.') && x.states[id].state === 'on').length;
  if (pending) items.push({ text: plural(pending, 'update pending', 'updates pending'), tone: 'amber' });
  if (x.feed('updates').state !== 'Live') cantTell.push('updates');
  const backups = x.feed('backups').state;
  if (backups === 'Stale') items.push({ text: 'Backup is late', tone: 'amber' });
  else if (backups !== 'Live') cantTell.push('backups');
  items.sort((a, b) => (a.tone === 'red' ? 0 : 1) - (b.tone === 'red' ? 0 : 1));
  return { items, cantTell };
}

function stripModel(x, lights) {
  if (!x.connected) return { tone: 'grey', title: 'No connection', sub: 'Values may be old' };
  const { items, cantTell } = alertsModel(x, lights);
  if (items.length) {
    const sub = items.map((i) => i.text).concat(cantTell.length ? ['some checks not reading'] : []).join(' · ');
    return { tone: items[0].tone, title: items.length === 1 ? '1 thing needs a look' : `${items.length} things need a look`, sub };
  }
  if (cantTell.length) return { tone: 'grey', title: "Can't check everything", sub: 'Not reading: ' + cantTell.join(', ') };
  return { tone: 'green', title: 'No alerts', sub: 'Updates, backups, Zigbee and lights' };
}

/* ---- the Now tab ---- */
const lookOf = (state) => ({ Live: 'live', Stale: 'stale', 'No feed': 'nofeed', Error: 'error' }[state] || 'error');
const chipOf = (key, icon, label, word, tone, look = 'live') => ({ key, icon, label, word, tone, look });
const dead = (key, icon, label, state) => chipOf(key, icon, label, state, 'grey', lookOf(state));

export function buildNow(states, cfg, nowMs, tz, connected = true) {
  const x = context(states, cfg, nowMs, tz, connected);
  const lights = lightsModel(x);
  const chips = [];

  chips.push(lights.ok
    ? chipOf('lights', 'mdi:lightbulb', 'Lights', `${lights.on} on` + (lights.offline ? ` · ${lights.offline} offline` : ''), lights.offline ? 'amber' : 'plain')
    : dead('lights', 'mdi:lightbulb', 'Lights', 'No feed'));

  // no lock or door sensor exists and the garage sensor is not trusted (plan, draft-error 16): never anything else
  chips.push(chipOf('doors', 'mdi:door', 'Doors', 'Unknown', 'amber'));

  const w = weatherNow(x);
  chips.push(w.state === 'Live' ? chipOf('weather', 'mdi:weather-partly-cloudy', 'Weather', w.temp, 'plain') : dead('weather', 'mdi:weather-partly-cloudy', 'Weather', w.state));

  const dailyEntity = states[cfg.daily_chip];
  const dailyFeed = x.feed('daily');
  const t = dailyFeed.state === 'Live' ? timeValue(x, dailyEntity) : null;
  const dailyLabel = dailyEntity ? timeLabel(dailyEntity) : 'Daily times';
  chips.push(t ? chipOf('daily', 'mdi:clock-outline', dailyLabel, t.tomorrow ? `${t.text} tmrw` : t.text, 'plain')
    : dead('daily', 'mdi:clock-outline', dailyLabel, dailyFeed.state === 'Live' ? 'No feed' : dailyFeed.state));

  const fire = fireModel(x);
  chips.push(fire.state === 'Live'
    ? chipOf('fire', 'mdi:fire', fire.ban === 'Yes' ? 'Fire ban' : 'Fire', fire.word, fire.ban === 'Yes' ? 'red' : RATING_TONE[fire.word])
    : dead('fire', 'mdi:fire', 'Fire', fire.state));

  const bins = binsModel(x);
  chips.push(bins.state === 'Live'
    ? chipOf('bins', 'mdi:trash-can', bins.check ? 'Check council' : 'Bins', bins.tonight ? 'Tonight' : bins.today ? 'Today' : dayLabel(bins.date), bins.tonight || bins.check ? 'amber' : 'plain')
    : dead('bins', 'mdi:trash-can', 'Bins', bins.state));

  return {
    clock: clockModel(nowMs, tz),
    strip: stripModel(x, lights),
    people: cfg.people.map((p) => personModel(x, p)),
    chips,
    asOf: timeText(nowMs, tz),
  };
}

export function renderNow(m) {
  const people = m.people.map((p) => `<span class="person tone-${p.tone}"><i>${esc(p.name.charAt(0))}</i><span><b>${esc(p.name)}</b><small>${esc(p.word)}</small></span></span>`).join('');
  const chips = m.chips.map((c) => `<button type="button" class="glass chip tone-${c.tone} look-${c.look}" data-open="${c.key}">
      <ha-icon icon="${c.icon}"></ha-icon><span><b>${esc(c.word)}</b><small>${esc(c.label)}</small></span></button>`).join('');
  return `<div class="now">
    <div class="hero"><div class="time">${esc(m.clock.time)}<span>${m.clock.ampm}</span></div><div class="when">${esc(m.clock.date)} <i>${m.clock.phase}</i></div></div>
    <button type="button" class="glass strip tone-${m.strip.tone}" data-open="alerts"><span><b>${esc(m.strip.title)}</b><small>${esc(m.strip.sub)}</small></span></button>
    <button type="button" class="glass people" data-open="people" aria-label="Who is home">${people}</button>
    <div class="chips">${chips}</div>
    <div class="foot">as of ${esc(m.asOf)} · RANR Home ${VERSION}</div>
  </div>`;
}

/* ---- popups ---- */
export function popupModel(kind, states, cfg, nowMs, tz, connected = true, extra = {}) {
  const x = context(states, cfg, nowMs, tz, connected);
  const m = { kind, state: 'Live', since: '', rows: [] };
  if (kind === 'weather') {
    const w = weatherNow(x);
    Object.assign(m, { title: 'Weather', state: w.state, since: w.since || '', now: '', asOf: '' });
    if (w.state === 'Live') {
      m.now = w.condition ? `${w.temp} · ${w.condition}` : w.temp;
      m.asOf = w.last;
      m.rows = (extra.forecast || [])
        .map((d) => ({ key: dateKey(Date.parse(d.datetime), tz), d }))
        .filter((r) => r.key >= x.today).slice(0, 7)
        .map(({ key, d }) => ({
          day: dayLabel(key), condition: CONDITIONS[d.condition] || '',
          temps: [d.temperature, d.templow].map((v) => (Number.isFinite(Number(v)) && v !== null ? `${Math.round(v)}°` : '—')).join(' / '),
        }));
    }
  } else if (kind === 'daily') {
    const f = x.feed('daily');
    Object.assign(m, { title: 'Daily times', state: f.state, since: f.since });
    if (f.state === 'Live') {
      let marked = false;
      m.rows = cfg.daily.map((id) => {
        const e = states[id];
        const v = timeValue(x, e);
        const next = !marked && !!v && v.ms > nowMs;
        if (next) marked = true;
        return { label: e ? timeLabel(e) : id.split('.')[1].replace(/_/g, ' '), time: v ? v.text + (v.tomorrow ? ' tomorrow' : '') : '—', next };
      });
    }
  } else if (kind === 'fire') {
    const fire = fireModel(x);
    Object.assign(m, { title: 'Fire danger', state: fire.state, since: fire.since || '', next: [] });
    if (fire.state === 'Live') {
      Object.assign(m, { word: fire.word, tone: RATING_TONE[fire.word], asOf: fire.asOf });
      m.ban = fire.ban === 'Yes' ? 'Declared today' : fire.ban === 'No' ? 'None declared today' : 'No feed';
      m.next = (cfg.fire.next || []).map((id, i) => {
        const e = states[id];
        // each sensor says which day it was issued; "tomorrow" issued yesterday is today's rating, so show none
        const issued = Date.parse((e && e.attributes && e.attributes.last_updated) || '');
        const current = Number.isFinite(issued) && dateKey(issued, tz) === x.today;
        const word = current ? RATINGS[String(e.state).toUpperCase()] : undefined;
        return { day: dayLabel(addDays(x.today, i + 1)), word: word || '—', tone: word ? RATING_TONE[word] : 'grey' };
      });
    }
  } else if (kind === 'bins') {
    const b = binsModel(x);
    Object.assign(m, { title: 'Bins', state: b.state, since: b.since || '' });
    if (b.state === 'Live') Object.assign(m, { next: b.next, tonight: b.tonight ? b.colours : '', rows: b.following });
  } else if (kind === 'people') {
    m.title = "Who's home";
    m.rows = cfg.people.map((p) => personModel(x, p));
  } else if (kind === 'lights') {
    const l = lightsModel(x);
    Object.assign(m, { title: 'Lights', state: l.ok ? 'Live' : 'No feed', rows: l.ok ? l.rows : [], on: l.on, offline: l.offline });
  } else if (kind === 'doors') {
    m.title = 'Doors';
    m.rows = [
      { name: 'Garage door', word: 'Unknown', note: 'Its sensor is not trusted yet.' },
      { name: 'Doors and locks', word: 'No feed', note: 'No door or lock sensor is in Home Assistant yet.' },
    ];
  } else if (kind === 'alerts') {
    const a = alertsModel(x, lightsModel(x));
    Object.assign(m, { title: 'Alerts', strip: stripModel(x, lightsModel(x)), rows: a.items, cantTell: a.cantTell });
  } else {
    Object.assign(m, { title: 'Unknown popup', state: 'Error' });
  }
  return m;
}

const row = (left, right, tone = 'plain', small = '') => `<div class="row tone-${tone}"><span><b>${esc(left)}</b>${small ? `<small>${esc(small)}</small>` : ''}</span><em>${esc(right)}</em></div>`;
const notLive = (m) => `<div class="dead look-${lookOf(m.state)}"><b>${m.state === 'Stale' ? 'Stale' + (m.since ? ' since ' + esc(m.since) : '') : esc(m.state)}</b><small>No reading is shown until the feed is back.</small></div>`;
const LEGEND = [['Moderate', 'Plan and prepare.'], ['High', 'Be ready to act.'], ['Extreme', 'Take action now to protect life and property.'], ['Catastrophic', 'For your survival, leave bushfire risk areas.']];

export function renderPopup(m, ui = {}) {
  let h = '';
  if (m.state !== 'Live' && m.kind !== 'lights') h += notLive(m);
  if (m.kind === 'weather' && m.state === 'Live') {
    h += `<div class="big">${esc(m.now)}</div><small class="asof">Bureau of Meteorology · as of ${esc(m.asOf)}</small>`;
    h += m.rows.length ? m.rows.map((r) => row(r.day, r.temps, 'plain', r.condition)).join('') : '<div class="dead look-nofeed"><b>Forecast: No feed</b></div>';
  } else if (m.kind === 'daily') {
    h += m.rows.map((r) => row(r.label, r.time, r.next ? 'next' : 'plain', r.next ? 'Next' : '')).join('');
  } else if (m.kind === 'fire') {
    const live = m.state === 'Live';
    if (live) {
      const at = LEGEND.findIndex((l) => l[0] === m.word);
      h += `<div class="big tone-${m.tone}">${esc(m.word)}</div><div class="meter">${LEGEND.map((l, i) => `<span class="${i === at ? `seg-on tone-${m.tone}` : ''}"></span>`).join('')}</div>`;
      h += `<small class="asof">NSW Rural Fire Service · as of ${esc(m.asOf)}</small>`;
      h += row('Total Fire Ban', m.ban, m.ban === 'Declared today' ? 'red' : 'plain');
      h += m.next.map((d) => row(d.day, d.word, d.tone)).join('');
    }
    h += `<div class="legend">${LEGEND.map(([w, t]) => `<div class="tone-${live ? RATING_TONE[w] : 'grey'}"><i></i><span><b>${w}.</b> ${t}</span></div>`).join('')}</div>`;
  } else if (m.kind === 'bins' && m.state === 'Live') {
    if (m.tonight) h += `<div class="banner tone-amber"><b>Out tonight: ${esc(m.tonight)}</b></div>`;
    h += row('Next', m.next);
    h += m.rows.map((r) => row('Then', r)).join('');
  } else if (m.kind === 'people') {
    h += m.rows.map((p) => row(p.name, p.word, p.tone, p.since ? 'since ' + p.since : '')).join('');
    h += '<small class="note">Home or away only. No places.</small>';
  } else if (m.kind === 'lights') {
    if (m.state !== 'Live') {
      h += '<div class="dead look-nofeed"><b>No feed</b><small>The lights cannot be read right now.</small></div>';
    } else {
      h += `<div class="sum">${m.on} on${m.offline ? ` · ${m.offline} offline` : ''}${!m.on && !m.offline ? ' · All lights are off.' : ''}</div>`;
      h += m.rows.map((r) => (r.state === 'offline'
        ? row(r.name, 'Offline', 'grey')
        : `<button type="button" class="row light ${r.state}" data-act="toggle" data-entity="${esc(r.entity)}" aria-pressed="${r.state === 'on'}"><span><b>${esc(r.name)}</b></span><em>${r.state === 'on' ? 'On' : 'Off'}</em></button>`)).join('');
      if (m.on) h += `<button type="button" class="alloff" data-act="all_off">${ui.confirm ? `Tap again to turn ${plural(m.on, 'light', 'lights')} off` : 'Turn all lights off'}</button>`;
    }
  } else if (m.kind === 'doors') {
    h += m.rows.map((r) => row(r.name, r.word, r.word === 'Unknown' ? 'amber' : 'grey', r.note)).join('');
    h += '<small class="note">Status only. Nothing here opens or locks anything.</small>';
  } else if (m.kind === 'alerts') {
    h += m.rows.length ? m.rows.map((r) => row(r.text, 'Needs a look', r.tone)).join('') : row(m.strip.title, '', m.strip.tone, m.strip.sub);
    if (m.rows.length && m.cantTell.length) h += `<div class="dead look-nofeed"><small>Not reading: ${esc(m.cantTell.join(', '))}</small></div>`;
  }
  return `<div class="pop">${h}</div>`;
}

/** The one place an action is made. Only on / off / toggle, only on listed lights. */
export function lightCall(cfg, action, entity, states = {}) {
  if (action === 'toggle' && cfg.lights.includes(entity) && entity.startsWith('light.')) return ['light', 'toggle', { entity_id: entity }];
  if (action === 'all_off') {
    const on = cfg.lights.filter((id) => id.startsWith('light.') && states[id] && states[id].state === 'on');
    return on.length ? ['light', 'turn_off', { entity_id: on }] : null;
  }
  return null;
}

/** One button per view this person would get a tab for (no subviews, no hidden views). */
export function navTabs(views, prefix, path, userId) {
  if (!Array.isArray(views)) return [];
  const all = views.map((v, i) => ({ v: v || {}, i, seg: v && v.path ? String(v.path) : String(i) }));
  const here = String(path || '').slice(String(prefix || '').length).replace(/^\/+/, '').split('/')[0];
  const cur = here === '' ? all[0] : all.find((x) => x.seg === here || String(x.i) === here);
  const allowed = (v) => !v.subview && v.visible !== false && (!Array.isArray(v.visible) || v.visible.some((u) => u && u.user === userId));
  return all.filter((x) => allowed(x.v)).map((x) => ({ title: x.v.title || 'View ' + (x.i + 1), path: prefix + '/' + x.seg, current: x === cur }));
}

/* ------------------------------------------------------------------ browser-only part */

const hasDom = typeof window !== 'undefined' && typeof document !== 'undefined' && typeof customElements !== 'undefined';

/* Colours and sizes: muse/design/DESIGN.md. Every value here must be in its token block. */
const CSS = `
  :host{display:block;font-family:Roboto,system-ui,sans-serif;color:#F2F5F9}
  *{box-sizing:border-box}
  button{font:inherit;color:inherit;text-align:left;cursor:pointer;margin:0}
  b{font-weight:600} small{display:block;font-size:14px;color:#B4BDCC;line-height:1.3}
  .tone-green{--c:#3DDC84}.tone-amber{--c:#FFB020}.tone-red{--c:#FF5C5C}.tone-grey{--c:#8A94A6}.tone-plain,.tone-next{--c:#F2F5F9}
  .glass{background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.14);border-radius:20px}
  .look-stale{background:rgba(120,130,150,.10);box-shadow:inset 4px 0 0 #FFB020}
  .look-nofeed{background:rgba(120,130,150,.08);border:1px dashed rgba(160,170,190,.45)}
  .look-error{box-shadow:inset 0 0 0 2px #FF5C5C}
  .now{display:flex;flex-direction:column;gap:8px;padding:8px 12px 0}
  .hero{padding:2px 4px}
  .time{font-size:76px;line-height:1;font-weight:300;letter-spacing:-.045em;font-variant-numeric:tabular-nums}
  .time span{font-size:24px;letter-spacing:0;margin-left:6px;color:#B4BDCC}
  .when{font-size:18px;font-weight:500;margin-top:4px}.when i{font-style:normal;color:#B4BDCC;font-weight:400;margin-left:8px}
  .strip{min-height:60px;padding:8px 14px;width:100%;box-shadow:inset 4px 0 0 var(--c)}
  .strip b{font-size:16px}
  .strip small{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
  .people{display:grid;grid-template-columns:1fr 1fr;gap:8px;min-height:72px;padding:12px;width:100%;align-items:center}
  .person{display:flex;align-items:center;gap:10px;min-width:0}
  .person i{width:44px;height:44px;border-radius:50%;display:grid;place-items:center;flex:none;font-style:normal;font-weight:600;font-size:18px;border:2px solid var(--c)}
  .person b{display:block;font-size:16px}.person small{color:var(--c)}
  .chips{display:grid;grid-template-columns:1fr 1fr;gap:8px}
  .chip{display:flex;align-items:center;gap:8px;min-height:60px;padding:6px 10px;width:100%;min-width:0}
  .chip ha-icon{flex:none;color:var(--c);--mdc-icon-size:24px}
  .chip span{min-width:0}
  .chip b{display:block;font-size:16px;line-height:1.25;color:var(--c)}
  .foot{font-size:14px;color:#8A94A6;text-align:center;min-height:18px}
  .pop{display:flex;flex-direction:column;gap:6px;background:#1c1c1c;border-radius:12px;padding:8px 10px;color:#e1e1e1;font-size:16px}
  .pop small{color:#9b9b9b}
  .row{display:flex;justify-content:space-between;align-items:center;gap:10px;min-height:48px;padding:4px 6px;border:0;border-bottom:1px solid rgba(225,225,225,.12);background:none;width:100%;border-left:3px solid var(--c)}
  .row span{min-width:0}.row em{font-style:normal;text-align:right;color:var(--c)}
  .row.tone-plain,.row.tone-next{border-left-color:transparent}        /* a colour bar means a state */
  .row.light{--c:#8A94A6}.row.light.on{--c:#FFB020}
  .tone-next em{font-weight:700}
  .big{font-size:28px;font-weight:300;color:var(--c,#e1e1e1)}
  .sum,.asof,.note{padding:0 6px}
  .banner{border-left:3px solid var(--c);padding:10px}
  .dead{padding:12px;border-radius:12px}
  .alloff{min-height:52px;border-radius:12px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);text-align:center;font-weight:600}
  .meter{display:grid;grid-template-columns:repeat(4,1fr);gap:4px;height:10px}
  .meter span{background:rgba(255,255,255,.14);border-radius:12px}.meter span.seg-on{background:var(--c)}
  .legend{display:flex;flex-direction:column;gap:6px;padding:6px;font-size:14px}
  .legend div{display:flex;gap:8px;align-items:flex-start}
  .legend i{width:10px;height:10px;border-radius:50%;background:var(--c);flex:none;margin-top:4px}
`;

const NAV_CSS = `
  :host{display:block;height:68px;font-family:Roboto,system-ui,sans-serif}
  .nav{position:fixed;left:0;right:0;bottom:0;z-index:3;display:flex;gap:6px;padding:8px 12px calc(8px + var(--safe-area-inset-bottom, 0px));background:#111111;border-top:1px solid rgba(255,255,255,.14)}
  button{flex:1 1 0;min-width:48px;min-height:48px;padding:0 6px;border-radius:20px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);color:#B4BDCC;font:500 14px Roboto,system-ui,sans-serif;cursor:pointer}
  button[aria-current=page]{color:#F2F5F9;border-color:#F2F5F9}
  button.side{flex:0 0 auto;padding:0 14px}
`;

/** The states a card shows, as one string: redraw only when something it reads has changed. */
function signature(hass, cfg, minute) {
  const ids = [...Object.values(cfg.feeds), cfg.weather, ...cfg.people.map((p) => p.entity), ...cfg.lights, cfg.bridge, ...cfg.daily,
    cfg.fire.today, cfg.fire.ban, ...(cfg.fire.next || []), cfg.bins, ...cfg.problems,
    ...Object.keys(hass.states).filter((id) => id.startsWith('update.'))];
  return `${minute}|${hass.connected !== false}|` + ids.map((id) => (hass.states[id] ? hass.states[id].state + hass.states[id].last_updated : '-')).join();
}

function navigate(path) {
  history.pushState(null, '', path);
  window.dispatchEvent(new CustomEvent('location-changed', { detail: { replace: false } }));
}

if (hasDom) {
  window.__ranrHome = { version: VERSION };
  const CORE_READY = Promise.race([customElements.whenDefined('home-assistant'), new Promise((r) => setTimeout(r, 10000))]);
  const defineOnce = (tag, cls) => CORE_READY.then(() => { if (!customElements.get(tag)) customElements.define(tag, cls); });

  class RanrHomeBase extends HTMLElement {
    constructor() { super(); this.attachShadow({ mode: 'open' }); this._sig = ''; }
    setConfig(c) {
      if (!c || !c.entities || !Array.isArray(c.entities.lights)) throw new Error('ranr-home: entities is missing');
      this._c = c;
      this._sig = '';
    }
    set hass(h) { this._hass = h; this._update(); }
    // draw again on every (re)attach: a popup is often handed its states before it is on the page
    connectedCallback() { this._timer = setInterval(() => this._update(), 5000); this._sig = ''; this._update(); }
    disconnectedCallback() { clearInterval(this._timer); }
    _update() {
      if (!this._hass || !this._c) return;
      const sig = signature(this._hass, this._c.entities, Math.floor(Date.now() / 60000));
      if (sig !== this._sig) { this._sig = sig; this._render(); }
    }
    _paint(html) {
      const want = this._c.expect_version;
      const warn = want && want !== VERSION ? `<div class="dead look-error"><b>Cached old files</b><small>This page loaded ${VERSION}, the dashboard expects ${esc(want)}. Reload.</small></div>` : '';
      this.shadowRoot.innerHTML = `<style>${CSS}</style>${warn}${html}`;
    }
    _args() { return [this._hass.states, this._c.entities, Date.now(), this._hass.config.time_zone, this._hass.connected !== false]; }
  }

  class RanrHomeNow extends RanrHomeBase {
    constructor() {
      super();
      this.shadowRoot.addEventListener('click', (e) => {
        const b = e.target.closest('[data-open]');
        if (b) navigate('#ranr-' + b.dataset.open);
      });
    }
    getCardSize() { return 8; }
    _render() { this._paint(renderNow(buildNow(...this._args()))); }
  }
  defineOnce('ranr-home-now', RanrHomeNow);

  class RanrHomePopup extends RanrHomeBase {
    constructor() {
      super();
      this._forecast = null;
      this.shadowRoot.addEventListener('click', (e) => this._click(e));
    }
    getCardSize() { return 6; }
    disconnectedCallback() {
      super.disconnectedCallback();
      if (this._unsub) { this._unsub.then((u) => u && u()).catch(() => {}); this._unsub = null; }
    }
    _subscribe() {
      if (this._c.kind !== 'weather' || this._unsub || !this.isConnected || !this._hass.connection) return;
      this._unsub = this._hass.connection.subscribeMessage(
        (msg) => { this._forecast = msg.forecast; this._render(); },
        { type: 'weather/subscribe_forecast', forecast_type: 'daily', entity_id: this._c.entities.weather },
      );
      this._unsub.catch(() => { this._forecast = null; });
    }
    _render() {
      this._subscribe();
      this._paint(renderPopup(popupModel(this._c.kind, ...this._args(), { forecast: this._forecast }), { confirm: this._confirm }));
    }
    _click(e) {
      const b = e.target.closest('[data-act]');
      if (!b || !this._hass || this._hass.connected === false) return;
      if (b.dataset.act === 'all_off' && !this._confirm) {          // asks first
        this._confirm = setTimeout(() => { this._confirm = null; this._render(); }, 5000);
        this._render();
        return;
      }
      if (b.dataset.act === 'all_off') { clearTimeout(this._confirm); this._confirm = null; this._render(); }
      const call = lightCall(this._c.entities, b.dataset.act, b.dataset.entity, this._hass.states);
      if (call) this._hass.callService(...call);
    }
  }
  defineOnce('ranr-home-popup', RanrHomePopup);

  /* ---- chassis: bottom bar, and the top bar hidden while it is on screen (the P-1.0.3 way) ---- */
  const BAR_KEY = 'ranr_top_bar';
  const HIDE_ID = 'ranr-home-hide-top-bar';
  const HIDE_CSS = '.header{display:none !important}hui-view-container{--header-height:0px !important;padding-top:calc(var(--safe-area-inset-top, 0px) + var(--view-container-padding-top, 0px)) !important}';
  const STATUS_VAR = '--app-header-background-color';          // the Android app paints its clock strip from this
  const navCards = new Set();
  const hiddenRoots = new Set();
  let shown = false;
  try { shown = sessionStorage.getItem(BAR_KEY) === 'show'; } catch (e) { /* private mode */ }
  const huiRootOf = (el) => { let n = el; while (n && n.localName !== 'hui-root') n = n.parentNode || n.host; return n || null; };
  let barHass = null, statusWanted = null, statusBefore = '';

  function setStatusColour(colour) {
    const st = document.documentElement.style;
    const now = st.getPropertyValue(STATUS_VAR).trim();
    if (colour === statusWanted && (colour === null || now === colour)) return;
    if (statusWanted === null || now !== statusWanted) statusBefore = now;
    statusWanted = colour;
    if (colour) st.setProperty(STATUS_VAR, colour);
    else if (statusBefore) st.setProperty(STATUS_VAR, statusBefore);
    else st.removeProperty(STATUS_VAR);
    const app = barHass && barHass.auth && barHass.auth.external;
    if (app) app.fireMessage({ type: 'theme-update' });
  }
  new MutationObserver(() => { if (statusWanted) setStatusColour(statusWanted); })
    .observe(document.documentElement, { attributes: true, attributeFilter: ['style'] });

  function applyTopBar() {
    const want = new Map();
    for (const card of navCards) {
      const root = card.isConnected ? huiRootOf(card) : null;
      if (!root || shown || !card._c.hide_top_bar || (root.lovelace && root.lovelace.editMode)) continue;
      want.set(root, card._c.backdrop || '');
    }
    let changed = false, colour = null;
    for (const root of hiddenRoots) {
      if (want.has(root)) continue;
      const st = root.shadowRoot.getElementById(HIDE_ID);
      if (st) st.remove();
      hiddenRoots.delete(root);
      changed = true;
    }
    for (const [root, backdrop] of want) {
      const sr = root.shadowRoot;
      if (!sr || !sr.querySelector('.header') || !sr.querySelector('hui-view-container')) continue;   // fail open
      if (!sr.getElementById(HIDE_ID)) {
        const st = document.createElement('style');
        st.id = HIDE_ID;
        st.textContent = HIDE_CSS;
        sr.appendChild(st);
        changed = true;
      }
      hiddenRoots.add(root);
      colour = colour || backdrop || null;
    }
    setStatusColour(colour);
    if (changed) window.dispatchEvent(new Event('resize'));
  }
  const scheduleApply = () => setTimeout(applyTopBar, 0);

  class RanrHomeNav extends HTMLElement {
    constructor() {
      super();
      this.attachShadow({ mode: 'open' });
      this._c = {};
      this._on = () => { this._render(); scheduleApply(); };
    }
    setConfig(c) { this._c = c || {}; this._on(); }
    set hass(h) { barHass = h; const first = !this._hass; this._hass = h; if (first) this._render(); }
    getCardSize() { return 1; }
    connectedCallback() {
      navCards.add(this);
      window.addEventListener('location-changed', this._on);
      window.addEventListener('popstate', this._on);
      this._on();
    }
    disconnectedCallback() {
      navCards.delete(this);
      window.removeEventListener('location-changed', this._on);
      window.removeEventListener('popstate', this._on);
      scheduleApply();
    }
    _render() {
      const root = huiRootOf(this);
      const views = root && root.lovelace && root.lovelace.config && root.lovelace.config.views;
      const prefix = (root && root.route && root.route.prefix) || '/' + location.pathname.split('/')[1];
      const tabs = navTabs(views, prefix, location.pathname, this._hass && this._hass.user && this._hass.user.id);
      const buttons = [
        ...tabs.map((t) => ({ label: t.title, current: t.current, run: () => { history.replaceState(null, '', t.path); window.dispatchEvent(new CustomEvent('location-changed', { detail: { replace: true } })); } })),
        { label: 'Menu', side: true, run: () => this.dispatchEvent(new Event('hass-toggle-menu', { bubbles: true, composed: true })) },
        { label: shown ? 'Hide top bar' : 'Show top bar', side: true, run: () => { shown = !shown; try { sessionStorage.setItem(BAR_KEY, shown ? 'show' : ''); } catch (e) { /* as above */ } this._render(); scheduleApply(); } },
      ];
      this.shadowRoot.innerHTML = `<style>${NAV_CSS}</style><nav class="nav"></nav>`;
      const bar = this.shadowRoot.querySelector('.nav');
      for (const b of buttons) {
        const el = document.createElement('button');
        el.type = 'button';
        el.textContent = b.label;
        if (b.side) el.className = 'side';
        if (b.current) el.setAttribute('aria-current', 'page');
        el.addEventListener('click', b.run);
        bar.appendChild(el);
      }
    }
  }
  defineOnce('ranr-home-nav', RanrHomeNav);
}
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
  *) LAST="RESULT: S2A FAILED: no result line; diag=work/042-s2afix.diag" ;;
esac
puller_report "042-s2afix" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 042 done"
