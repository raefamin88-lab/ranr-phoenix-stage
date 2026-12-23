#!/data/data/com.termux/files/usr/bin/bash
# Package 031 (single-file) - Z2M availability passive timeout -> 120 min
# (Raef's tap 24 Dec 03:52; gates: B1 done by pkg-030, B2 supplied by
# this wrapper). Editor: Code's held z2m_quiet.py (PR #1370,
# held-z2m/), embedded unmodified in this tarball; its own docstring
# hold is lifted by the met gates + Raef's tap.
# Wrapper duties (B2): record prior values, REFUSE if devices sit in
# another file or no button overrides would be written, back up the
# config, save the undo record, verify by read-back, restart Z2M the
# supervised way, and claim success ONLY when the bridge is seen back.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-031-avail120.sh" 2>/dev/null | cut -d' ' -f1)
cat > "$HOME/puller/work/z2m_quiet.py" <<'ZQEOF'
"""HELD - do not ship. Zigbee2MQTT quiet-device limit 1500 -> 120 minutes (Amendment 2).

Split out of package 024 on Duet's verdict for PR 1370 (23/12). Nothing imports or runs this. It goes live only
after her B1 and B2 (README.md beside this file) and Raef's own tap.
"""
import os, pathlib, re, shutil

import yaml

PASSIVE_MIN = 120


def _block(lines, start, indent):
    """index after the block whose header line is `start` (header at `indent` spaces)."""
    i = start + 1
    while i < len(lines):
        s = lines[i].strip()
        if s and not s.startswith("#") and len(lines[i]) - len(lines[i].lstrip(" ")) <= indent:
            break
        i += 1
    while i > start + 1 and not lines[i - 1].strip():
        i -= 1
    return i


def _child(lines, start, end, key):
    """(line index, indent) of `key:` among the direct children of the block, or (None, child indent)."""
    ind = None
    for i in range(start + 1, end):
        s = lines[i].strip()
        if not s or s.startswith("#"):
            continue
        here = len(lines[i]) - len(lines[i].lstrip(" "))
        ind = here if ind is None else ind
        if here == ind and re.match(rf"{re.escape(key)}\s*:", s):
            return i, ind
    return None, ind if ind is not None else (len(lines[start]) - len(lines[start].lstrip(" "))) + 2


def _top(lines, key):
    for i, line in enumerate(lines):
        if re.match(rf"{key}\s*:", line):
            return i
    return None


def _value(line):
    return line.split(":", 1)[1].split("#", 1)[0].strip()


def _set(lines, path, value):
    """set top-level.child.grandchild to value, adding missing levels. Refuses inline mappings."""
    start = _top(lines, path[0])
    if start is None:
        lines.append(f"{path[0]}:")
        start = len(lines) - 1
    elif _value(lines[start]):
        if _value(lines[start]) not in ("true", "false"):
            raise ValueError(f"{path[0]} is written inline")
        lines[start] = f"{path[0]}:"
    indent = 0
    for depth, key in enumerate(path[1:], 1):
        end = _block(lines, start, indent)
        at, ind = _child(lines, start, end, key)
        last = depth == len(path) - 1
        if at is None:
            lines.insert(end, " " * ind + f"{key}:" + (f" {value}" if last else ""))
            at = end
        elif last:
            lines[at] = " " * ind + f"{key}: {value}"
        elif _value(lines[at]):
            raise ValueError(f"{key} is written inline")
        start, indent = at, ind


def _devices(lines):
    """(header index, end index, child indent) for every inline device entry."""
    top = _top(lines, "devices")
    if top is None or _value(lines[top]):
        return []
    end, out, ind = _block(lines, top, 0), [], None
    for i in range(top + 1, end):
        s = lines[i].strip()
        if not s or s.startswith("#"):
            continue
        here = len(lines[i]) - len(lines[i].lstrip(" "))
        ind = here if ind is None else ind
        if here == ind:
            out.append((i, _block(lines, i, ind), ind, s.rstrip(":").strip("'\"")))
    return out


def _load(text):
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError:
        raise ValueError("Z2M config is not plain YAML") from None      # never echo its contents
    if not isinstance(data, dict):
        raise ValueError("Z2M config is not a mapping")
    return data


def edit_z2m(text: str):
    """passive availability timeout -> 120 min (locks, doors, sensors); buttons keep the old value because
    they only send when pressed; last_seen on. Returns (new text, record). Checked against the parsed YAML."""
    old = _load(text)
    availability = old.get("availability")
    availability = availability if isinstance(availability, dict) else {}
    was = (availability.get("passive") or {}).get("timeout")
    keep = was if isinstance(was, int) and was > PASSIVE_MIN else 1500
    lines = text.split("\n")
    trailing = lines and lines[-1] == ""
    if trailing:
        lines.pop()
    _set(lines, ["availability", "enabled"], "true")
    _set(lines, ["availability", "passive", "timeout"], PASSIVE_MIN)
    seen_added = (old.get("advanced") or {}).get("last_seen") in (None, "disable")
    if seen_added:
        _set(lines, ["advanced", "last_seen"], "ISO_8601")
    buttons = []
    for head, end, ind, key in reversed(_devices(lines)):
        name_at, child = _child(lines, head, end, "friendly_name")
        if name_at is None or "button" not in _value(lines[name_at]).lower() or _child(lines, head, end, "availability")[0] is not None:
            continue
        lines[name_at + 1:name_at + 1] = [" " * child + "availability:", " " * (child + 2) + f"timeout: {keep}"]
        buttons.append(key)
    new = "\n".join(lines) + ("\n" if trailing else "")

    want = _load(text)
    want["availability"] = dict(availability, enabled=True, passive=dict(availability.get("passive") or {}, timeout=PASSIVE_MIN))
    if seen_added:
        want["advanced"] = dict(want.get("advanced") or {}, last_seen="ISO_8601")
    for key, device in (want.get("devices") or {}).items() if isinstance(want.get("devices"), dict) else []:
        if str(key) in buttons:
            device["availability"] = {"timeout": keep}
    if _load(new) != want:
        raise ValueError("edit would change more than intended")
    return new, {"was": was, "keep": keep, "buttons": len(buttons), "button_keys": buttons, "last_seen_added": seen_added}


def unedit_z2m(text: str, rec: dict) -> str:
    lines = text.split("\n")
    trailing = lines and lines[-1] == ""
    if trailing:
        lines.pop()
    for head, end, ind, key in reversed(_devices(lines)):
        if key not in rec.get("button_keys", []):
            continue
        at, child = _child(lines, head, end, "availability")
        if at is not None and at + 1 < len(lines) and lines[at + 1].strip() == f"timeout: {rec['keep']}":
            del lines[at:at + 2]
    _set(lines, ["availability", "passive", "timeout"], rec.get("was") or 1500)
    new = "\n".join(lines) + ("\n" if trailing else "")
    _load(new)
    return new


def write_keeping_mode(path: pathlib.Path, text: str):
    tmp = path.with_name(path.name + ".ranr-tmp")
    tmp.write_text(text)
    shutil.copymode(path, tmp)
    os.replace(tmp, path)

ZQEOF
cp "$HOME/puller/work/z2m_quiet.py" "$ROOTFS/tmp/z2m_quiet.py"
RESULT=$(proot-distro login debian -- /opt/havenv312/bin/python - <<'P031PY' 2>&1
import sys, json, shutil, pathlib
sys.path.insert(0, "/tmp")
import z2m_quiet as zq
import yaml
cfgp = pathlib.Path("/opt/z2m/data/configuration.yaml")
text = cfgp.read_text()
old = yaml.safe_load(text)
av = old.get("availability") if isinstance(old.get("availability"), dict) else {}
enabled_before = av.get("enabled")
lines = text.split("\n")
inline = len(zq._devices(lines))
if inline == 0:
    print("REFUSED: no inline devices in configuration.yaml - devices sit in another file (B2)"); sys.exit(0)
try:
    new, rec = zq.edit_z2m(text)
except Exception as e:
    print(f"REFUSED: editor refused: {e}"); sys.exit(0)
if rec["was"] == 120:
    print(f"ALREADY: passive already 120; buttons={rec['buttons']}"); sys.exit(0)
if rec["buttons"] == 0:
    print("REFUSED: no button devices would keep 1500 - house has buttons; not proceeding"); sys.exit(0)
from datetime import datetime
stamp = datetime.now().strftime("%Y%m%d%H%M%S")
bak = cfgp.with_name(f"configuration.yaml.bak-031-{stamp}")
shutil.copy2(cfgp, bak)
zq.write_keeping_mode(cfgp, new)
chk = yaml.safe_load(cfgp.read_text())
assert chk["availability"]["passive"]["timeout"] == 120, "read-back passive != 120"
rec2 = dict(rec, enabled_before=enabled_before, backup=bak.name)
pathlib.Path("/opt/z2m/data/ranr-031-record.json").write_text(json.dumps(rec2))
print(f"APPLIED: was={rec['was']} keep={rec['keep']} buttons={rec['buttons']} seen_added={rec['last_seen_added']} enabled_before={enabled_before} backup={bak.name}")
P031PY
)
echo "$RESULT"
case "$RESULT" in
  APPLIED:*)
    cp "$ROOTFS/opt/z2m/data/ranr-031-record.json" "$HOME/puller/031-record.json" 2>/dev/null
    export SVDIR="$PREFIX/var/service" LOGDIR="$PREFIX/var/log"
    timeout 240 sv restart z2m; echo "sv restart rc=$?"
    TOK=$(cat "$ROOTFS/opt/haconfig/ranr_ha_backup/token" 2>/dev/null)
    BACK="NO"
    for i in $(seq 1 18); do
      sleep 20
      ST=$(curl -s -m 15 -H "Authorization: Bearer $TOK" "http://127.0.0.1:8123/api/states/binary_sensor.zigbee2mqtt_bridge_connection_state" 2>/dev/null | grep -o '"state": *"on"' | head -1)
      if [ -n "$ST" ]; then BACK="YES"; break; fi
    done
    puller_report "031-avail120" "$RESULT bridge back: $BACK (undo: restore backup + record in puller/031-record.json)" "$SELF_SHA"
    ;;
  *)
    puller_report "031-avail120" "$RESULT" "$SELF_SHA"
    ;;
esac
echo "package 031 done"
