#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 062r1-moneyrestrict
# The RANR Home Money view shows for Raef's and Nusrat's logins only (Raef, 27/12; was any-login).
# The two logins are found by account name on the phone. STOPS, changing nothing, if either is not exactly one.
# STOPS AND STARTS Home Assistant once (sv down, read the login store, sv up). Feeds and sensors are untouched.
# Limits the Money tab AND the money card on it (so a typed address draws no money). Does not lock the sensors.
# Ends early for any reason after the stop: the any-login file is put back and HA is started again.
# Never deletes. Self-contained. Source and notes: RANR repo, muse/workers/code/outbox/0093-moneyrestrict.md
# In Termux on the phone:  bash ~/puller/work/pkg-062r1-moneyrestrict.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$0" 2>/dev/null | cut -d' ' -f1)
ID="062r1-moneyrestrict"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-$ID"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/$ID.diag"
SVC="$PREFIX/var/service/ha"
case "$1" in "" | check | rollback) WORD="$1" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "$ID" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/restrict.py" <<'RANR_EOF'
"""Package 062r1: the RANR Home Money view for two logins only (Raef Amin and Nusrat Alam).

    printf %s "$TOKEN" | python restrict.py --preflight | --apply | --verify | --check | --rollback

The shell part runs: preflight (HA up) -> `sv down` -> apply (HA down) -> `sv up` -> verify (HA up again).

Two limits are written, both in the Money view file and both for the same two logins:
  view  `visible:`              hides the Money tab from everyone else
  card  `visibility:` (user)    the money card draws nothing for anyone else who types the page's address by hand
Neither locks the money sensors: the feeds are not touched.

The two logins are found by account NAME, at install time, on the phone. Their ids are written into the installed
Money view file and nowhere else: not into a record, a report or a diagnostic line.
If either name does not match exactly one active login, nothing is changed.
Only the Money view file is edited. No feed, sensor or other view is touched. Nothing is deleted.
The last line printed is `RESULT: ...`.
"""
import argparse
import asyncio
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import socket
import sys
import time
import urllib.parse
import urllib.request
import zoneinfo

LABEL = "062r1-moneyrestrict"
NAMES = ("Raef Amin", "Nusrat Alam")
ADDRESS = "ranr-home"
DASH = "dashboards/ranr_home.yaml"
MONEY = "dashboards/ranr_home_views/40_money.yaml"
AUTH = ".storage/auth"
RECORD = "ranr_backup/062r1-moneyrestrict.installed.json"
ORIGINAL = "ranr_backup/062r1-original/40_money.yaml"
CUTOVER = "ranr_backup/cutover.installed.json"            # 062's record
LANDED = "ranr_backup/071-s2d.landed.json"                # 071's record
DASH_RECORD = "ranr_backup/dash.installed.json"           # the tab stages' record
MARK = b"path: money\n"
CARD = "custom:ranr-home-money"
CARD_MARK = b"      - type: custom:ranr-home-money\n"
TAB = "two-people"        # written into 062's record, so a later run of 062 with no word STOPs instead of reopening
LOG_WORDS = ("ranr_home", "ranr-home", "lovelace")
HERE = pathlib.Path(__file__).resolve().parent


class Refused(Exception):
    """Stop before anything is changed."""


def scrub(text: str) -> str:
    """No login id ever leaves in output. HA ids are 32 hex characters; file shas are 64 and stay."""
    return re.sub(r"(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])", "<id>", text)


def diag(*words) -> None:
    print(scrub(" ".join(["DIAG", *map(str, words)])), flush=True)


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def digest(path: pathlib.Path) -> str:
    return sha(path.read_bytes()) if path.is_file() else ""


def load_json(path: pathlib.Path, default):
    return json.loads(path.read_text()) if path.is_file() else default


def write(path: pathlib.Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".ranr-new")
    tmp.write_bytes(data)
    tmp.chmod(0o644)
    os.replace(tmp, path)


def save_json(path: pathlib.Path, data) -> None:
    write(path, json.dumps(data, indent=1).encode())


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def listening(self) -> bool:
        """Is anything on HA's port? A bare connection: an unauthorised request would count towards an IP ban."""
        where = urllib.parse.urlsplit(self.url)
        try:
            with socket.create_connection((where.hostname, where.port or 80), timeout=5):
                return True
        except OSError:
            return False

    def get(self, path):
        request = urllib.request.Request(self.url + path, headers={"Authorization": "Bearer " + self.token})
        with self.open(request, timeout=60) as r:
            return json.loads(r.read() or b"null")

    def ws(self, kind: str, **fields):
        """The result of one websocket command; Refused when HA says no."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=64 * 1024 * 1024) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    await sock.send_json({"id": 1, "type": kind, **fields})
                    while True:
                        reply = await sock.receive_json()
                        if reply.get("id") == 1 and reply.get("type") == "result":
                            return reply

        async def bounded():
            return await asyncio.wait_for(go(), 120)

        reply = asyncio.run(bounded())
        if not reply.get("success"):
            raise Refused(f"HA refused {kind} ({(reply.get('error') or {}).get('code')})")
        return reply.get("result")


# ------------------------------------------------------------------ the two logins

def plain(name) -> str:
    return " ".join(str(name or "").split()).casefold()


def match(users) -> list:
    """The ids of the logins named in NAMES, in that order. Refused unless each name is exactly one active login."""
    ids = []
    for name in NAMES:
        hits = [u.get("id") for u in users
                if not u.get("system_generated") and u.get("is_active") is True and plain(u.get("name")) == plain(name)]
        if len(hits) != 1:
            raise Refused(f"{len(hits)} active logins are named {name}, need exactly 1")
        if not re.fullmatch("[0-9a-f]{32}", str(hits[0])):
            raise Refused(f"the login id for {name} is not in HA's usual shape")
        ids.append(hits[0])
    if len(set(ids)) != len(NAMES):
        raise Refused("both names point at one login")
    return ids


def auth_users(cfg: pathlib.Path) -> list:
    """The logins in HA's own store. Read while HA is stopped; nothing is written there."""
    return json.loads((cfg / AUTH).read_text())["data"]["users"]


def restricted(original: bytes, ids) -> bytes:
    tab = "visible:\n" + "".join(f"- user: '{i}'\n" for i in ids)        # quoted: an all-digit id stays text
    card = ("        visibility:\n          - condition: user\n            users:\n"
            + "".join(f"              - '{i}'\n" for i in ids))
    return original.replace(MARK, MARK + tab.encode()).replace(CARD_MARK, CARD_MARK + card.encode())


# ------------------------------------------------------------------ the dashboard as HA serves it

def views(ha: HA) -> list:
    return ha.ws("lovelace/config", url_path=ADDRESS, force=True).get("views", [])


def money_view(vs: list) -> dict:
    found = [v for v in vs if v.get("path") == "money"]
    if len(found) != 1 or "now" not in [v.get("path") for v in vs]:
        raise Refused("RANR Home did not load with its Now and Money views")
    return found[0]


def money_card(view: dict) -> dict:
    found = []

    def walk(cards):
        for c in cards or []:
            found.extend([c] if c.get("type") == CARD else [])
            walk(c.get("cards"))

    walk(view.get("cards"))
    if len(found) != 1:
        raise Refused("the Money view does not hold exactly one money card")
    return found[0]


def limited(view: dict) -> bool:
    return "visible" in view or "visibility" in money_card(view)


def card_for(view: dict, ids) -> bool:
    rule = money_card(view).get("visibility")
    return (isinstance(rule, list) and len(rule) == 1 and rule[0].get("condition") == "user"
            and sorted(map(str, rule[0].get("users") or [])) == sorted(ids))


def others(vs: list) -> str:
    """One sha over who sees every view except Money."""
    return sha(json.dumps([[v.get("path"), v.get("visible"), v.get("subview")]
                           for v in vs if v.get("path") != "money"], sort_keys=True).encode())


def two_of(visible, ids) -> bool:
    return (isinstance(visible, list) and len(visible) == 2
            and all(isinstance(v, dict) and set(v) == {"user"} for v in visible)
            and sorted(str(v["user"]) for v in visible) == sorted(ids))


def log_errors(ha: HA, since: float) -> str:
    """Errors since the install that name this work. A full 50-row log cannot prove none: then "+"."""
    try:
        rows = ha.ws("system_log/list")
        ours = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since
                and any(w in " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
                        for w in LOG_WORDS)]
        for r in ours:
            diag("logerr", str(r.get("name"))[:60], scrub(str(r.get("message")))[:160])
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


# ------------------------------------------------------------------ records

def note(cfg: pathlib.Path, money_sha: str, tab: str) -> None:
    """Keep 071's, 062's and the tab records true when this package rewrites the Money view file."""
    dash = load_json(cfg / DASH_RECORD, None)
    if dash and MONEY in dash.get("stages", {}).get("S2d", {}).get("files", {}):
        dash["stages"]["S2d"]["files"][MONEY] = money_sha
        save_json(cfg / DASH_RECORD, dash)
    landed = load_json(cfg / LANDED, None)
    if landed and MONEY in landed.get("files", {}):
        landed["files"][MONEY] = money_sha
        save_json(cfg / LANDED, landed)
    cutover = load_json(cfg / CUTOVER, None)
    if cutover and cutover.get("sha"):
        cutover.update(money_sha=money_sha, money_tab=tab)
        save_json(cfg / CUTOVER, cutover)


def gate(cfg: pathlib.Path) -> bytes:
    """The Money view file, only if it is exactly the any-login one 062-cutover left."""
    cutover = load_json(cfg / CUTOVER, {})
    if not cutover.get("sha") or cutover.get("money_tab") != "any-login":
        raise Refused("062-cutover is not on record with the Money tab on any-login")
    if digest(cfg / MONEY) != cutover.get("money_sha"):
        raise Refused("the Money view file changed since 062-cutover")
    data = (cfg / MONEY).read_bytes()
    if data.count(MARK) != 1 or data.count(CARD_MARK) != 1 or re.search(rb"(?m)^ *(visible|visibility):", data):
        raise Refused("the Money view file is not in the any-login shape")
    return data


def put_back(cfg: pathlib.Path) -> None:
    """The any-login file and the old record entries."""
    record = load_json(cfg / RECORD, {})
    if digest(cfg / ORIGINAL) != record["orig_sha"]:
        raise Refused("the kept copy of the Money view does not match its sha")
    write(cfg / MONEY, (cfg / ORIGINAL).read_bytes())
    os.utime(cfg / DASH)                                   # HA re-reads a YAML dashboard when this time moves
    note(cfg, record["orig_sha"], "any-login")
    save_json(cfg / RECORD, {})


def in_backup_window(now: dt.datetime) -> bool:
    return dt.time(3, 25) <= now.time() <= dt.time(4, 10)


# ------------------------------------------------------------------ the five steps

def preflight(args, cfg: pathlib.Path, ha: HA) -> str:
    """Everything that can be judged with HA up, so a STOP here never costs a restart."""
    if not (ha.ws("auth/current_user") or {}).get("is_admin"):
        raise Refused("the local token is not an administrator's")
    info = ha.get("/api/config")
    if info.get("state") != "RUNNING":
        raise Refused("Home Assistant has not finished starting")
    ids = match(ha.ws("config/auth/list"))
    record = load_json(cfg / RECORD, {})
    if record.get("sha"):
        view = money_view(views(ha))
        if digest(cfg / MONEY) == record["sha"] and two_of(view.get("visible"), ids) and card_for(view, ids):
            return "OK already restricted visible=2; no restart, nothing to do"
        raise Refused("already applied but it does not read right; run rollback first")
    gate(cfg)
    loaded = views(ha)
    if limited(money_view(loaded)):
        raise Refused("the loaded Money view already has a visibility limit")
    if in_backup_window(dt.datetime.now(zoneinfo.ZoneInfo(info["time_zone"]))):
        raise Refused("backup window 03:25-04:10, run it again later")
    states = {s["entity_id"]: s["state"] for s in ha.get("/api/states")}
    if states.get("sensor.backup_backup_manager_state", "idle") != "idle":
        raise Refused("a backup is running, run it again later")
    save_json(HERE / "before.json", {"others": others(loaded)})
    return "PREFLIGHT OK"


def apply(args, cfg: pathlib.Path, ha: HA) -> str:
    if ha.listening():
        raise Refused("Home Assistant is still answering after sv down")
    original = gate(cfg)
    ids = match(auth_users(cfg))
    new = restricted(original, ids)
    write(cfg / ORIGINAL, original)
    # the record goes first: whatever happens next, rollback knows what to put back
    save_json(cfg / RECORD, {"sha": sha(new), "orig_sha": sha(original), "at": time.time(), "landed": False,
                             "others": load_json(HERE / "before.json", {})["others"]})
    try:
        write(cfg / MONEY, new)
        note(cfg, sha(new), TAB)
    except BaseException:
        put_back(cfg)
        raise
    return "APPLIED"


def loaded_right(cfg: pathlib.Path, ha: HA, record: dict) -> dict:
    """What HA serves now: each must be True."""
    loaded = views(ha)
    view = money_view(loaded)
    visible = view.get("visible")
    try:
        ids = match(ha.ws("config/auth/list"))
        accounts, card = two_of(visible, ids), card_for(view, ids)
    except Refused as e:
        diag("accounts", e)
        accounts = card = False
    return {"visible": isinstance(visible, list) and len(visible) == 2, "accounts": accounts, "card": card,
            "file": digest(cfg / MONEY) == record["sha"], "others": others(loaded) == record["others"]}


def wait_running(ha: HA, seconds: int) -> bool:
    end = time.time() + seconds
    while time.time() < end:
        if ha.listening():
            try:
                if ha.get("/api/config").get("state") == "RUNNING":
                    return True
            except Exception as e:
                diag("waiting", type(e).__name__)
                time.sleep(10)                             # not hammered: a bad token counts towards an IP ban
        time.sleep(3)
    return False


def verify(args, cfg: pathlib.Path, ha: HA) -> str:
    """After `sv up`. Waits for HA so the report is not lost, then proves what is served or puts the file back."""
    up = wait_running(ha, args.wait)
    record = load_json(cfg / RECORD, {})
    if not record.get("sha"):
        return "NOTHING APPLIED" + ("" if up else "; HA DID NOT COME BACK")
    if not up:
        put_back(cfg)
        return "FAILED: Home Assistant did not come back; Money view put back to any-login"
    try:
        got = loaded_right(cfg, ha, record)
    except Exception as e:
        diag("verify", type(e).__name__, e if isinstance(e, Refused) else "")
        got = {"load": False}
    bad = [k for k, v in got.items() if not v]
    if bad:
        put_back(cfg)
        return f"UNDONE: {','.join(bad)} wrong after restart; Money view put back to any-login"
    logerr = log_errors(ha, record["at"])
    verdict = "OK" if logerr == "0" else "CHECK"
    return f"{verdict} LOGERR={logerr} visible=2 accounts=match card=2 others=same; now run: check"


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("sha"):
        return "CHECK BAD: not installed"
    got = loaded_right(cfg, ha, record)
    logerr = log_errors(ha, record["at"])
    ok = all(got.values()) and logerr == "0"
    record["landed"] = ok
    save_json(cfg / RECORD, record)
    if ok:
        return "CHECK OK LOGERR=0 LANDED visible=2 accounts=match card=2 dash=loaded others=same"
    return (f"CHECK BAD LOGERR={logerr} NOT landed dash=loaded "
            + " ".join(f"{k}={'ok' if v else 'WRONG'}" for k, v in got.items()))


def rollback(args, cfg: pathlib.Path, ha: HA) -> str:
    record = load_json(cfg / RECORD, {})
    if not record.get("sha"):
        return "NOTHING TO ROLL BACK"
    if digest(cfg / MONEY) not in (record["sha"], record["orig_sha"]):
        raise Refused("rollback cannot restore: the Money view file was changed by hand")
    since = time.time()
    put_back(cfg)
    if not ha.listening():
        return "ROLLED BACK money=any-login; HA not answering, loads at its next start"
    if limited(money_view(views(ha))):
        return "FAILED: file restored but HA still serves a limit; restart HA"
    return f"ROLLED BACK LOGERR={log_errors(ha, since)} money=any-login dash=loaded"


STEPS = {"preflight": preflight, "apply": apply, "verify": verify, "check": check, "rollback": rollback}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--wait", type=int, default=420, help="seconds verify waits for HA")
    group = ap.add_mutually_exclusive_group(required=True)
    for name in STEPS:
        group.add_argument(f"--{name}", dest="step", action="store_const", const=name)
    args = ap.parse_args(argv)
    token = sys.stdin.read().strip()
    diag("run", dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ"), "step", args.step)
    code = 0
    try:
        if not token and args.step != "rollback":
            raise Refused("no local HA token")
        result = STEPS[args.step](args, pathlib.Path(args.config), HA(args.url, token))
    except Refused as e:
        result, code = f"STOP: {e}; nothing changed", 1
    except Exception as e:                                  # type only: a message could quote a login or a config
        result, code = f"FAILED: {type(e).__name__}", 1
    print(scrub(f"RESULT: {LABEL.upper()} {result}; diag=work/{LABEL}.diag")[:200], flush=True)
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

step() {   # one python step; sets LAST to its result line. A stuck step gives up after 10 minutes.
  local out
  out=$(printf '%s' "$TOK" | timeout -k 30 600 proot-distro login debian -- /opt/havenv312/bin/python \
    "$GUEST_STAGE/restrict.py" --config /opt/haconfig "--$1" 2>&1)
  printf '%s\n' "$out" >> "$DIAG"
  printf '%s\n' "$out"
  LAST=$(printf '%s\n' "$out" | tail -1)
  case "$LAST" in
    "RESULT: "*) ;;
    *) LAST="RESULT: X FAILED: $1 gave no result line (stopped or timed out); diag=work/$ID.diag" ;;
  esac
}

finish() {
  local line=${LAST#RESULT: }
  puller_report "$ID" "${line#* }" "$SELF_SHA"            # the report already starts with the package name
  echo "package $ID done"
  exit 0
}

stop_here() { LAST="RESULT: X STOP: $1; diag=work/$ID.diag"; finish; }

if [ -n "$WORD" ]; then step "$WORD"; finish; fi

step preflight                                             # with HA up: a STOP here costs no restart
case "$LAST" in *" PREFLIGHT OK;"*) ;; *) finish ;; esac

sv status "$SVC" 2>/dev/null | grep -q '^run:' || stop_here "Home Assistant is not running under sv; nothing changed"

# from here on, however this script ends: HA is started again, and an install not yet proven is undone.
# The sleeper starts HA if this script is killed outright.
nohup sh -c 'sleep 900; sv up "$1"' ranr-ha-net "$SVC" > /dev/null 2>&1 &
NET=$!
PROVEN=""
on_exit() {
  [ -n "$PROVEN" ] || step rollback > /dev/null
  sv up "$SVC" > /dev/null 2>&1
}
trap on_exit EXIT
trap 'exit 1' HUP INT TERM

if ! sv -w 90 down "$SVC" > /dev/null 2>&1; then
  sv up "$SVC" > /dev/null 2>&1
  kill "$NET" 2>/dev/null
  PROVEN=1                                                  # nothing was applied
  stop_here "Home Assistant would not stop; nothing changed"
fi

step apply
APPLIED_LINE="$LAST"
case "$APPLIED_LINE" in
  *" APPLIED;"*) ;;
  *) step rollback ;;                                      # nothing to undo after a clean STOP
esac

sv up "$SVC" > /dev/null 2>&1 && kill "$NET" 2>/dev/null
step verify                                                # waits for HA, so the report below is not lost
PROVEN=1                                                   # verify has either proved it or put the file back
case "$APPLIED_LINE" in *" APPLIED;"*) ;; *) LAST="$APPLIED_LINE" ;; esac
finish
