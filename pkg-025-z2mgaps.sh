#!/data/data/com.termux/files/usr/bin/bash
# Package 025 - READ-ONLY: 24h report-gap check for Zigbee devices.
# For Duet's condition B1 ahead of pkg-024 (Z2M passive availability
# 1500 -> 120 min; "button" names keep 1500). Source of truth: Z2M's
# own log lines ("Received Zigbee message from '<name>'") - the
# device's real traffic, NOT HA's last_reported (moves on value
# change only). Changes nothing, restarts nothing.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
DIAG="$ROOTFS/opt/haconfig/www/ranr-diag-z2mgaps.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-025-z2mgaps.sh" 2>/dev/null | cut -d' ' -f1)
proot-distro login debian -- python3 - <<'P025PY' > "$DIAG" 2>&1
import json, os, re, glob
from datetime import datetime, timedelta, timezone

Z2M = "/opt/z2m"
print("=== pkg-025 Z2M report-gap check (guest python) ===")

# ---- inventory: power source per device ----
power = {}
for cand in [os.path.join(Z2M, "data/database.db"), os.path.join(Z2M, "data/state.json")]:
    if not os.path.exists(cand):
        continue
    try:
        raw = open(cand, "rb").read().decode("utf-8", "replace")
        for m in re.finditer(r'"friendly_name"\s*:\s*"([^"]+)".{0,400}?"powerSource"\s*:\s*"([^"]+)"', raw, re.S):
            power[m.group(1)] = m.group(2)
        for m in re.finditer(r'"powerSource"\s*:\s*"([^"]+)".{0,400}?"friendly_name"\s*:\s*"([^"]+)"', raw, re.S):
            power.setdefault(m.group(2), m.group(1))
        print(f"inventory source: {cand} ({len(power)} devices with powerSource)")
        break
    except Exception as e:
        print(f"inventory read failed on {cand}: {e}")

# ---- message timestamps from Z2M logs ----
logfiles = []
for pat in ["data/log/**/log.txt", "data/log/*.txt", "data/*.log", "log/*.txt"]:
    logfiles += glob.glob(os.path.join(Z2M, pat), recursive=True)
logfiles = sorted(set(logfiles))
print(f"log files: {len(logfiles)}")
pat = re.compile(r"Received Zigbee message from '([^']+)'")
tsfmts = ["%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S", "%d/%m/%Y %H:%M:%S"]
def parse_ts(line):
    head = line[:30]
    for f in tsfmts:
        for m in re.finditer(r"\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}|\d{2}/\d{2}/\d{4} \d{2}:\d{2}:\d{2}", head):
            try:
                return datetime.strptime(m.group(0), f if "T" not in m.group(0) and "/" not in m.group(0) else ("%Y-%m-%dT%H:%M:%S" if "T" in m.group(0) else "%d/%m/%Y %H:%M:%S"))
            except Exception:
                pass
    return None

events = {}
first_ts = last_ts = None
for lf in logfiles:
    try:
        for line in open(lf, "r", errors="replace"):
            m = pat.search(line)
            if not m:
                continue
            ts = parse_ts(line)
            if ts is None:
                continue
            events.setdefault(m.group(1), []).append(ts)
            first_ts = ts if first_ts is None or ts < first_ts else first_ts
            last_ts = ts if last_ts is None or ts > last_ts else last_ts
    except Exception as e:
        print(f"log read failed {lf}: {e}")

print(f"window: {first_ts} .. {last_ts}")
if last_ts:
    cutoff = last_ts - timedelta(hours=24)
    print(f"gap window (last 24h of log): {cutoff} .. {last_ts}")
    print("")
    print("device | power | msgs24h | longest_gap_min | over120")
    risk = 0; total = 0
    for name in sorted(events):
        ts = sorted(t for t in events[name] if t >= cutoff)
        pw = power.get(name, "?")
        batt = "yes" if pw == "Battery" else ("no" if pw else "?")
        if len(ts) >= 2:
            gap = max((b - a).total_seconds() / 60 for a, b in zip(ts, ts[1:]))
        elif len(ts) == 1:
            gap = max((ts[0] - cutoff).total_seconds() / 60, (last_ts - ts[0]).total_seconds() / 60)
        else:
            gap = 1440.0
        over = gap > 120
        if batt == "yes":
            total += 1
            if over and "button" not in name.lower():
                risk += 1
        print(f"{name} | {batt}({pw}) | {len(ts)} | {gap:.0f} | {'AT-RISK' if over else 'ok'}")
    print("")
    print(f"SUMMARY battery devices seen: {total}; would falsely read offline at 120min (excl. buttons): {risk}")
P025PY
chmod 644 "$DIAG" 2>/dev/null
SUM=$(grep -a '^SUMMARY' "$DIAG" 2>/dev/null | cut -c1-120)
WIN=$(grep -a '^window:' "$DIAG" 2>/dev/null | cut -c1-60)
puller_report "025-z2mgaps" "$WIN $SUM full=/local/ranr-diag-z2mgaps.txt" "$SELF_SHA"
echo "package 025 done"
