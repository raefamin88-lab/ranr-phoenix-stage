#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 052-hideblank: makes "Home" (address family-home) the opening page, then hides two blank
# dashboards from the sidebar, "RANR Home" (address hg-live) and "RANR Home v3" (address ranr-v3).
# Nothing is deleted: the dashboards, their files and addresses stay. Uses Home Assistant's own settings.
# NO restart. The working dashboards are not touched.
# Source and notes: RANR repo, muse/workers/code/outbox/0056-hide-blank.md.
# In Termux on the phone:  bash ~/puller/work/pkg-052-hideblank.sh              (run it again: safe)
#   put it all back:       bash ~/puller/work/pkg-052-hideblank.sh rollback
MODE=""
case "$1" in
  "") ;;
  rollback) MODE="--rollback" ;;
  *) echo "usage: pkg-052-hideblank.sh [rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-052-hideblank.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-hideblank"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/052-hideblank.diag"
if ! mkdir -p "$STAGE"; then
  puller_report "052-hideblank" "HIDE STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/hideblank.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Make "Home" (family-home) the opening page, then hide the two blank dashboards (hg-live, ranr-v3) from the
sidebar. Runs inside the Debian proot with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python hideblank.py [--config /opt/haconfig] [--rollback]

hide       1. asks the running Home Assistant to set the opening page to family-home: the house one and the one of
              the account the token belongs to (the same settings as Profile > Dashboard), and reads both back;
           2. only then turns "Show in sidebar" off for each of the two (the same switch as Settings > Dashboards),
              waits until HA has saved it, and reads back what the sidebar is built from.
--rollback turns the switches and the opening pages back to what they were.

Nothing is deleted: both dashboards, their storage files and their addresses stay. HA keeps these things in memory
and writes them out itself, so it is HA that is asked, never a file that is edited. No restart. It never prints the
token.

HA only lets an account change its OWN opening page. Other accounts' pages are read (never written) from what HA
has saved. HA keeps a dashboard in the sidebar for anyone whose opening page it is, so if someone this cannot move
still opens on one of the two, nothing at all is changed. An opening page it cannot move or cannot read, that is
not one of the two, is named on the report line as gap=.
Lines before the last one are diagnostics; the last line is `RESULT: ...` (185 characters).
"""
import argparse
import asyncio
import datetime as dt
import json
import os
import pathlib
import sys
import time
import urllib.request

TAG = "052-hideblank"
DIAG = f"diag=work/{TAG}.diag"
RECORD_REL = f"ranr_backup/{TAG}.installed.json"
REGISTRY = ".storage/lovelace_dashboards"
# address, word used in the report, the title it must still have (working dashboards share the first title)
TARGETS = (("hg-live", "hg", "RANR Home"), ("ranr-v3", "v3", "RANR Home v3"))
ADDRESSES = tuple(t[0] for t in TARGETS)
SHORT = {url: short for url, short, _ in TARGETS}
HOME = "family-home"                                                 # the new opening page
LOG_WORDS = ("hg-live", "hg_live", "ranr-v3", "ranr_v3", "lovelace", "dashboard", "frontend")
SAVE_WAIT_S = 60                                                     # HA writes the list 10 s after a change
PAGE_WAIT_S = 30


class Refused(Exception):
    """Stop before anything is changed."""


class Blocked(Exception):
    """An opening page stands in the way: stop with nothing changed, and say CHECK."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler({})).open

    def get(self, path):
        headers = {"Authorization": "Bearer " + self.token}
        with self.open(urllib.request.Request(self.url + path, headers=headers), timeout=60) as r:
            return json.loads(r.read() or b"null")

    def ws(self, message: dict):
        """(True, result) or (False, HA's error code)."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession(trust_env=False) as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=0) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    await sock.send_json({"id": 1, **message})
                    while True:
                        reply = await sock.receive_json()
                        if reply.get("id") == 1 and reply.get("type") == "result":
                            break
                    if reply.get("success"):
                        return True, reply.get("result")
                    return False, str((reply.get("error") or {}).get("code"))[:40]

        async def bounded():
            return await asyncio.wait_for(go(), 60)

        return asyncio.run(bounded())

    def must(self, kind: str, **more):
        ok, value = self.ws({"type": kind, **more})
        if not ok:
            raise Refused(f"HA refused {kind} ({value})")
        return value


# ------------------------------------------------------------------------------------------ readings
def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def saved_items(cfg: pathlib.Path) -> list:
    try:
        return json.loads((cfg / REGISTRY).read_text())["data"]["items"]
    except (OSError, ValueError, KeyError, TypeError):
        raise Refused("HA's saved list of dashboards could not be read")


def one(items: list, url: str):
    found = [d for d in items if d.get("url_path") == url]
    return found[0] if len(found) == 1 else None


def has_content(config) -> bool:
    """Has anybody put something on this dashboard?"""
    if not config:
        return False
    try:
        return bool(config.get("strategy")) or any(
            view.get(key) for view in config.get("views") or []
            for key in ("cards", "sections", "badges", "strategy", "header", "sidebar"))
    except (AttributeError, TypeError):
        return True


def blank(cfg: pathlib.Path, ha: HA, url: str, ident: str) -> bool:
    path = cfg / ".storage" / f"lovelace.{ident}"
    try:
        stored = json.loads(path.read_text())["data"]["config"] if path.is_file() else None
    except (OSError, ValueError, KeyError, TypeError):
        raise Refused(f"the layout file of {url} could not be read")
    ok, served = ha.ws({"type": "lovelace/config", "url_path": url, "force": True})
    if not ok and served != "config_not_found":
        raise Refused(f"HA could not show the layout of {url} ({served})")
    return not (has_content(stored) or (ok and has_content(served)))


def family_home_usable(ha: HA) -> None:
    """The new opening page must be there, open to everyone and not blank."""
    panel = ha.must("get_panels").get(HOME)
    if not panel or panel.get("require_admin"):
        raise Refused(f"there is no {HOME} dashboard that everyone can open")
    ok, served = ha.ws({"type": "lovelace/config", "url_path": HOME, "force": True})
    if not ok or not has_content(served):
        raise Refused(f"the {HOME} dashboard has no layout")


def accounts(ha: HA):
    """(the account of the token, every other account a person can sign in with)."""
    me = ha.must("auth/current_user")
    users = [u for u in ha.must("config/auth/list") if not u.get("system_generated") and u.get("is_active")]
    return me, [u for u in users if u["id"] != me["id"]]


def stored_core(cfg: pathlib.Path, name: str) -> dict:
    """The "core" settings HA has saved in .storage/<name>; {} when there are none."""
    path = cfg / ".storage" / name
    if not path.exists():
        return {}
    core = json.loads(path.read_text())["data"].get("core") or {}
    if not isinstance(core, dict):
        raise ValueError("not a settings list")
    return core


def core_of(ha: HA, kind: str) -> dict:
    """What HA holds now: kind "house" = everyone's default, "own" = the token account's own."""
    command = "frontend/get_system_data" if kind == "house" else "frontend/get_user_data"
    return (ha.must(command, key="core") or {}).get("value") or {}


def page_of(cfg: pathlib.Path, ha: HA, kind: str, me: dict):
    """(what HA holds, what HA has saved)."""
    name = "frontend.system_data" if kind == "house" else f"frontend.user_data_{me['id']}"
    try:
        saved = stored_core(cfg, name).get("default_panel")
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        saved = "unread"
    return core_of(ha, kind).get("default_panel"), saved


def set_page(ha: HA, kind: str, page) -> None:
    """Change only the opening page, keeping the other settings beside it. None takes it away."""
    value = dict(core_of(ha, kind))
    if page is None:
        value.pop("default_panel", None)
    else:
        value["default_panel"] = page
    command = "frontend/set_system_data" if kind == "house" else "frontend/set_user_data"
    ok, answer = ha.ws({"type": command, "key": "core", "value": value})
    diag("set", kind, "opening page", page, "ok" if ok else f"refused {answer}")


def not_taken(cfg: pathlib.Path, ha: HA, me: dict, want: dict) -> list:
    """Read the pages back, from HA and from disk. The kinds that do not show what was asked for."""
    end = time.time() + PAGE_WAIT_S
    while True:
        wrong = [kind for kind, page in want.items() if page_of(cfg, ha, kind, me) != (page, page)]
        if not wrong or time.time() > end:
            return wrong
        time.sleep(1)


def other_pages(cfg: pathlib.Path, others: list) -> list:
    """[(owner or other, their own opening page / None / "unread", their name)] from what HA has saved."""
    found = []
    for user in others:
        try:
            page = stored_core(cfg, f"frontend.user_data_{user['id']}").get("default_panel")
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            page = "unread"
        found.append(("owner" if user.get("is_owner") else "other", page, str(user.get("name"))[:40]))
    return found


def gaps(people: list) -> str:
    """Pages this could neither move nor confirm: named on the report line, never passed over."""
    words = []
    for who in ("owner", "other"):
        for word, hit in (("page", lambda p: p not in (None, HOME, "unread", *ADDRESSES)),
                          ("unread", lambda p: p == "unread")):
            n = sum(1 for label, page, _ in people if label == who and hit(page))
            if n:
                words.append(f"{n if who == 'other' else ''}{'-' if who == 'other' else ''}{who}-{word}")
    return f" gap={'+'.join(words)}" if words else ""


def everything_else(cfg: pathlib.Path, ha: HA) -> dict:
    """All that must be the same before and after."""
    saved, live, panels = saved_items(cfg), ha.must("lovelace/dashboards/list"), ha.must("get_panels")

    def rest(items):
        return sorted((d for d in items if d.get("url_path") not in ADDRESSES), key=lambda d: str(d.get("url_path")))

    def but_the_switch(entry):
        return {k: v for k, v in (entry or {}).items() if k != "show_in_sidebar"}

    def but_the_page(kind):
        return {k: v for k, v in core_of(ha, kind).items() if k != "default_panel"}

    return {"saved": rest(saved), "live": rest(live),
            "house-settings": but_the_page("house"), "own-settings": but_the_page("own"),
            "pages": {k: v for k, v in panels.items() if k not in ADDRESSES},
            "the-two": [(but_the_switch(one(saved, u)), but_the_switch(one(live, u)), but_the_switch(panels.get(u)))
                        for u in ADDRESSES],
            "layouts": {p.name: p.read_bytes() for p in (cfg / ".storage").glob("lovelace*.*")
                        if p.name != "lovelace_dashboards"}}


def log_errors(ha: HA, since: float) -> str:
    """LOGERR: errors since this run began that name dashboards. HA keeps at most 50 rows, so a full log cannot
    prove there were none: then the count carries a +. Only "0" is clean."""
    try:
        ok, rows = ha.ws({"type": "system_log/list"})
        bad = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since]
        ours = []
        for r in bad:
            text = " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
            if any(w in text for w in LOG_WORDS):
                ours.append(r)
                diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log rows", len(rows), "errors since start", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def saved_until(cfg: pathlib.Path, want: dict) -> bool:
    """Wait for HA to write its list to disk: only then does a crash keep the change."""
    end = time.time() + SAVE_WAIT_S
    while True:
        try:
            items = saved_items(cfg)
            if all((one(items, url) or {}).get("show_in_sidebar") is show for url, show in want.items()):
                return True
        except Refused:
            pass
        if time.time() > end:
            return False
        time.sleep(1)


def reading(cfg: pathlib.Path, ha: HA) -> dict:
    """{address: (switch on disk, what the sidebar is built from)}"""
    saved, panels = saved_items(cfg), ha.must("get_panels")
    return {u: ((one(saved, u) or {}).get("show_in_sidebar"), (panels.get(u) or {}).get("show_in_sidebar"))
            for u in ADDRESSES}


def set_switches(cfg: pathlib.Path, ha: HA, ids: dict, want: dict) -> None:
    now = {d.get("url_path"): d.get("show_in_sidebar") for d in ha.must("lovelace/dashboards/list")}
    for url, show in want.items():
        if now.get(url) is not show:
            ok, answer = ha.ws({"type": "lovelace/dashboards/update", "dashboard_id": ids[url],
                                "show_in_sidebar": show})
            diag("set", url, "show_in_sidebar", show, "ok" if ok else f"refused {answer}")
    if not saved_until(cfg, want):
        diag("HA has not saved the change to disk")


def found_both(cfg: pathlib.Path, ha: HA):
    """The two entries, matched between HA's saved and live lists, or stop."""
    saved, live = saved_items(cfg), ha.must("lovelace/dashboards/list")
    entries = {}
    for url, _, _ in TARGETS:
        kept, shown = one(saved, url), one(live, url)
        if not kept or not shown:
            raise Refused(f"no screen-made dashboard at {url}")
        if kept.get("id") != shown.get("id") or kept.get("mode") == "yaml":
            raise Refused(f"HA's saved and live lists do not match for {url}; run again in a minute")
        entries[url] = shown
    return entries


# ------------------------------------------------------------------------------------------ the two modes
def move_pages(cfg: pathlib.Path, ha: HA, me: dict, old: dict, want: dict) -> None:
    """Set the opening pages to family-home and read them back. If one does not take, put all back and stop."""
    for kind in want:
        if old[kind] != HOME:
            set_page(ha, kind, HOME)
    wrong = not_taken(cfg, ha, me, want)
    if not wrong:
        return
    diag("opening page did not take:", ",".join(wrong))
    for kind in want:
        if old[kind] != HOME:
            set_page(ha, kind, old[kind])
    if not_taken(cfg, ha, me, {kind: old[kind] for kind in want}):
        raise RuntimeError("the opening pages could not be put back")
    raise Blocked(f"the opening page change did not take ({'+'.join(wrong)})")


def hide(cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    entries = found_both(cfg, ha)
    for url, _, title in TARGETS:
        if entries[url].get("show_in_sidebar") is False:
            continue                                                 # already hidden: nothing to guard
        if entries[url].get("title") != title:
            diag("title", url, entries[url].get("title"))
            raise Refused(f"the dashboard at {url} has another title")
        if not blank(cfg, ha, url, entries[url]["id"]):
            raise Refused(f"the dashboard at {url} is not blank any more")
    family_home_usable(ha)

    # ---- the opening pages, all read before anything changes
    me, others = accounts(ha)
    old = {kind: core_of(ha, kind).get("default_panel") for kind in ("house", "own")}
    diag("account of the token:", str(me.get("name"))[:40], "(owner)" if me.get("is_owner") else "(not the owner)")
    diag("opening pages before: house", old["house"], "; this account", old["own"])
    people = other_pages(cfg, others)
    for label, page, name in people:
        diag(label, name, "own opening page:", page or "none (follows the house)", "(cannot be set from here)")
    stuck = [f"{label}({SHORT[page]})" for label, page, _ in people if page in SHORT]
    if stuck:
        raise Blocked(f"cannot move the own opening page of {'+'.join(stuck)}")
    want = {"house": HOME}
    if me.get("is_owner") or old["own"] is not None:                 # no own page = it follows the house
        want["own"] = HOME

    before = everything_else(cfg, ha)
    ids = {u: entries[u]["id"] for u in ADDRESSES}

    # ---- remember how it was
    record = cfg / RECORD_REL
    fresh = False
    if (any(entries[u].get("show_in_sidebar") is not False for u in ADDRESSES)
            or any(old[kind] != HOME for kind in want)):
        folder = cfg / "ranr_backup" / f"{TAG}-{stamp()}"
        folder.mkdir(parents=True)
        for name in ("lovelace_dashboards", "frontend.system_data", f"frontend.user_data_{me['id']}"):
            source = cfg / ".storage" / name
            if source.exists():
                (folder / name).write_bytes(source.read_bytes())
        if record.exists():                                          # the first record is the true "before"
            kept = json.loads(record.read_text())
        else:
            fresh = True
            kept = {"backup": folder.name, "house": old["house"], "own": {},
                    "old": {u: entries[u].get("show_in_sidebar", True) for u in ADDRESSES}}
        if "own" in want:
            kept["own"].setdefault(me["id"], old["own"])
        tmp = record.with_suffix(".tmp")
        tmp.write_text(json.dumps(kept))
        os.replace(tmp, record)
        diag("backup", folder.name)

    # ---- opening page first; nothing is hidden unless it took
    try:
        move_pages(cfg, ha, me, old, want)
    except Blocked:
        if fresh:
            os.replace(record, folder / record.name)
        raise

    set_switches(cfg, ha, ids, {u: False for u in ADDRESSES})

    # ---- read back
    now = reading(cfg, ha)
    pages = {kind: page_of(cfg, ha, kind, me) for kind in ("house", "own")}
    people = other_pages(cfg, others)
    for kind, (held, saved) in pages.items():
        diag("read back", kind, "opening page: held", held, "saved", saved)
    words = {}
    for url in ADDRESSES:
        on_disk, on_screen = now[url]
        pinned = [kind for kind, both in pages.items() if url in both] + [l for l, p, _ in people if p == url]
        if pinned:
            diag(url, "is still the opening page of", ",".join(pinned))
            words[url] = "OPENING-PAGE"
        elif on_screen is not False:
            words[url] = "SHOWING"
        elif on_disk is not False:
            words[url] = "NOT-SAVED"
        else:
            words[url] = "hidden"
    default = "home" if all(pages[kind] == (HOME, HOME) for kind in want) else "WRONG"
    after = everything_else(cfg, ha)
    changed = [k for k in before if before[k] != after[k]]
    if changed:
        diag("changed", ",".join(changed))
    logerr = log_errors(ha, since)
    good = logerr == "0" and not changed and default == "home" and all(w == "hidden" for w in words.values())
    line = (f"HIDE {'OK' if good else 'CHECK'} LOGERR={logerr} default={default} " +
            " ".join(f"{short}={words[url]}" for url, short, _ in TARGETS) +
            f" others={'DIFFER' if changed else 'same'}" + gaps(people))
    return line if good else f"{line}; {DIAG}"


def rollback(cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    record = cfg / RECORD_REL
    if not record.is_file():
        return "HIDE NOTHING TO ROLL BACK; nothing changed"
    saved_record = json.loads(record.read_text())
    want = {u: saved_record["old"][u] for u in ADDRESSES}
    ids = {u: d["id"] for u, d in found_both(cfg, ha).items()}
    me, _ = accounts(ha)
    pages = {"house": saved_record["house"]}
    if me["id"] in saved_record["own"]:
        pages["own"] = saved_record["own"][me["id"]]
    missed = sorted(set(saved_record["own"]) - {me["id"]})           # only that account can put its page back
    before = everything_else(cfg, ha)
    set_switches(cfg, ha, ids, want)
    for kind, page in pages.items():
        if core_of(ha, kind).get("default_panel") != page:
            set_page(ha, kind, page)
    wrong_pages = not_taken(cfg, ha, me, pages)
    if wrong_pages or missed:
        diag("opening page not restored:", ",".join(wrong_pages + missed))
    now = reading(cfg, ha)
    words = {u: ("visible" if want[u] else "hidden") if now[u] == (want[u], want[u]) else "WRONG" for u in ADDRESSES}
    after = everything_else(cfg, ha)
    changed = [k for k in before if before[k] != after[k]]
    if changed:
        diag("changed", ",".join(changed))
    logerr = log_errors(ha, since)
    default = "WRONG" if wrong_pages or missed else "restored"
    ok = "WRONG" not in words.values() and default == "restored" and not changed
    if ok:
        os.replace(record, cfg / "ranr_backup" / saved_record["backup"] / record.name)
    line = (f"HIDE {'ROLLED BACK' if ok and logerr == '0' else 'CHECK rollback:'} LOGERR={logerr} " +
            f"default={default} " + " ".join(f"{short}={words[url]}" for url, short, _ in TARGETS) +
            f" others={'DIFFER' if changed else 'same'}")
    return line if ok and logerr == "0" else f"{line}; {DIAG}"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    diag("run", stamp(), "mode", "rollback" if args.rollback else "hide")
    try:
        if not token:
            raise Refused("no local HA token")
        ha = HA(args.url, token)
        try:
            info = ha.get("/api/config")
        except Exception:
            raise Refused("the local HA API did not answer")
        if info.get("state") != "RUNNING" or info.get("recovery_mode") or info.get("safe_mode"):
            raise Refused("HA is not fully running (starting, recovery or safe mode)")
        result = rollback(cfg, ha) if args.rollback else hide(cfg, ha)
    except Refused as e:
        result, code = f"HIDE STOP: {e}; nothing changed; {DIAG}", 1
    except Blocked as e:
        result, code = f"HIDE CHECK STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"HIDE FAILED: {type(e).__name__}; run it again or roll back; {DIAG}", 1
    print(f"RESULT: {result[:185]}")
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
# the local token the other packages use; it is piped in, never on a command line or in the output
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/hideblank.py" \
  --config /opt/haconfig $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: HIDE FAILED: no result line; diag=work/052-hideblank.diag" ;;
esac
puller_report "052-hideblank" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 052 done"
