#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 068-s2bfix: device-level room fix for the 24 unassigned Stage S2b entities.
# For each entity: if it has a parent device, sets the device's area (device registry); otherwise sets the
# entity's own area (entity registry). Resolves areas by exact name from the live area registry; never creates areas.
# Skips and logs any entity whose device or entity already carries a different non-empty area.
# Backs up .storage/core.device_registry and .storage/core.entity_registry (hash-verified) before any change.
# Never restarts Home Assistant, never deletes files, changes no YAML config or dashboard.
# Source and notes: RANR repo, fleet/ha-packages/pkg-068-s2bfix/ and muse/workers/antigravity/outbox/0068-s2bfix.md.
# In Termux on the phone:  bash ~/puller/work/pkg-068-s2bfix.sh              (idempotent)
#   look only:             bash ~/puller/work/pkg-068-s2bfix.sh check
#   restore prior areas:   bash ~/puller/work/pkg-068-s2bfix.sh rollback
MODE=""
TAIL=""
case "$1" in
  "") ;;
  check) MODE="--check"; TAIL="-check" ;;
  rollback) MODE="--rollback"; TAIL="-rollback" ;;
  *) echo "usage: pkg-068-s2bfix.sh [check | rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_PATH="$HOME/puller/work/pkg-068-s2bfix.sh"
[ -f "$SELF_PATH" ] || SELF_PATH="$0"
SELF_SHA=$(sha256sum "$SELF_PATH" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-068-s2bfix"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/068-s2bfix.diag"
LIST="$HOME/puller/work/068-s2bfix-list$TAIL.txt"
mkdir -p "$HOME/puller/work"
if ! mkdir -p "$STAGE"; then
  puller_report "068-s2bfix" "STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/s2bfix.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Device-level room fix for the 24 unassigned Stage S2b entities. Runs inside Debian proot with HA's Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python s2bfix.py [--config /opt/haconfig] [--check | --rollback]

Rules enforced:
- Resolve each target area by exact name from the live area registry (config/area_registry/list). Never create areas.
- For each entity: if it has a parent device_id, set the DEVICE's area (config/device_registry/update);
  otherwise set the entity's own area_id (config/entity_registry/update).
- Skip and log any entity whose device or entity already carries a DIFFERENT non-empty area — never overwrite.
- Log EVERY entity by name on a `DIAG item ...` line with its route (device/entity) and outcome
  (set / already-correct / skipped-conflict / failed + reason; check mode adds would-set).
- Back up .storage/core.device_registry and .storage/core.entity_registry (hash-verified readback) before any write.
- Rollback restores the prior area values recorded in the backup record / diag, without clobbering later manual edits.
- Never restarts Home Assistant, never deletes files, never prints tokens.
"""
import argparse
import asyncio
import base64
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import socket
import struct
import sys
import time
import urllib.parse
import urllib.request

TAG = "068-s2bfix"
DEV_REG = ".storage/core.device_registry"
ENT_REG = ".storage/core.entity_registry"
RECORD_REL = "ranr_backup/068-s2bfix.prior.json"
DIAG_REF = f"diag=work/{TAG}.diag"
LOG_WORDS = (
    "device_registry",
    "entity_registry",
    "area_registry",
    "device registry",
    "entity registry",
    "area registry",
)
SAVE_WAIT_S = 60
FP_RE = re.compile(r"^__FP_[0-9a-f]{24}__$")


class Refused(Exception):
    """Stop before anything is changed."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def clean_tok(value) -> str:
    """Keep a diagnostic field on one line without whitespace."""
    return "_".join(str(value).split()) if value is not None else "none"


def sha_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fp(value: str) -> str:
    return "__FP_" + hashlib.sha256(value.encode("utf-8")).hexdigest()[:24] + "__"


def is_fp(value: str) -> bool:
    return bool(isinstance(value, str) and FP_RE.match(value))


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def log_item(
    entity_name: str,
    route: str,
    target_desc: str,
    prior_desc: str,
    result: str,
    device_id: str = "",
    reason: str = "",
) -> None:
    parts = [
        "item",
        clean_tok(entity_name),
        f"route={clean_tok(route)}",
    ]
    if device_id:
        parts.append(f"device={clean_tok(device_id)}")
    parts.append(f"target={clean_tok(target_desc)}")
    parts.append(f"prior={clean_tok(prior_desc)}")
    parts.append(f"result={clean_tok(result)}")
    if reason:
        parts.append(f"reason={clean_tok(reason)}")
    diag(*parts)


# ------------------------------------------------------------------------------------------ websocket fallback (stdlib)
def _ws_read_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("websocket closed")
        buf.extend(chunk)
    return bytes(buf)


def _ws_send_text(sock: socket.socket, text: str) -> None:
    payload = text.encode("utf-8")
    mask = os.urandom(4)
    header = bytearray([0x81])
    length = len(payload)
    if length < 126:
        header.append(0x80 | length)
    elif length < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", length))
    header.extend(mask)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + masked)


def _ws_recv_text(sock: socket.socket) -> str:
    fragments = bytearray()
    while True:
        b1, b2 = _ws_read_exact(sock, 2)
        fin = (b1 & 0x80) != 0
        opcode = b1 & 0x0F
        masked = (b2 & 0x80) != 0
        length = b2 & 0x7F
        if length == 126:
            length = struct.unpack("!H", _ws_read_exact(sock, 2))[0]
        elif length == 127:
            length = struct.unpack("!Q", _ws_read_exact(sock, 8))[0]
        mask_key = _ws_read_exact(sock, 4) if masked else b""
        data = _ws_read_exact(sock, length)
        if masked:
            data = bytes(b ^ mask_key[i & 3] for i, b in enumerate(data))
        if opcode == 0x8:
            raise ConnectionError("websocket close frame")
        if opcode == 0x9:  # ping -> pong
            pong = bytearray([0x8A])
            pmask = os.urandom(4)
            pong.append(0x80 | len(data))
            pong.extend(pmask)
            pong.extend(bytes(b ^ pmask[i & 3] for i, b in enumerate(data)))
            sock.sendall(bytes(pong))
            continue
        if opcode == 0xA:  # pong
            continue
        fragments.extend(data)
        if fin:
            return fragments.decode("utf-8")


def _ws_session_stdlib(url: str, token: str, messages: list, each=None) -> list:
    parsed = urllib.parse.urlparse(url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    path = (parsed.path.rstrip("/") or "") + "/api/websocket"
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    with socket.create_connection((host, port), timeout=60) as sock:
        sock.settimeout(60)
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        sock.sendall(req.encode("ascii"))
        head = bytearray()
        while b"\r\n\r\n" not in head:
            chunk = sock.recv(1)
            if not chunk:
                raise ConnectionError("websocket handshake EOF")
            head.extend(chunk)
        status_line = head.split(b"\r\n", 1)[0].decode("ascii", errors="replace")
        if " 101 " not in status_line:
            raise ConnectionError(f"websocket handshake failed ({status_line})")
        _ws_recv_text(sock)  # auth_required
        _ws_send_text(sock, json.dumps({"type": "auth", "access_token": token}))
        auth_reply = json.loads(_ws_recv_text(sock))
        if auth_reply.get("type") != "auth_ok":
            raise ConnectionError("websocket auth")
        out = []
        for n, message in enumerate(messages, 1):
            _ws_send_text(sock, json.dumps({"id": n, **message}))
            while True:
                reply = json.loads(_ws_recv_text(sock))
                if reply.get("id") == n and reply.get("type") == "result":
                    break
            ok = bool(reply.get("success"))
            err = reply.get("error") or {}
            code = str(err.get("code") or "error")[:40]
            out.append((ok, reply.get("result") if ok else code))
            if each:
                each(n - 1, *out[-1])
        return out


# ------------------------------------------------------------------------------------------ HA client
class HA:
    changed_one = False

    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def get(self, path: str):
        request = urllib.request.Request(
            self.url + path,
            headers={"Authorization": "Bearer " + self.token},
        )
        with self.open(request, timeout=60) as r:
            return json.loads(r.read() or b"null")

    def session(self, messages: list, each=None) -> list:
        """Run one websocket session. Uses aiohttp (HA's own venv) with a stdlib fallback for local tests."""
        try:
            import aiohttp
        except ImportError:
            return _ws_session_stdlib(self.url, self.token, messages, each=each)

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(
                    self.url.replace("http", "ws", 1) + "/api/websocket",
                    max_msg_size=64 * 1024 * 1024,
                ) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    out = []
                    for n, message in enumerate(messages, 1):
                        await sock.send_json({"id": n, **message})
                        while True:
                            reply = await asyncio.wait_for(sock.receive_json(), 60)
                            if reply.get("id") == n and reply.get("type") == "result":
                                break
                        ok = bool(reply.get("success"))
                        err = reply.get("error") or {}
                        code = str(err.get("code") or "error")[:40]
                        out.append((ok, reply.get("result") if ok else code))
                        if each:
                            each(n - 1, *out[-1])
                    return out

        async def bounded():
            return await asyncio.wait_for(go(), 600)

        return asyncio.run(bounded())

    def ws(self, kind: str, **fields):
        ok, value = self.session([{"type": kind, **fields}])[0]
        if not ok:
            raise Refused(f"HA refused {kind} ({value})")
        return value

    def need_admin(self) -> None:
        user = self.ws("auth/current_user") or {}
        if not user.get("is_admin"):
            raise Refused("the local token is not an administrator's")


# ------------------------------------------------------------------------------------------ storage & backup
def read_storage_registries(cfg: pathlib.Path):
    """Read and validate .storage/core.device_registry and .storage/core.entity_registry raw bytes."""
    results = {}
    for rel, key in ((DEV_REG, "devices"), (ENT_REG, "entities")):
        path = cfg / rel
        try:
            raw = path.read_bytes()
            parsed = json.loads(raw)
            rows = parsed["data"][key]
            if not isinstance(rows, list):
                raise TypeError
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
            diag("registry-read", rel, type(e).__name__)
            raise Refused(f"could not read {rel}")
        results[rel] = raw
    return results


def backup_registries(cfg: pathlib.Path, raw_map: dict) -> pathlib.Path:
    folder = cfg / "ranr_backup" / f"{TAG}-{stamp()}"
    folder.mkdir(parents=True)
    for rel, raw in raw_map.items():
        name = pathlib.Path(rel).name
        dest = folder / name
        dest.write_bytes(raw)
        got = dest.read_bytes()
        if got != raw or sha_bytes(got) != sha_bytes(raw):
            raise Refused(f"backup verification failed for {name}")
        diag("backup", f"ranr_backup/{folder.name}/{name}", f"sha256={sha_bytes(raw)[:16]}")
    return folder


def read_saved_maps(cfg: pathlib.Path):
    dev_rows = json.loads((cfg / DEV_REG).read_bytes())["data"]["devices"]
    ent_rows = json.loads((cfg / ENT_REG).read_bytes())["data"]["entities"]
    devs = {r["id"]: (r.get("area_id") or None) for r in dev_rows if isinstance(r, dict) and "id" in r}
    ents = {r["entity_id"]: (r.get("area_id") or None) for r in ent_rows if isinstance(r, dict) and "entity_id" in r}
    return devs, ents


def saved_as(cfg: pathlib.Path, expected_devs: dict, expected_ents: dict, wait_s: float) -> bool:
    """Wait for HA to flush updated device and entity registries to disk."""
    if not expected_devs and not expected_ents:
        return True
    end = time.time() + wait_s
    while True:
        try:
            devs, ents = read_saved_maps(cfg)
            dev_ok = all(devs.get(did) == area for did, area in expected_devs.items())
            ent_ok = all(ents.get(eid) == area for eid, area in expected_ents.items())
            if dev_ok and ent_ok:
                return True
        except (OSError, ValueError, KeyError, TypeError):
            pass
        if time.time() >= end:
            return False
        time.sleep(0.5)


def load_record(path: pathlib.Path) -> list:
    if not path.is_file():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        entries = data.get("changes", []) if isinstance(data, dict) else []
        if not isinstance(entries, list):
            raise TypeError
        return entries
    except (OSError, ValueError, TypeError) as e:
        diag("record-read", type(e).__name__)
        raise Refused("could not read prior rollback record")


def save_record(path: pathlib.Path, entries: list) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".ranr-new")
    payload = {"package": TAG, "updated_at": stamp(), "changes": entries}
    tmp.write_text(json.dumps(payload, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def merge_records(earlier: list, fresh: list) -> list:
    """Preserve the earliest recorded prior_area for any (route, target_id) across re-runs."""
    by_key = {}
    for row in earlier:
        key = (row["route"], row["target_id"])
        by_key[key] = dict(row)
    for row in fresh:
        key = (row["route"], row["target_id"])
        if key in by_key:
            merged_entities = sorted(set(by_key[key].get("entities", [])) | set(row.get("entities", [])))
            by_key[key]["entities"] = merged_entities
            by_key[key]["new_area"] = row["new_area"]
        else:
            by_key[key] = dict(row)
    return [by_key[k] for k in sorted(by_key)]


def parse_prior_diag(path: pathlib.Path) -> list:
    """Fallback rollback source: parse `DIAG prior ...` lines written after the last `DIAG rollback-done`."""
    if not path or not path.is_file():
        return []
    changes = []
    for raw_line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if line.startswith("DIAG rollback-done"):
            changes = []
            continue
        if not line.startswith("DIAG prior "):
            continue
        parts = line.split()
        kv = {}
        for tok in parts[2:]:
            if "=" in tok:
                k, v = tok.split("=", 1)
                kv[k] = v
        route = kv.get("route")
        target_id = kv.get("target_id")
        if route not in ("device", "entity") or not target_id:
            continue
        prior_raw = kv.get("prior", "none")
        new_raw = kv.get("new", "none")
        entities = [e for e in kv.get("entities", "").split(",") if e]
        changes.append(
            {
                "route": route,
                "target_id": target_id,
                "prior_area": None if prior_raw == "none" else prior_raw,
                "new_area": None if new_raw == "none" else new_raw,
                "entities": entities,
            }
        )
    return merge_records([], changes)


def load_targets(path: pathlib.Path) -> list:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        pairs = data["pairs"]
        if not isinstance(pairs, list) or not pairs:
            raise ValueError("empty pairs")
        out = []
        for item in pairs:
            if not isinstance(item, list) or len(item) != 2:
                raise ValueError("bad pair")
            ent_spec, area_spec = item
            if not isinstance(ent_spec, str) or not isinstance(area_spec, str):
                raise TypeError("bad pair type")
            out.append((ent_spec, area_spec))
        return out
    except (OSError, ValueError, KeyError, TypeError) as e:
        diag("targets-read", type(e).__name__)
        raise Refused("target list could not be read")


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since this run began that touch device/entity/area registries. Only '0' is clean."""
    try:
        ok, rows = ha.session([{"type": "system_log/list"}])[0]
        if not ok or not isinstance(rows, list):
            diag("logerr-unread", str(rows)[:40])
            return "unread"
        bad = [
            r
            for r in rows
            if isinstance(r, dict)
            and r.get("level") in ("ERROR", "CRITICAL")
            and float(r.get("timestamp", 0) or 0) >= since
        ]
        ours = [
            r
            for r in bad
            if any(
                w in " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
                for w in LOG_WORDS
            )
        ]
        for r in ours:
            diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log-rows", len(rows), "errors-since-start", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


# ------------------------------------------------------------------------------------------ planning
def fetch_registries(ha: HA):
    res = ha.session(
        [
            {"type": "config/area_registry/list"},
            {"type": "config/device_registry/list"},
            {"type": "config/entity_registry/list"},
        ]
    )
    names = ("config/area_registry/list", "config/device_registry/list", "config/entity_registry/list")
    for name, (ok, val) in zip(names, res):
        if not ok or not isinstance(val, list):
            raise Refused(f"HA refused {name} ({val})")
    return res[0][1], res[1][1], res[2][1]


def plan_assignments(pairs: list, areas_list: list, devices_list: list, entities_list: list):
    """Build deterministic per-entity plan and deduplicated write queue without modifying HA."""
    area_by_name = {a["name"]: a for a in areas_list if isinstance(a, dict) and isinstance(a.get("name"), str)}
    area_by_fp = {fp(name): a for name, a in area_by_name.items()}
    dev_by_id = {d["id"]: d for d in devices_list if isinstance(d, dict) and isinstance(d.get("id"), str)}
    ent_by_id = {
        e["entity_id"]: e for e in entities_list if isinstance(e, dict) and isinstance(e.get("entity_id"), str)
    }
    ent_by_fp = {fp(eid): e for eid, e in ent_by_id.items()}

    planned_writes = {}  # (route, target_id) -> {route, target_id, prior_area, new_area, entities, target_desc}
    plan_rows = []

    for ent_spec, area_spec in pairs:
        ent = ent_by_fp.get(ent_spec) if is_fp(ent_spec) else ent_by_id.get(ent_spec)
        entity_name = ent["entity_id"] if ent else ent_spec

        area = area_by_fp.get(area_spec) if is_fp(area_spec) else area_by_name.get(area_spec)
        target_area_id = area["area_id"] if area else None
        target_area_name = area["name"] if area else area_spec
        target_desc = f"{target_area_name}({target_area_id or 'missing'})"

        if ent is None:
            reason = "not-in-entity-registry" if area else f"not-in-entity-registry;area-not-found({area_spec})"
            plan_rows.append(
                {
                    "entity_name": entity_name,
                    "route": "entity",
                    "device_id": "",
                    "target_area_id": target_area_id,
                    "target_desc": target_desc,
                    "prior_desc": "missing",
                    "status": "failed",
                    "reason": reason,
                    "write_key": None,
                }
            )
            continue

        dev_id = ent.get("device_id") or None
        ent_area = ent.get("area_id") or None

        if area is None:
            plan_rows.append(
                {
                    "entity_name": entity_name,
                    "route": "device" if dev_id else "entity",
                    "device_id": dev_id or "",
                    "target_area_id": None,
                    "target_desc": target_desc,
                    "prior_desc": ent_area or "none",
                    "status": "failed",
                    "reason": f"area-not-found({area_spec})",
                    "write_key": None,
                }
            )
            continue

        if dev_id:
            dev = dev_by_id.get(dev_id)
            if dev is None:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "device",
                        "device_id": dev_id,
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": f"ent={ent_area or 'none'},dev=missing",
                        "status": "failed",
                        "reason": f"device-not-found({dev_id})",
                        "write_key": None,
                    }
                )
                continue

            dev_area = dev.get("area_id") or None
            prior_desc = f"dev={dev_area or 'none'}" + (f",ent={ent_area}" if ent_area else "")

            if ent_area is not None and ent_area != target_area_id:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "device",
                        "device_id": dev_id,
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": prior_desc,
                        "status": "skipped-conflict",
                        "reason": f"entity-has-area({ent_area})",
                        "write_key": None,
                    }
                )
                continue

            if dev_area is not None and dev_area != target_area_id:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "device",
                        "device_id": dev_id,
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": prior_desc,
                        "status": "skipped-conflict",
                        "reason": f"device-has-area({dev_area})",
                        "write_key": None,
                    }
                )
                continue

            if dev_area == target_area_id:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "device",
                        "device_id": dev_id,
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": prior_desc,
                        "status": "already-correct",
                        "reason": "",
                        "write_key": None,
                    }
                )
                continue

            key = ("device", dev_id)
            if key in planned_writes and planned_writes[key]["new_area"] != target_area_id:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "device",
                        "device_id": dev_id,
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": prior_desc,
                        "status": "skipped-conflict",
                        "reason": f"batch-device-conflict({planned_writes[key]['new_area']})",
                        "write_key": None,
                    }
                )
                continue

            shared = key in planned_writes
            if not shared:
                planned_writes[key] = {
                    "route": "device",
                    "target_id": dev_id,
                    "prior_area": dev_area,
                    "new_area": target_area_id,
                    "entities": [],
                    "target_desc": target_desc,
                }
            planned_writes[key]["entities"].append(entity_name)
            plan_rows.append(
                {
                    "entity_name": entity_name,
                    "route": "device",
                    "device_id": dev_id,
                    "target_area_id": target_area_id,
                    "target_desc": target_desc,
                    "prior_desc": prior_desc,
                    "status": "set",
                    "reason": "shared-device" if shared else "",
                    "write_key": key,
                }
            )
        else:
            prior_desc = ent_area or "none"
            if ent_area is not None and ent_area != target_area_id:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "entity",
                        "device_id": "",
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": prior_desc,
                        "status": "skipped-conflict",
                        "reason": f"entity-has-area({ent_area})",
                        "write_key": None,
                    }
                )
                continue

            if ent_area == target_area_id:
                plan_rows.append(
                    {
                        "entity_name": entity_name,
                        "route": "entity",
                        "device_id": "",
                        "target_area_id": target_area_id,
                        "target_desc": target_desc,
                        "prior_desc": prior_desc,
                        "status": "already-correct",
                        "reason": "",
                        "write_key": None,
                    }
                )
                continue

            key = ("entity", entity_name)
            planned_writes[key] = {
                "route": "entity",
                "target_id": entity_name,
                "prior_area": ent_area,
                "new_area": target_area_id,
                "entities": [entity_name],
                "target_desc": target_desc,
            }
            plan_rows.append(
                {
                    "entity_name": entity_name,
                    "route": "entity",
                    "device_id": "",
                    "target_area_id": target_area_id,
                    "target_desc": target_desc,
                    "prior_desc": prior_desc,
                    "status": "set",
                    "reason": "",
                    "write_key": key,
                }
            )

    return plan_rows, planned_writes


# ------------------------------------------------------------------------------------------ modes
def run_check(cfg: pathlib.Path, ha: HA, pairs: list, save_wait_s: float) -> tuple:
    del cfg, save_wait_s
    areas, devices, entities = fetch_registries(ha)
    diag("registries", f"areas={len(areas)}", f"devices={len(devices)}", f"entities={len(entities)}", f"targets={len(pairs)}")
    plan_rows, planned_writes = plan_assignments(pairs, areas, devices, entities)
    diag("planned-writes", len(planned_writes))

    counts = {"would-set": 0, "already-correct": 0, "skipped-conflict": 0, "failed": 0}
    for row in plan_rows:
        status = "would-set" if row["status"] == "set" else row["status"]
        counts[status] += 1
        log_item(
            row["entity_name"],
            row["route"],
            row["target_desc"],
            row["prior_desc"],
            status,
            device_id=row["device_id"],
            reason=row["reason"],
        )

    line = (
        f"CHECK-ONLY would_set={counts['would-set']} already={counts['already-correct']} "
        f"skipped={counts['skipped-conflict']} failed={counts['failed']} {DIAG_REF}"
    )
    return line, 0 if counts["failed"] == 0 else 1


def run_install(cfg: pathlib.Path, ha: HA, pairs: list, save_wait_s: float) -> tuple:
    since = time.time()
    ha.need_admin()
    raw_registries = read_storage_registries(cfg)
    areas, devices, entities = fetch_registries(ha)
    diag("registries", f"areas={len(areas)}", f"devices={len(devices)}", f"entities={len(entities)}", f"targets={len(pairs)}")

    plan_rows, planned_writes = plan_assignments(pairs, areas, devices, entities)
    write_list = list(planned_writes.values())
    diag("planned-writes", len(write_list))

    record_path = cfg / RECORD_REL
    earlier_records = load_record(record_path)

    if write_list:
        backup_registries(cfg, raw_registries)
        save_record(record_path, merge_records(earlier_records, write_list))

    # Execute updates in one websocket session
    ws_outcomes = {}  # (route, target_id) -> (ok, code)
    if write_list:
        messages = []
        for w in write_list:
            if w["route"] == "device":
                messages.append(
                    {
                        "type": "config/device_registry/update",
                        "device_id": w["target_id"],
                        "area_id": w["new_area"],
                    }
                )
            else:
                messages.append(
                    {
                        "type": "config/entity_registry/update",
                        "entity_id": w["target_id"],
                        "area_id": w["new_area"],
                    }
                )

        def on_each(idx, ok, value):
            w = write_list[idx]
            key = (w["route"], w["target_id"])
            ws_outcomes[key] = (ok, "" if ok else str(value))
            if ok:
                ha.changed_one = True

        ha.session(messages, each=on_each)

    # Read back live registries and verify every write stuck
    problems = []
    if write_list:
        _, after_devs_list, after_ents_list = fetch_registries(ha)
        after_devs = {d["id"]: (d.get("area_id") or None) for d in after_devs_list if isinstance(d, dict) and "id" in d}
        after_ents = {
            e["entity_id"]: (e.get("area_id") or None)
            for e in after_ents_list
            if isinstance(e, dict) and "entity_id" in e
        }
    else:
        after_devs = {d["id"]: (d.get("area_id") or None) for d in devices if isinstance(d, dict) and "id" in d}
        after_ents = {
            e["entity_id"]: (e.get("area_id") or None)
            for e in entities
            if isinstance(e, dict) and "entity_id" in e
        }

    verified_writes = []
    write_status = {}  # key -> ("set", "") | ("failed", reason)
    expected_dev_disk = {}
    expected_ent_disk = {}

    for w in write_list:
        key = (w["route"], w["target_id"])
        ok, err = ws_outcomes.get(key, (False, "no-reply"))
        if not ok:
            write_status[key] = ("failed", f"ws-error({err})")
            continue
        live_val = after_devs.get(w["target_id"]) if w["route"] == "device" else after_ents.get(w["target_id"])
        if live_val != w["new_area"]:
            write_status[key] = ("failed", f"readback-mismatch(got={live_val or 'none'})")
            continue
        write_status[key] = ("set", "")
        verified_writes.append(w)
        if w["route"] == "device":
            expected_dev_disk[w["target_id"]] = w["new_area"]
        else:
            expected_ent_disk[w["target_id"]] = w["new_area"]

    if write_list:
        save_record(record_path, merge_records(earlier_records, verified_writes))
        for w in verified_writes:
            diag(
                "prior",
                f"route={w['route']}",
                f"target_id={clean_tok(w['target_id'])}",
                f"prior={clean_tok(w['prior_area'])}",
                f"new={clean_tok(w['new_area'])}",
                f"entities={','.join(clean_tok(e) for e in w['entities'])}",
            )

    if verified_writes and not saved_as(cfg, expected_dev_disk, expected_ent_disk, save_wait_s):
        problems.append("not-saved-yet")

    # Log every entity by name and tally counts
    counts = {"set": 0, "already-correct": 0, "skipped-conflict": 0, "failed": 0}
    for row in plan_rows:
        status = row["status"]
        reason = row["reason"]
        if row["write_key"] is not None:
            w_stat, w_reason = write_status[row["write_key"]]
            status = w_stat
            if w_stat == "failed":
                reason = w_reason
        counts[status] += 1
        log_item(
            row["entity_name"],
            row["route"],
            row["target_desc"],
            row["prior_desc"],
            status,
            device_id=row["device_id"],
            reason=reason,
        )

    logerr = log_errors(ha, since)
    clean = counts["failed"] == 0 and not problems and logerr == "0"
    if clean:
        line = (
            f"OK LOGERR=0 set={counts['set']} already={counts['already-correct']} "
            f"skipped={counts['skipped-conflict']} failed=0"
        )
        return line, 0

    suffix = f" {','.join(problems)}" if problems else ""
    line = (
        f"FAILED LOGERR={logerr} set={counts['set']} already={counts['already-correct']} "
        f"skipped={counts['skipped-conflict']} failed={counts['failed']}{suffix} {DIAG_REF}"
    )
    return line, 1


def run_rollback(cfg: pathlib.Path, ha: HA, prior_diag: pathlib.Path, save_wait_s: float) -> tuple:
    since = time.time()
    ha.need_admin()
    record_path = cfg / RECORD_REL
    entries = load_record(record_path)
    source = "record"
    if not entries and prior_diag is not None:
        entries = parse_prior_diag(prior_diag)
        source = "diag"
    if not entries:
        return "NOTHING TO ROLL BACK", 0

    diag("rollback-source", source, f"targets={len(entries)}")
    _, devices, entities = fetch_registries(ha)
    cur_devs = {d["id"]: (d.get("area_id") or None) for d in devices if isinstance(d, dict) and "id" in d}
    cur_ents = {
        e["entity_id"]: (e.get("area_id") or None) for e in entities if isinstance(e, dict) and "entity_id" in e
    }

    todo = []
    pre_status = {}  # (route, target_id) -> (status, reason)
    for row in entries:
        key = (row["route"], row["target_id"])
        cur_map = cur_devs if row["route"] == "device" else cur_ents
        if row["target_id"] not in cur_map:
            pre_status[key] = ("failed", "target-missing")
            continue
        cur = cur_map[row["target_id"]]
        if cur == row["prior_area"]:
            pre_status[key] = ("already-prior", "")
            continue
        if cur != row["new_area"]:
            pre_status[key] = ("skipped-changed-since", f"current={cur or 'none'},recorded={row['new_area'] or 'none'}")
            continue
        todo.append(row)

    ws_outcomes = {}
    if todo:
        messages = []
        for row in todo:
            if row["route"] == "device":
                messages.append(
                    {
                        "type": "config/device_registry/update",
                        "device_id": row["target_id"],
                        "area_id": row["prior_area"],
                    }
                )
            else:
                messages.append(
                    {
                        "type": "config/entity_registry/update",
                        "entity_id": row["target_id"],
                        "area_id": row["prior_area"],
                    }
                )

        def on_each(idx, ok, value):
            row = todo[idx]
            key = (row["route"], row["target_id"])
            ws_outcomes[key] = (ok, "" if ok else str(value))
            if ok:
                ha.changed_one = True

        ha.session(messages, each=on_each)

    if todo:
        _, after_devs_list, after_ents_list = fetch_registries(ha)
        after_devs = {d["id"]: (d.get("area_id") or None) for d in after_devs_list if isinstance(d, dict) and "id" in d}
        after_ents = {
            e["entity_id"]: (e.get("area_id") or None)
            for e in after_ents_list
            if isinstance(e, dict) and "entity_id" in e
        }
    else:
        after_devs, after_ents = cur_devs, cur_ents

    expected_dev_disk = {}
    expected_ent_disk = {}
    final_status = dict(pre_status)
    for row in todo:
        key = (row["route"], row["target_id"])
        ok, err = ws_outcomes.get(key, (False, "no-reply"))
        if not ok:
            final_status[key] = ("failed", f"ws-error({err})")
            continue
        live_val = after_devs.get(row["target_id"]) if row["route"] == "device" else after_ents.get(row["target_id"])
        if live_val != row["prior_area"]:
            final_status[key] = ("failed", f"readback-mismatch(got={live_val or 'none'})")
            continue
        final_status[key] = ("restored", "")
        if row["route"] == "device":
            expected_dev_disk[row["target_id"]] = row["prior_area"]
        else:
            expected_ent_disk[row["target_id"]] = row["prior_area"]

    problems = []
    if (expected_dev_disk or expected_ent_disk) and not saved_as(cfg, expected_dev_disk, expected_ent_disk, save_wait_s):
        problems.append("not-saved-yet")

    counts = {"restored": 0, "already-prior": 0, "skipped-changed-since": 0, "failed": 0}
    for row in entries:
        key = (row["route"], row["target_id"])
        status, reason = final_status[key]
        entities_covered = row.get("entities") or [row["target_id"]]
        for ent_name in entities_covered:
            counts[status] += 1
            log_item(
                ent_name,
                row["route"],
                row["prior_area"] or "none",
                row["new_area"] or "none",
                status,
                device_id=row["target_id"] if row["route"] == "device" else "",
                reason=reason,
            )

    if counts["failed"] == 0 and not problems:
        if record_path.is_file():
            os.replace(record_path, record_path.with_name(f"{TAG}.prior.undone-{stamp()}.json"))
        diag("rollback-done", stamp())

    logerr = log_errors(ha, since)
    clean = counts["failed"] == 0 and not problems and logerr == "0"
    if clean:
        line = (
            f"ROLLED BACK LOGERR=0 restored={counts['restored']} already={counts['already-prior']} "
            f"skipped={counts['skipped-changed-since']} failed=0"
        )
        return line, 0

    suffix = f" {','.join(problems)}" if problems else ""
    line = (
        f"FAILED rollback LOGERR={logerr} restored={counts['restored']} already={counts['already-prior']} "
        f"skipped={counts['skipped-changed-since']} failed={counts['failed']}{suffix} {DIAG_REF}"
    )
    return line, 1


# ------------------------------------------------------------------------------------------ entrypoint
def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--targets", default=str(pathlib.Path(__file__).resolve().parent / "targets.json"))
    ap.add_argument("--prior-diag", default="")
    ap.add_argument("--save-wait", type=float, default=SAVE_WAIT_S)
    group = ap.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true")
    group.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)

    cfg = pathlib.Path(args.config)
    targets_path = pathlib.Path(args.targets)
    prior_diag = pathlib.Path(args.prior_diag) if args.prior_diag else None
    token = sys.stdin.read().strip()
    mode = "check" if args.check else "rollback" if args.rollback else "install"
    diag("run", stamp(), "mode", mode)

    code, ha = 0, None
    try:
        if not token:
            raise Refused("no local HA token")
        ha = HA(args.url, token)
        try:
            info = ha.get("/api/config")
        except Exception:
            raise Refused("the local HA API did not answer")
        if not isinstance(info, dict) or info.get("state") != "RUNNING" or info.get("recovery_mode") or info.get("safe_mode"):
            raise Refused("HA is not fully running (starting, recovery or safe mode)")
        if args.rollback:
            body, code = run_rollback(cfg, ha, prior_diag, args.save_wait)
        else:
            pairs = load_targets(targets_path)
            if args.check:
                body, code = run_check(cfg, ha, pairs, args.save_wait)
            else:
                body, code = run_install(cfg, ha, pairs, args.save_wait)
    except Refused as e:
        if ha and ha.changed_one:
            body, code = f"FAILED: midway, {e}; run check; {DIAG_REF}", 1
        else:
            body, code = f"STOP: {e}; nothing changed; {DIAG_REF}", 1
    except Exception as e:
        body, code = f"FAILED: {type(e).__name__}; run check; {DIAG_REF}", 1

    print(f"RESULT: {TAG}: {body[:185]}", flush=True)
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
cat > "$STAGE/targets.json" <<'RANR_EOF'
{
 "package": "068-s2bfix",
 "count": 24,
 "pairs": [
  [
   "__FP_e49c491bdf8796cc28ca3ddd__",
   "__FP_181c3a7ed81e2e0bb29e80bc__"
  ],
  [
   "light.front_door_light",
   "Front"
  ],
  [
   "automation.bathroom_button_hallway_light",
   "Bathroom"
  ],
  [
   "light.bathroom_light_1",
   "Bathroom"
  ],
  [
   "light.bathroom_light_2",
   "Bathroom"
  ],
  [
   "switch.bathroom_heater_plug",
   "Bathroom"
  ],
  [
   "update.bathroom_heater_plug",
   "Bathroom"
  ],
  [
   "light.hallway_light",
   "Hallway"
  ],
  [
   "media_player.hallway_display",
   "Hallway"
  ],
  [
   "script.bedtime",
   "Hallway"
  ],
  [
   "media_player.bedroom_speaker",
   "Bedroom"
  ],
  [
   "update.bedroom_temperature",
   "Bedroom"
  ],
  [
   "light.dining_light",
   "Living area"
  ],
  [
   "light.living_area_light_1",
   "Living area"
  ],
  [
   "light.living_area_light_2",
   "Living area"
  ],
  [
   "media_player.living_area_tv",
   "Living area"
  ],
  [
   "media_player.living_room_display",
   "Living area"
  ],
  [
   "select.dining_light_color_power_on_behavior",
   "Living area"
  ],
  [
   "switch.dining_light_do_not_disturb",
   "Living area"
  ],
  [
   "update.living_area_temperature",
   "Living area"
  ],
  [
   "script.hallway_light_toggle",
   "__FP_1a027878a3f85a460ac806d6__"
  ],
  [
   "light.kitchen_light_1",
   "Kitchen"
  ],
  [
   "light.kitchen_light_2",
   "Kitchen"
  ],
  [
   "media_player.kitchen_display",
   "Kitchen"
  ]
 ]
}
RANR_EOF
EXPECT_PY="cd9007b4c07bb8c81b7f9a32188c53861e9e799dbbae0782ce31c57ad0cf0de4"
EXPECT_TGT="fc997c33e62fbcd8114ca8de230e25e1932dff62f845fa91d54cf65bef0e2589"
GOT_PY=$(sha256sum "$STAGE/s2bfix.py" 2>/dev/null | cut -d' ' -f1)
GOT_TGT=$(sha256sum "$STAGE/targets.json" 2>/dev/null | cut -d' ' -f1)
if [ "$GOT_PY" != "$EXPECT_PY" ] || [ "$GOT_TGT" != "$EXPECT_TGT" ]; then
  puller_report "068-s2bfix" "STOP: staged payload hash mismatch; nothing changed" "$SELF_SHA"; exit 1
fi
EXTRA_ARGS=()
if [ "$MODE" = "--rollback" ] && [ -s "$DIAG" ]; then
  cp "$DIAG" "$STAGE/prior.diag"
  EXTRA_ARGS+=(--prior-diag "$GUEST_STAGE/prior.diag")
fi
if [ -n "$MODE" ]; then
  EXTRA_ARGS+=("$MODE")
fi
# local HA token piped in on stdin, never on a command line or in output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# cap runtime at 15 minutes so a stuck run cannot block later packages
OUT=$(printf '%s' "$TOK" | timeout -k 30 900 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/s2bfix.py" \
  --config /opt/haconfig --targets "$GUEST_STAGE/targets.json" "${EXTRA_ARGS[@]}" 2>&1)
# full per-entity diagnostics stay on the phone; only the result line is reported to HA
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
ITEMS=$(printf '%s\n' "$OUT" | grep '^DIAG item ' | sed 's/^DIAG item //')
if [ -n "$ITEMS" ]; then
  { echo "068-s2bfix $(date '+%d/%m/%Y %H:%M')"; printf '%s\n' "$ITEMS"; } > "$LIST"
fi
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: 068-s2bfix: "*) BODY="${LAST#RESULT: 068-s2bfix: }" ;;
  "RESULT: "*) BODY="${LAST#RESULT: }" ;;
  *) BODY="FAILED: no result line (stopped or timed out); run check; diag=work/068-s2bfix.diag" ;;
esac
puller_report "068-s2bfix" "$BODY" "$SELF_SHA"
echo "package 068-s2bfix done"
