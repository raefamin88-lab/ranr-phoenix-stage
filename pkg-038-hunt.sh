#!/data/data/com.termux/files/usr/bin/bash
# Package 038 - READ-ONLY hunt for the S1 reviewer: every
# date_countdown reference in the live HA config (automations,
# scripts, configuration, packages, the python_script file itself)
# plus a census of date_countdown error blocks in the logs
# (count + timestamps). Delivered via helper slices. No changes.
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
proot-distro login debian -- python3 - <<'P038PY'
import glob, re, os
CFG = "/opt/haconfig"
targets = [f"{CFG}/automations.yaml", f"{CFG}/scripts.yaml", f"{CFG}/configuration.yaml"]
targets += sorted(glob.glob(f"{CFG}/packages/*.yaml"))
targets += sorted(glob.glob(f"{CFG}/python_script/*.py"))
out = []
for path in targets:
    try:
        lines = open(path, errors="replace").read().splitlines()
    except Exception:
        continue
    hits = [i for i, l in enumerate(lines) if "date_countdown" in l]
    if not hits:
        continue
    if path.endswith("date_countdown.py"):
        out.append(f"### FILE {path} (whole file)")
        out += lines
        continue
    out.append(f"### FILE {path} matches={len(hits)}")
    shown = set()
    for i in hits:
        lo, hi = max(0, i - 3), min(len(lines), i + 14)
        if any(lo <= s <= hi for s in shown):
            continue
        shown.update(range(lo, hi))
        out.append(f"--- lines {lo+1}-{hi}")
        out += lines[lo:hi]
# log census
log_lines = []
for fn in [f"{CFG}/home-assistant.log", f"{CFG}/home-assistant.log.1", f"{CFG}/home-assistant.log.2"]:
    try:
        log_lines += [l.rstrip("\n") for l in open(fn, errors="replace")]
    except Exception:
        pass
idx = [i for i, l in enumerate(log_lines) if "date_countdown" in l]
stamps = []
ts_re = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})")
for i in idx:
    for j in range(i, max(-1, i - 14), -1):
        m = ts_re.match(log_lines[j])
        if m:
            stamps.append(f"{m.group(1)} :: {log_lines[j][:110]}")
            break
out.append(f"### LOG CENSUS matches={len(idx)}")
out += stamps
text = "\n".join(out)
open("/tmp/hunt038.txt", "w").write(text)
print("chars:", len(text))
P038PY
TXT=$(cat "$ROOTFS/tmp/hunt038.txt" 2>/dev/null)
TOK=$(cat "$ROOTFS/opt/haconfig/ranr_ha_backup/token" 2>/dev/null)
python3 - "$TXT" "$TOK" <<'P038SEND'
import sys, json, time, urllib.request
txt, tok = sys.argv[1], sys.argv[2]
CH = 235
chunks = [txt[i:i+CH] for i in range(0, len(txt), CH)] or [""]
n = len(chunks)
for i, c in enumerate(chunks, 1):
    val = f"038-hunt {i}/{n}: {c}"
    body = json.dumps({"entity_id": "input_text.claude_last_answer", "value": val[:255]}).encode()
    req = urllib.request.Request("http://127.0.0.1:8123/api/services/input_text/set_value",
                                 data=body, headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    try:
        urllib.request.urlopen(req, timeout=20).read()
    except Exception as e:
        print("slice", i, "failed:", e)
    time.sleep(3)
print("slices sent:", n)
P038SEND
echo "package 038 done"
