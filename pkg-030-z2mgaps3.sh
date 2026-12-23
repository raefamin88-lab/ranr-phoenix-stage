#!/data/data/com.termux/files/usr/bin/bash
# Package 030 - gap check v3 with RECONCILIATION GATE + forensics.
# 029 emitted zeros (state.json parse found no last_seen; db parse
# found no Battery marks). This run: (1) dump the actual file shapes
# so the cause is NAMED, (2) cross-check counts against HA's own
# battery-entity count (S0a feed basis: 15) read live via the local
# API, (3) if the primary source does not reconcile, FAIL LOUDLY -
# no table of zeros, no at-risk count. Fallback source: HA recorder
# history (state changes of battery devices' linkquality/battery
# entities over 24h) via the local API. Read-only. Private path only.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
OUT="$HOME/puller/ranr-diag-z2mgaps3.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-030-z2mgaps3.sh" 2>/dev/null | cut -d' ' -f1)
proot-distro login debian -- env RANR_TOKFILE=/opt/haconfig/ranr_ha_backup/token python3 - > "$OUT" 2>&1 <<'P030PY'
import json, os, re, urllib.request
from datetime import datetime, timezone, timedelta

now = datetime.now(timezone.utc)
print("=== pkg-030 Z2M gap check v3 (guest python) ===")
print("run (UTC):", now.isoformat())
ZD = "/opt/z2m/data"

# ---------- forensics: actual shapes ----------
for fn in ["state.json", "database.db", "configuration.yaml"]:
    p = os.path.join(ZD, fn)
    if os.path.exists(p):
        st = os.stat(p)
        print(f"FORENSIC {fn}: {st.st_size}B mtime={datetime.fromtimestamp(st.st_mtime, timezone.utc).isoformat()}")
    else:
        print(f"FORENSIC {fn}: ABSENT")
sp = os.path.join(ZD, "state.json")
state = {}
if os.path.exists(sp):
    try:
        state = json.load(open(sp))
        keys = list(state.keys())
        print(f"state.json top-level keys: {len(keys)}; sample key: {keys[0] if keys else '-'}")
        if keys:
            v = state[keys[0]]
            print("sample value type:", type(v).__name__, "| value keys:", sorted(v.keys())[:14] if isinstance(v, dict) else str(v)[:80])
        n_ls = sum(1 for v in state.values() if isinstance(v, dict) and "last_seen" in v)
        print(f"state.json values carrying last_seen: {n_ls}")
    except Exception as e:
        print("state.json parse FAILED:", e)
dbp = os.path.join(ZD, "database.db")
if os.path.exists(dbp):
    raw = open(dbp, "rb").read().decode("utf-8", "replace")
    for probe in ["powerSource", "friendly_name", "friendlyName", "Battery", "ieeeAddr"]:
        print(f"database.db contains {probe!r}: {raw.count(probe)}x")
    print("database.db first 200 chars:", raw[:200].replace("\n", " "))
cfgp = os.path.join(ZD, "configuration.yaml")
if os.path.exists(cfgp):
    cfg = open(cfgp).read()
    m = re.search(r"last_seen:\s*(\S+)", cfg)
    print("configuration.yaml last_seen:", m.group(1) if m else "(absent)")
    m2 = re.search(r"^availability:\n((?:[ \t]+.*\n?)+)", cfg, re.M)
    print("configuration.yaml availability block:", (m2.group(1).replace("\n", " | ") if m2 else "(none)"))

# ---------- HA live cross-check via local API ----------
tok = open(os.environ["RANR_TOKFILE"]).read().strip()
def api(path):
    req = urllib.request.Request("http://127.0.0.1:8123" + path, headers={"Authorization": "Bearer " + tok})
    return json.load(urllib.request.urlopen(req, timeout=280))
states = api("/api/states")
batt_entities = sorted(s["entity_id"] for s in states if s["entity_id"].startswith("sensor.") and s["entity_id"].endswith("_battery"))
print(f"HA battery entities live: {len(batt_entities)} (S0a feed basis: 15)")
devices = {}
for e in batt_entities:
    devices.setdefault(e[len("sensor."):-len("_battery")], []).append(e)
for s in states:
    eid = s["entity_id"]
    if eid.startswith("sensor.") and eid.endswith("_linkquality"):
        dev = eid[len("sensor."):-len("_linkquality")]
        if dev in devices:
            devices[dev].append(eid)
print(f"battery devices enumerated from HA: {len(devices)}")

# ---------- primary source test ----------
n_ls = sum(1 for v in state.values() if isinstance(v, dict) and "last_seen" in v) if state else 0
primary_ok = n_ls >= 10
print(f"primary source (state.json last_seen): {'USABLE' if primary_ok else 'NOT USABLE'} ({n_ls} entries)")

if not primary_ok:
    # fallback: recorder history of the battery devices' entities
    start = now - timedelta(hours=24)
    ents = sorted({e for v in devices.values() for e in v})
    hist = api(f"/api/history/period/{start.isoformat()}?filter_entity_id={','.join(ents)}&minimal_response")
    changes = {}
    for series in hist:
        if not series: continue
        eid = series[0]["entity_id"]
        dev = eid[len("sensor."):]
        dev = dev[:-len("_battery")] if dev.endswith("_battery") else dev[:-len("_linkquality")]
        for rec in series:
            lc = rec.get("lc") or rec.get("lu")
            if lc: changes.setdefault(dev, []).append(float(lc))
    print(f"history series returned: {len(hist)}; devices with changes: {len(changes)}")
    print("")
    print("device | msgs24h(changes) | longest_gap_min | over120")
    risk = silent = counted = 0
    for dev in sorted(devices):
        ts = sorted(changes.get(dev, []))
        counted += 1
        if len(ts) >= 2:
            pts = [start.timestamp()] + ts + [now.timestamp()]
            gap = max(b - a for a, b in zip(pts, pts[1:])) / 60
        elif len(ts) == 1:
            gap = max(ts[0] - start.timestamp(), now.timestamp() - ts[0]) / 60
        else:
            gap = 1440.0
        if gap > 1400: silent += 1
        over = gap > 120
        if over and "button" not in dev: risk += 1
        print(f"{dev} | {len(ts)} | {gap:.0f} | {'AT-RISK' if over else 'ok'}")
    print("")
    if counted == 0 or abs(counted - 15) > 3:
        print(f"VERDICT: FAIL - fallback counted {counted} battery devices vs feed basis 15; NO at-risk count trusted.")
    else:
        print(f"SUMMARY basis=HA recorder history 24h (state.json last_seen unusable: {n_ls} entries) battery={counted} silent24h={silent} at-risk-over120(excl buttons)={risk}")
else:
    print("primary path not expected in this build; see forensics above.")
P030PY
chmod 600 "$OUT" 2>/dev/null
VERD=$(grep -a '^SUMMARY\|^VERDICT' "$OUT" 2>/dev/null | head -1 | cut -c1-150)
CAUSE=$(grep -a 'values carrying last_seen' "$OUT" 2>/dev/null | cut -c1-45)
puller_report "030-z2mgaps3" "$CAUSE $VERD" "$SELF_SHA"
echo "package 030 done"
