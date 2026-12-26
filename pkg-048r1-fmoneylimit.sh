#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 048r1-fmoneylimit: bills and debts feeds go Stale after 6 hours (was 26), like balances.
# Changes the two limits in package 048's template, /config/custom_templates/ranr_f_money.jinja, and nothing else.
# Keeps a copy of the old file in ranr_backup, reloads custom templates (NO restart) and waits until the three feed
# sensors themselves say limit_min 360. Puts the old file back if they do not. Self-contained. Carries no value.
# Source and notes: RANR repo, muse/workers/code/outbox/0092-fmoneylimit.md.
# In Termux on the phone:  bash ~/puller/work/pkg-048r1-fmoneylimit.sh [check|rollback]
{
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-048r1-fmoneylimit.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-048r1-fmoneylimit"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/048r1-fmoneylimit.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
abort() {
  puller_report "048r1-fmoneylimit" "ABORT: cannot write the stage folder; nothing changed" "$SELF_SHA"
  exit 1
}
mkdir -p "$STAGE" || abort
cat > "$STAGE/fmoneylimit.py.$$" <<'RANR_EOF' && mv "$STAGE/fmoneylimit.py.$$" "$STAGE/fmoneylimit.py" || abort
#!/usr/bin/env python3
"""RANR Phoenix package 048r1-fmoneylimit: the bills and debts feeds go Stale after 6 hours, like balances.
Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python fmoneylimit.py [--config /opt/haconfig] [--check | --rollback]

install     only if the installed template is exactly package 048's: copies it into ranr_backup, changes the two
            limits (and the comment that named the old one), reloads custom templates and waits until HA's three
            feed sensors themselves say 360. Anything wrong puts the old template back.
--check     reads only: the file and the three sensors.
--rollback  puts 048's template back, byte for byte.

It never restarts, never deletes, never touches another file and never prints a token or a value. Lines before the
last one are diagnostics; the last line is `RESULT: ...`.
"""
import argparse
import asyncio
import datetime as dt
import hashlib
import json
import os
import pathlib
import sys
import time
import urllib.request

LABEL = "048r1-fmoneylimit"
REL = "custom_templates/ranr_f_money.jinja"
OLD_SHA = "6a03085e77da288acc0c7757da64a85f736c6adcf8a2af6a394c0059e1340cd9"   # as package 048 installed it
NEW_SHA = "89d58057594a062934fef860d2b8b1515e0c7e300d6ec9b309cf2ea15f50c76d"
EDITS = ((b"'bills': {'limit': 1560,", b"'bills': {'limit': 360,"),
         (b"'debts': {'limit': 1560,", b"'debts': {'limit': 360,"),
         (b"run inside 26 h", b"run inside 6 h"))                              # the comment above the limits
UNITS = ("balances", "bills", "debts")
LIMIT = 360
STATES = ("Live", "Stale", "No feed", "Error")
STANDIN = "input_text.ranr_s0a_standin"
FEEDS = [f"sensor.ranr_feed_{u}" for u in UNITS]
READOUTS = [f"sensor.ranr_money_{u}" for u in UNITS]
WAIT_S = 150                                  # the sensors re-render at least once a minute
DIAG = f"diag=work/{LABEL}.diag"


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something is wrong after the change: put the old file back."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = [urllib.request.ProxyHandler({})] if self.url.startswith("http://127.0.0.1") else []
        self.open = urllib.request.build_opener(*handlers).open

    def req(self, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        headers = {"Authorization": "Bearer " + self.token, "Content-Type": "application/json"}
        with self.open(urllib.request.Request(self.url + path, data=data, headers=headers), timeout=120) as r:
            return json.loads(r.read() or b"null")

    def states(self) -> dict:
        return {s["entity_id"]: s for s in self.req("/api/states")}

    def call(self, domain, service, data=None):
        return self.req(f"/api/services/{domain}/{service}", data or {})

    def log_rows(self) -> list:
        import aiohttp

        async def go():
            async with aiohttp.ClientSession(trust_env=False) as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=0) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    await sock.send_json({"id": 1, "type": "system_log/list"})
                    while True:
                        reply = await sock.receive_json()
                        if reply.get("id") == 1 and reply.get("type") == "result":
                            return reply["result"]

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())


def log_errors(ha, since: float) -> str:
    """LOGERR: errors since the change that name this feed. HA keeps at most 50 rows, so a full log cannot prove
    there were none: then the count carries a +. Only "0" is clean."""
    words = ("ranr_f_money", "ranr_money_", *(f"ranr_feed_{u}" for u in UNITS))
    try:
        rows = ha.log_rows()
        ours = 0
        for r in rows:
            blob = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since and any(w in blob for w in words):
                ours += 1
                diag("logerr", str(r.get("name"))[:60])      # the name only: a message could quote a value
        return f"{ours}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


# ------------------------------------------------------------------------------------------ the file
def swap(data: bytes, pairs) -> bytes:
    for old, new in pairs:
        if data.count(old) != 1:
            raise Refused("the template does not hold the expected text")
        data = data.replace(old, new)
    return data


def read_template(cfg: pathlib.Path) -> tuple:
    """(bytes, "old" | "new" | "other" | "missing")"""
    path = cfg / REL
    if not path.is_file():
        return b"", "missing"
    data = path.read_bytes()
    return data, {OLD_SHA: "old", NEW_SHA: "new"}.get(sha(data), "other")


def write_template(cfg: pathlib.Path, data: bytes) -> None:
    """Written beside, then renamed: HA never reads half a file."""
    path = cfg / REL
    tmp = path.with_name(path.name + ".tmp")        # not *.jinja, so HA never loads it
    tmp.write_bytes(data)
    tmp.chmod(0o644)
    os.replace(tmp, path)


def keep_copy(cfg: pathlib.Path, data: bytes) -> None:
    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    dest = cfg / "ranr_backup" / f"{LABEL}-{stamp}" / REL
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    if dest.read_bytes() != data:
        raise Refused("the copy of the old template did not read back")


# ------------------------------------------------------------------------------------------ what HA says
def number(value):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return None


def look(states: dict, limit: int) -> tuple:
    """(limits, feeds, problems) as HA shows them now; limit is what bills and debts must say."""
    limits, feeds, problems = {}, {}, []
    now = time.time()
    for unit in UNITS:
        s = states.get(f"sensor.ranr_feed_{unit}") or {}
        state = s.get("state")
        limits[unit] = number(s.get("attributes", {}).get("limit_min"))
        feeds[unit] = state if state in STATES else "?"
        want = 360 if unit == "balances" else limit
        if limits[unit] != want:
            problems.append(f"{unit} limit")
        if feeds[unit] == "?":
            problems.append(f"{unit} state")
        readout = (states.get(f"sensor.ranr_money_{unit}") or {}).get("state")
        if state != "Live" and readout != "no feed":
            problems.append(f"{unit} not Live but shows a value")
        stamp = number((states.get(f"input_number.ranr_f_{unit}") or {}).get("state"))
        # two minutes of grace for the once-a-minute render
        if state == "Live" and (stamp is None or now - stamp > want * 60 + 120):
            problems.append(f"{unit} Live but too old")
    return limits, feeds, problems


def words(limits: dict, feeds: dict) -> str:
    return ("limit_min " + " ".join(f"{u}={limits[u]}" for u in UNITS)
            + " feeds=" + ",".join(feeds[u] for u in UNITS))


def wait_for(ha, limit: int) -> tuple:
    """Reload, ask HA to re-render, and wait until the sensors themselves show the limit."""
    ha.call("homeassistant", "reload_custom_templates")
    end = time.time() + WAIT_S
    while True:
        ha.call("homeassistant", "update_entity", {"entity_id": FEEDS + READOUTS})
        time.sleep(2)
        limits, feeds, problems = look(ha.states(), limit)
        if not problems:
            return limits, feeds
        if time.time() > end:
            diag("not proven", *problems, words(limits, feeds))
            raise Undo(problems[0])


def standin(states: dict) -> None:
    """S0a's test stand-in swaps in its own limit, so nothing could be proven while it is on a money feed."""
    unit = (states.get(STANDIN) or {}).get("state")
    if unit in UNITS:
        raise Refused(f"the S0a stand-in is on for {unit}")


# ------------------------------------------------------------------------------------------ the three modes
def install(cfg: pathlib.Path, ha) -> str:
    data, which = read_template(cfg)
    if which == "missing":
        raise Refused("048's template is not there")
    if which == "other":
        diag("template sha", sha(data))
        raise Refused("the template is not the reviewed 048 file")
    states = ha.states()
    missing = [e for e in FEEDS + READOUTS if e not in states]
    if missing:
        diag("missing", *missing)
        raise Refused(f"048's sensors are not all there ({len(missing)} missing)")
    standin(states)
    new = data
    if which == "old":
        new = swap(data, EDITS)
        if sha(new) != NEW_SHA:
            raise Refused("the change does not give the reviewed file")
        keep_copy(cfg, data)
    since = time.time()
    try:
        if which == "old":
            write_template(cfg, new)
        limits, feeds = wait_for(ha, LIMIT)
        logerr = log_errors(ha, since)
    except BaseException as e:
        why = str(e) if isinstance(e, Undo) else type(e).__name__[:40]
        if which != "old":
            return f"{LABEL} CHECK: {why}; file already new, left as is; {DIAG}"
        write_template(cfg, data)
        try:
            ha.call("homeassistant", "reload_custom_templates")
        except Exception as again:
            diag("reload after undo", type(again).__name__)
            return f"{LABEL} UNDONE: {why}; old file back, reload FAILED; {DIAG}"
        return f"{LABEL} UNDONE: {why}; old file back; {DIAG}"
    verdict = "OK" if logerr == "0" else "CHECK"
    file = "changed" if which == "old" else "already-new"
    return f"{LABEL} {verdict} LOGERR={logerr} {words(limits, feeds)} file={file}; {DIAG}"


def check(cfg: pathlib.Path, ha) -> str:
    _, which = read_template(cfg)
    limits, feeds, problems = look(ha.states(), LIMIT)
    if problems:
        diag("problems", *problems)
    verdict = "CHECK OK" if which == "new" and not problems else "CHECK FAILED"
    return f"{LABEL} {verdict} {words(limits, feeds)} file={which}; {DIAG}"


def rollback(cfg: pathlib.Path, ha) -> str:
    data, which = read_template(cfg)
    if which == "old":
        return f"{LABEL} NOTHING TO ROLL BACK"
    if which != "new":
        raise Refused(f"the template is {which}, not this package's file")
    old = swap(data, tuple((new, was) for was, new in EDITS))
    if sha(old) != OLD_SHA:
        raise Refused("the way back does not give 048's file")
    write_template(cfg, old)
    reloaded = "no"
    if ha is not None:
        try:
            ha.call("homeassistant", "reload_custom_templates")
            reloaded = "yes"
        except Exception as e:
            diag("reload", type(e).__name__)
    return f"{LABEL} ROLLED BACK file=048 reloaded={reloaded}"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    diag("run", dt.datetime.now(dt.timezone.utc).isoformat(), "mode",
         "rollback" if args.rollback else "check" if args.check else "install")
    try:
        ha = HA(args.url, token) if token else None
        if args.rollback:                                    # works without Home Assistant
            result = rollback(cfg, ha)
        else:
            if ha is None:
                raise Refused("no local HA token")
            try:
                ha.req("/api/")
            except Exception:
                raise Refused("the local HA API did not answer")
            result = (check if args.check else install)(cfg, ha)
    except Refused as e:
        result, code = f"{LABEL} STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                   # type only: a message could quote a config
        result, code = f"{LABEL} FAILED: {type(e).__name__}; {DIAG}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    raise SystemExit(main())
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
# a stuck run must never block the packages behind it: give up after 10 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 600 proot-distro login debian -- /opt/havenv312/bin/python \
  "$GUEST_STAGE/fmoneylimit.py" --config /opt/haconfig $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 048r1-fmoneylimit FAILED: no result line (stopped or timed out); run check" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "048r1-fmoneylimit" "$LAST" "$SELF_SHA"
echo "package 048r1-fmoneylimit done"
exit 0
}
