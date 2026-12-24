#!/data/data/com.termux/files/usr/bin/bash
# Package 037 - READ-ONLY: extract the full log blocks (+/-10 lines)
# around the date_countdown matches and deliver them through the
# report helper in numbered slices (the recorder history preserves
# every slice for exact reassembly). Latest block first; a second
# block only if its ERROR line differs. Nothing changed.
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
proot-distro login debian -- python3 - <<'P037PY'
lines = []
for fn in ["/opt/haconfig/home-assistant.log", "/opt/haconfig/home-assistant.log.1", "/opt/haconfig/home-assistant.log.2"]:
    try:
        lines += [l.rstrip("\n") for l in open(fn, errors="replace")]
    except Exception:
        pass
idx = [i for i, l in enumerate(lines) if "date_countdown" in l]
blocks, seen_err = [], set()
for i in reversed(idx):  # latest first
    lo, hi = max(0, i - 10), min(len(lines), i + 11)
    block = lines[lo:hi]
    err = next((l for l in block if "ERROR" in l or "Error" in l), block[0] if block else "")
    if err in seen_err:
        continue
    seen_err.add(err)
    blocks.append("\n".join(block))
    if len(blocks) >= 2:
        break
out = "\n=====SECOND MATCH=====\n".join(blocks) if blocks else "NO MATCHES"
open("/tmp/logblock.txt", "w").write(out)
print("chars:", len(out), "blocks:", len(blocks))
P037PY
TXT=$(cat "$ROOTFS/tmp/logblock.txt" 2>/dev/null)
TOK=$(cat "$ROOTFS/opt/haconfig/ranr_ha_backup/token" 2>/dev/null)
python3 - "$TXT" "$TOK" <<'P037SEND'
import sys, json, time, urllib.request
txt, tok = sys.argv[1], sys.argv[2]
CH = 235
chunks = [txt[i:i+CH] for i in range(0, len(txt), CH)] or [""]
n = len(chunks)
for i, c in enumerate(chunks, 1):
    val = f"037-logblock {i}/{n}: {c}"
    body = json.dumps({"entity_id": "input_text.claude_last_answer", "value": val[:255]}).encode()
    req = urllib.request.Request("http://127.0.0.1:8123/api/services/input_text/set_value",
                                 data=body, headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    try:
        urllib.request.urlopen(req, timeout=20).read()
    except Exception as e:
        print("slice", i, "failed:", e)
    time.sleep(3)
print("slices sent:", n)
P037SEND
echo "package 037 done"
