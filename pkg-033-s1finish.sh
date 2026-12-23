#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 033-s1finish: finish S1 through Home Assistant's local API on the phone.
# One NSW Fire Danger setup try (area 4), the two dashboard card resources, and read-only checks. Restarts
# nothing, edits no file in /config, touches no Zigbee2MQTT. A fire entry that gives no values is deleted.
# Source and notes: RANR repo, muse/workers/code/outbox/0033-s1-finish.md.
# Undo, in Termux on the phone:  bash ~/puller/work/pkg-033-s1finish.sh rollback
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-033-s1finish.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-s1finish"
STAGE="$ROOTFS$GUEST_STAGE"
MODE=""; [ "$1" = "rollback" ] && MODE="--rollback"
if ! mkdir -p "$STAGE"; then
  puller_report "033-s1finish" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/finish.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Package 033: finish S1 from the phone, against Home Assistant's own local API.

    printf %s "$TOKEN" | /opt/havenv312/bin/python finish.py [--config /opt/haconfig] [--rollback]

Does what the cloud helper cannot: one NSW Fire Danger setup try, the two card resources, and it reads the
template checks, the BOM fire sensor, the S0a template hash and the system log. It restarts nothing and edits
no file in /config. The only things it can create are one config entry and two dashboard resources; a fire
entry that gives no values is deleted again. The token comes on stdin and is never printed.
The last line is RESULT: <short text>.
"""
import argparse
import asyncio
import hashlib
import json
import pathlib
import re
import sys
import time

import aiohttp

DOMAIN = "nsw_fire_danger"
AREA = "4"  # Greater Sydney Region
S0A_SHA = "1ab6f1221506ae736593f5fce3e5da0ed9df57eead3c9bb2a14ffbe3b330eca2"  # ranr_s0a.jinja as 032 leaves it
CARDS = ("/local/community/lovelace-auto-entities/auto-entities.js?v=1.16.1",
         "/local/community/battery-state-card/battery-state-card.js?v=4.4.0")
TEMPLATES = (
    ("{% from 'easy_time.jinja' import easy_time %}{{ easy_time(now() - timedelta(hours=2, minutes=1)) }}",
     "2 hours"),
    ("{% from 'relative_time_plus.jinja' import relative_time_plus %}"
     "{{ relative_time_plus(now() + timedelta(days=3, minutes=5)) }}", "3 days"),
)
LOG_WORDS = ("battery_notes", "waste_collection_schedule", "date_countdown", "python_script", "easy_time",
             "relative_time_plus", "nsw_fire_danger", "auto-entities", "battery-state-card", "custom_templates")
NO_VALUE = (None, "", "unavailable", "unknown", "None")
WAIT = 90  # seconds for the fire sensors to show values (--wait)


class HA:
    def __init__(self, session, base, token):
        self.s, self.base, self.token, self.ws, self.n = session, base, token, None, 0
        self.auth = {"Authorization": "Bearer " + token}

    async def rest(self, method, path, body=None):
        async with self.s.request(method, self.base + path, headers=self.auth, json=body) as r:
            text = await r.text()
            try:
                return r.status, json.loads(text)
            except ValueError:
                return r.status, text

    async def connect(self):
        self.ws = await self.s.ws_connect(self.base + "/api/websocket", max_msg_size=0)
        await self.ws.receive_json()
        await self.ws.send_json({"type": "auth", "access_token": self.token})
        return (await self.ws.receive_json()).get("type") == "auth_ok"

    async def call(self, **msg):
        self.n += 1
        await self.ws.send_json({"id": self.n, **msg})
        while True:
            r = await self.ws.receive_json()
            if r.get("id") == self.n and r.get("type") == "result":
                return r


async def entries(ha):
    status, body = await ha.rest("GET", f"/api/config/config_entries/entry?domain={DOMAIN}")
    if status != 200 or not isinstance(body, list):
        raise RuntimeError(f"entry list http{status}")
    return body


async def fire_sensors(ha):
    status, states = await ha.rest("GET", "/api/states")
    if status != 200:
        raise RuntimeError(f"states http{status}")
    return {s["entity_id"]: s for s in states if s["entity_id"].startswith(f"sensor.{DOMAIN}_")}


def summary(sensors):
    good = sum(1 for s in sensors.values() if s["state"] not in NO_VALUE)
    today = next((s for e, s in sensors.items() if e.endswith("_rating_today")), None)
    ban = next((s for e, s in sensors.items() if e.endswith("_total_fire_ban_today")), None)
    ok = bool(today and ban and today["state"] not in NO_VALUE and ban["state"] not in NO_VALUE
              and len(sensors) >= 8)
    rating = today["state"][:14] if today else "-"
    stamp = str((today or {}).get("attributes", {}).get("last_updated") or "")[5:16] or "-"
    return ok, f"{good}/{len(sensors)} {rating} upd={stamp}"


async def why_not(ha, since):
    """The reason the setup form said cannot_connect, from the lines the integration logged."""
    reply = await ha.call(type="system_log/list")
    rows = sorted((e for e in reply.get("result") or []
                   if DOMAIN in e.get("name", "") and e.get("timestamp", 0) >= since),
                  key=lambda e: e["timestamp"], reverse=True)  # newest first
    for line in (m for e in rows for m in reversed(e.get("message", []))):
        found = re.search(r"API returned status (\d+)", line)
        if found:
            return "refused http" + found.group(1)
        if line.startswith("Timeout connecting"):
            return "net-fault timeout"
        if line.startswith("ClientError connecting"):
            return "net-fault client-error"
        if "No fire weather areas" in line:
            return "bad-feed no-areas"
    return "noconnect reason-unread"


async def remove_entry(ha, entry_id):
    await ha.rest("DELETE", f"/api/config/config_entries/entry/{entry_id}")
    return all(e["entry_id"] != entry_id for e in await entries(ha))


async def check_new_entry(ha, entry_id, made):
    """A fire entry this run made: keep it only if the sensors show values; otherwise delete it."""
    made["entry_id"] = entry_id
    text = "no-values"
    try:
        deadline = time.monotonic() + WAIT
        while True:
            ok, text = summary(await fire_sensors(ha))
            if ok:
                return "ok " + text
            if time.monotonic() > deadline:
                break
            await asyncio.sleep(3)
    except Exception as err:  # anything unread counts as not proven
        text = type(err).__name__
    if await remove_entry(ha, entry_id):
        del made["entry_id"]
        return f"undone, connected but {text}"
    return f"FAILED-UNDO entry left, {text}"


async def fire(ha, cfg, made):
    have = await entries(ha)
    if have:  # never touch an entry this run did not make
        ok, text = summary(await fire_sensors(ha))
        return f"had {'ok' if ok else 'NOT-OK'} {text} {have[0].get('state')}"
    if not (cfg / "custom_components" / DOMAIN / "manifest.json").is_file():
        return "nofiles"
    status, form = await ha.rest("POST", "/api/config/config_entries/flow", {"handler": DOMAIN})
    if status != 200 or form.get("type") != "form" or form.get("step_id") != "user":
        return f"noflow http{status}"
    flow = form["flow_id"]
    since = time.time()  # HA runs on this same clock
    try:
        status, result = await ha.rest("POST", f"/api/config/config_entries/flow/{flow}", {"area": AREA})
    except Exception as err:  # no answer: see whether it was made anyway
        now = await entries(ha)
        if now:
            return await check_new_entry(ha, now[0]["entry_id"], made)
        await ha.rest("DELETE", f"/api/config/config_entries/flow/{flow}")
        return f"noanswer {type(err).__name__}"
    kind = result.get("type") if isinstance(result, dict) else None
    if kind == "create_entry":
        return await check_new_entry(ha, result["result"]["entry_id"], made)
    text = f"noflow http{status} {kind}"
    if kind == "form" and (result.get("errors") or {}).get("base") == "cannot_connect":
        text = await why_not(ha, since)
    await ha.rest("DELETE", f"/api/config/config_entries/flow/{flow}")
    return text


async def cards(ha, made):
    listed = await ha.call(type="lovelace/resources")
    if not listed.get("success"):
        return "FAIL list"
    have = [r["url"] for r in listed["result"]]
    added = 0
    for url in CARDS:
        async with ha.s.get(ha.base + url) as r:
            if r.status != 200:
                return f"FAIL file http{r.status}"
        if url in have:
            continue
        if any(u.split("?")[0] == url.split("?")[0] for u in have):
            return "FAIL other-version-listed"
        reply = await ha.call(type="lovelace/resources/create", res_type="module", url=url)
        if not reply.get("success"):
            return f"FAIL add {reply.get('error', {}).get('code')}"
        made.setdefault("resources", []).append(reply["result"]["id"])
        added += 1
    now = [r["url"] for r in (await ha.call(type="lovelace/resources"))["result"]]
    if not all(now.count(url) == 1 for url in CARDS):
        return "FAIL readback"
    return f"ok added={added}"


async def templates(ha):
    bad = []
    for name, (template, want) in zip(("easy", "rtp"), TEMPLATES):
        status, text = await ha.rest("POST", "/api/template", {"template": template})
        if status != 200 or want not in str(text):
            bad.append(name)
    return "FAIL " + ",".join(bad) if bad else "ok"


async def bom_fire(ha):
    status, states = await ha.rest("GET", "/api/states")
    found = [s["state"] for s in states if s["entity_id"].endswith("_fire_danger_0")
             and not s["entity_id"].startswith(f"sensor.{DOMAIN}")] if status == 200 else []
    return ",".join(found)[:20] or "none"


def tpl_hash(cfg):
    path = cfg / "custom_templates" / "ranr_s0a.jinja"
    if not path.is_file():
        return "missing"
    return "match" if hashlib.sha256(path.read_bytes()).hexdigest() == S0A_SHA else "MISMATCH"


async def log_errors(ha):
    """Errors since the restart that name a Phase 1 piece. HA keeps at most 50 lines, hence the +."""
    reply = await ha.call(type="system_log/list")
    if not reply.get("success"):
        return "unread"
    rows = reply["result"]
    hits = []
    for e in rows:
        blob = " ".join([e.get("name", ""), e.get("exception") or "", *e.get("message", [])])
        if e.get("level") in ("ERROR", "CRITICAL"):
            hits += [word for word in LOG_WORDS if word in blob][:1]
    full = "+" if len(rows) >= 50 else ""
    return f"{len(hits)}{full}" + (f"({','.join(sorted(set(hits)))[:30]})" if hits else "")


async def step(label, coro):
    try:
        text = await coro
    except Exception as err:  # one check failing must not stop the others
        text = f"ERR {type(err).__name__}"
    print(f"{label}: {text}", flush=True)
    return text


async def rollback(ha, made):
    for rid in made.pop("resources", []):
        await ha.call(type="lovelace/resources/delete", resource_id=rid)
    if "entry_id" in made and await remove_entry(ha, made["entry_id"]):
        del made["entry_id"]
    return "ROLLED BACK" if not made else "ROLLBACK INCOMPLETE"


async def run(args, token):
    cfg = pathlib.Path(args.config)
    record = pathlib.Path(args.record)
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=60)) as session:
        ha = HA(session, args.url, token)
        status, _ = await ha.rest("GET", "/api/")
        if status != 200:
            return f"S1F STOP: HA api http{status}; nothing changed"
        if not await ha.connect():
            return "S1F STOP: HA refused the token on websocket; nothing changed"
        made = json.loads(record.read_text()) if record.is_file() else {}
        if args.rollback:
            text = await rollback(ha, made)
            record.write_text(json.dumps(made))
            return "S1F " + text
        errors = await step("log before", log_errors(ha))  # before our own try adds its lines
        tried = await step("fire", fire(ha, cfg, made))
        record.write_text(json.dumps(made))
        card = await step("cards", cards(ha, made))
        record.write_text(json.dumps(made))
        tpl = await step("templates", templates(ha))
        bom = await step("bom fire", bom_fire(ha))
        sha = tpl_hash(cfg)
        print("s0a template:", sha)
        return f"S1F FIRE={tried}; CARDS={card}; TPL={tpl}; BOMFIRE={bom}; S0ASHA={sha}; LOGERR={errors}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--record", default=str(pathlib.Path(__file__).with_name("made.json")))
    ap.add_argument("--rollback", action="store_true")
    ap.add_argument("--wait", type=int, default=WAIT)
    args = ap.parse_args()
    globals()["WAIT"] = args.wait
    token = sys.stdin.read().strip()
    if not token:
        result = "S1F STOP: no local HA token on the phone; nothing changed"
    else:
        try:
            result = asyncio.run(run(args, token))
        except Exception as err:
            result = f"S1F FAILED {type(err).__name__}; check fire entry by hand"
    print("RESULT: " + result.replace('"', "'").replace("\\", "/"))


if __name__ == "__main__":
    main()
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/finish.py" \
  --config /opt/haconfig $MODE 2>&1)
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: S1F FAILED: no result line; check work/033-s1finish.out" ;;
esac
puller_report "033-s1finish" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 033 done"
