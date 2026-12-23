#!/data/data/com.termux/files/usr/bin/bash
# Package 029 - FIXED re-run of the pkg-025 Zigbee gap check (Duet's
# four faults fixed). Sources: Z2M state.json last_seen (exists at
# the saved config - NOT debug log lines) + S0a's last_seen store if
# present. Fails LOUDLY if last_seen data is absent. Lists devices
# silent for the whole window. Reports whether availability and
# last_seen were already on (read-only: turns nothing on).
# Report file: PRIVATE Termux home only. Never www.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
OUT="$HOME/puller/ranr-diag-z2mgaps2.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-029-z2mgaps2.sh" 2>/dev/null | cut -d' ' -f1)
proot-distro login debian -- python3 - > "$OUT" 2>&1 <<'P029PY'
import json, os, re, glob
from datetime import datetime, timezone

Z2M = "/opt/z2m/data"
CFG = "/opt/z2m/data/configuration.yaml"
HA = "/opt/haconfig"
now = datetime.now(timezone.utc)
print("=== pkg-029 Z2M gap check v2 (guest python) ===")
print("snapshot (UTC):", now.isoformat())

# ---- settings state (read-only report) ----
cfg = ""
try:
    cfg = open(CFG).read()
except Exception as e:
    print("CONFIG READ FAILED:", e)
def grab(pat):
    m = re.search(pat, cfg, re.M)
    return m.group(1).strip() if m else "(absent)"
print("availability enabled:", grab(r"^\s*availability:\s*\n(?:.*\n)*?\s*enabled:\s*(\S+)") if "availability" in cfg else "(no availability block)")
print("availability block raw:", re.search(r"^availability:\n((?:[ \t]+.*\n?)+)", cfg, re.M).group(1).replace("\n", " | ") if re.search(r"^availability:\n((?:[ \t]+.*\n?)+)", cfg, re.M) else "(none)")
print("advanced.last_seen:", grab(r"last_seen:\s*(\S+)"))

# ---- inventory from database.db (tolerant: JSON-lines or whole JSON) ----
inv = {}   # ieee -> {name, power}
dbp = os.path.join(Z2M, "database.db")
def walk(o, ctx):
    if isinstance(o, dict):
        ieee = o.get("ieeeAddr") or o.get("ieee_address") or ctx.get("ieee")
        name = o.get("friendly_name") or o.get("friendlyName")
        pw = o.get("powerSource") or o.get("power_source")
        if ieee and (name or pw):
            rec = inv.setdefault(ieee, {})
            if name: rec["name"] = name
            if pw: rec["power"] = pw
        for v in o.values():
            walk(v, {"ieee": ieee or ctx.get("ieee")})
    elif isinstance(o, list):
        for v in o: walk(v, ctx)
if os.path.exists(dbp):
    raw = open(dbp, "rb").read().decode("utf-8", "replace")
    try:
        walk(json.loads(raw), {})
    except Exception:
        for line in raw.splitlines():
            line = line.strip()
            if line.startswith("{"):
                try: walk(json.loads(line), {})
                except Exception: pass
print(f"inventory: {len(inv)} devices, {sum(1 for r in inv.values() if r.get('power') == 'Battery')} marked Battery")

# ---- last_seen snapshot from state.json ----
state = {}
sp = os.path.join(Z2M, "state.json")
if os.path.exists(sp):
    try: state = json.load(open(sp))
    except Exception as e: print("state.json parse failed:", e)
def ls_age(v):
    ls = v.get("last_seen") if isinstance(v, dict) else None
    if ls is None: return None
    try:
        if isinstance(ls, (int, float)):
            t = datetime.fromtimestamp(ls / 1000 if ls > 1e12 else ls, timezone.utc)
        else:
            t = datetime.fromisoformat(str(ls).replace("Z", "+00:00"))
        return (now - t).total_seconds() / 60
    except Exception:
        return None
ages = {}
for ieee, v in state.items():
    if isinstance(v, dict) and ("last_seen" in v or "linkquality" in v):
        a = ls_age(v)
        if a is not None: ages[ieee] = a
print(f"last_seen entries: {len(ages)}")
if not ages:
    print("VERDICT: NO last_seen data in state.json - check CANNOT run; no count given.")

# ---- S0a last_seen store (history, if it exists) ----
stores = [p for p in glob.glob(HA + "/**/*last_seen*", recursive=True) if "www" not in p][:6]
print("s0a last_seen store candidates:", stores if stores else "none found")

# ---- table ----
print("")
print("device | battery | last_seen_age_min | silent24h | over120")
risk = silent = batt_total = 0
rows = []
for ieee, rec in sorted(inv.items(), key=lambda kv: kv[1].get("name", "")):
    name = rec.get("name", ieee)
    batt = rec.get("power") == "Battery"
    a = ages.get(ieee)
    if batt: batt_total += 1
    if a is None:
        rows.append((name, batt, None)); continue
    s24 = a > 1440; over = a > 120
    if batt and s24: silent += 1
    if batt and over and "button" not in name.lower(): risk += 1
    rows.append((name, batt, a, s24, over))
for r in rows:
    if len(r) == 3:
        print(f"{r[0]} | {'yes' if r[1] else 'no'} | NO-DATA | ? | ?")
    else:
        print(f"{r[0]} | {'yes' if r[1] else 'no'} | {r[2]:.0f} | {'SILENT-24H' if r[3] else 'no'} | {'AT-RISK' if r[4] else 'ok'}")
print("")
print(f"SUMMARY battery={batt_total} silent24h={silent} at-risk-over120(excl buttons)={risk} basis=snapshot last_seen ages at the time above; a device quiet >120min at snapshot would already read offline under the proposed rule")
P029PY
chmod 600 "$OUT" 2>/dev/null
SUM=$(grep -a '^SUMMARY' "$OUT" 2>/dev/null | cut -c1-110)
LS=$(grep -a '^last_seen entries' "$OUT" 2>/dev/null | cut -c1-40)
puller_report "029-z2mgaps2" "$LS $SUM" "$SELF_SHA"
echo "package 029 done"
