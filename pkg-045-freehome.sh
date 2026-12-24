#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 045-freehome: frees the address /ranr-home so package 042-s2afix can install.
# Removes ONE thing: the empty screen-made dashboard at /ranr-home. A dashboard at another address with the same
# title is not touched. Backs up HA's dashboard list (and the layout file, if any) into ranr_backup first.
# Stops, changing nothing, if the dashboard has cards, has another title, or the address is some other page.
# Home Assistant does the delete itself, so it stays deleted after a restart. NO restart, nothing is stopped.
# Source and notes: RANR repo, muse/workers/code/outbox/0047-free-ranr-home.md.
# In Termux on the phone:  bash ~/puller/work/pkg-045-freehome.sh              (run it again)
#                          bash ~/puller/work/pkg-045-freehome.sh rollback     (put the dashboard back)
case "$1" in
  "") MODE="" ;;
  rollback) MODE="--rollback" ;;
  *) echo "usage: pkg-045-freehome.sh [rollback]"; exit 2 ;;
esac
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-045-freehome.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-freehome"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/045-freehome.diag"
if ! mkdir -p "$STAGE"; then
  puller_report "045-freehome" "RMV STOP: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/freehome.py" <<'RANR_EOF'
#!/usr/bin/env python3
"""Free the address /ranr-home: remove the empty screen-made dashboard that sits there. Runs inside the Debian proot
with HA's own Python.

    printf %s "$TOKEN" | /opt/havenv312/bin/python freehome.py [--config /opt/haconfig] [--rollback]

remove     backs up HA's dashboard list (and the layout file, if there is one) into ranr_backup, then asks the
           running Home Assistant to delete that one dashboard (what the Delete button in Settings does), and reads
           back from the live list and from disk.
--rollback asks Home Assistant to make the dashboard again, from the backup.

HA keeps the list in memory and writes it out itself, so a file edited under a running HA is undone by its next
save. Asking HA to do it keeps memory and disk the same, so a restart cannot bring the entry back, and the house
does not have to be stopped. It never restarts, never prints the token, never touches another dashboard.
Lines before the last one are the diagnostics; the last line is `RESULT: ...` (185 characters).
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

ADDRESS = "ranr-home"                                                # the dashboard's url_path
TITLE = "RANR Home"                                                  # hg-live has this title too: go by address
REGISTRY = ".storage/lovelace_dashboards"
RECORD = "ranr_backup/045-freehome.removed.json"
DIAG = "diag=work/045-freehome.diag"
SETTINGS = ("url_path", "title", "icon", "require_admin", "show_in_sidebar")
LOG_WORDS = ("ranr-home", "ranr_home", "lovelace", "dashboard", "frontend")
SAVE_WAIT_S = 60                                                     # HA writes the list 10 s after a change


class Refused(Exception):
    """Stop before anything is changed."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def get(self, path):
        headers = {"Authorization": "Bearer " + self.token}
        with self.open(urllib.request.Request(self.url + path, headers=headers), timeout=60) as r:
            return json.loads(r.read() or b"null")

    def ws(self, message: dict):
        """(True, result) or (False, HA's error code)."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=32 * 1024 * 1024) as sock:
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

    def must(self, kind: str):
        ok, value = self.ws({"type": kind})
        if not ok:
            raise Refused(f"HA refused {kind} ({value})")
        return value


# ------------------------------------------------------------------------------------------ readings
def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def saved_items(path: pathlib.Path) -> list:
    try:
        return json.loads(path.read_text())["data"]["items"] if path.is_file() else []
    except (OSError, ValueError, KeyError, TypeError):
        raise Refused("HA's saved list of dashboards could not be read")


def at_address(items: list) -> list:
    return [d for d in items if d.get("url_path") == ADDRESS]


def others(items: list) -> list:
    return sorted((d for d in items if d.get("url_path") != ADDRESS), key=lambda d: str(d.get("url_path")))


def layout_files(cfg: pathlib.Path, skip: str) -> dict:
    """Every other layout file, to show afterwards that none changed."""
    return {p.name: p.read_bytes() for p in [*(cfg / ".storage").glob("lovelace.*"), cfg / ".storage/lovelace"]
            if p.is_file() and p.name != skip}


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


def layout_config(path: pathlib.Path):
    try:
        return json.loads(path.read_text())["data"]["config"] if path.is_file() else None
    except (OSError, ValueError, KeyError, TypeError):
        raise Refused("the dashboard's layout file could not be read")


def snapshot(cfg: pathlib.Path, ha: HA):
    """(saved list, live list, pages). The live list also names YAML dashboards; the saved one only screen-made."""
    return saved_items(cfg / REGISTRY), ha.must("lovelace/dashboards/list"), ha.must("get_panels")


def screen_made(items: list) -> list:
    return [d for d in at_address(items) if d.get("mode") != "yaml"]


def page_mode(panels: dict):
    panel = panels.get(ADDRESS)
    if panel is None:
        return None
    return (panel.get("config") or {}).get("mode") if panel.get("component_name") == "lovelace" else "other"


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


def saved_until(cfg: pathlib.Path, want) -> bool:
    """Wait for HA to write its list to disk."""
    end = time.time() + SAVE_WAIT_S
    while True:
        try:
            if want(saved_items(cfg / REGISTRY)):
                return True
        except Refused:
            pass
        if time.time() > end:
            return False
        time.sleep(1)


# ------------------------------------------------------------------------------------------ the two modes
def remove(cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    saved, live, panels = snapshot(cfg, ha)
    mode = page_mode(panels)
    if not at_address(saved) and not at_address(live) and mode is None:
        return f"RMV OK LOGERR={log_errors(ha, since)} addr=FREE already; nothing changed"
    if mode != "storage":
        diag("page", mode, "saved", len(at_address(saved)), "live", len(at_address(live)))
        raise Refused(f"/{ADDRESS} is not the screen-made dashboard (page: {mode or 'none'})")
    kept, shown = screen_made(saved), screen_made(live)
    if len(kept) != 1 or len(shown) != 1 or kept[0].get("id") != shown[0].get("id"):
        raise Refused("HA's saved and live lists do not match yet; run again in a minute")
    item = kept[0]
    if item.get("title") != TITLE:
        diag("title", item.get("title"))
        raise Refused(f"the dashboard at /{ADDRESS} has another title")
    layout = cfg / ".storage" / f"lovelace.{item['id']}"
    ok, served = ha.ws({"type": "lovelace/config", "url_path": ADDRESS, "force": True})
    if not ok and served != "config_not_found":
        raise Refused(f"HA could not show the dashboard's layout ({served})")
    if has_content(layout_config(layout)) or (ok and has_content(served)):
        raise Refused("the dashboard is not empty any more (it has cards)")
    diag("target", "id", item["id"], "title", item["title"], "layout_file", layout.is_file(),
         "others", len(others(saved)))

    # ---- backup first, read back, then the record the rollback reads
    folder = cfg / "ranr_backup" / f"045-freehome-{stamp()}"
    (folder / ".storage").mkdir(parents=True)
    for source in (cfg / REGISTRY, layout):
        if source.is_file():
            copy = folder / ".storage" / source.name
            copy.write_bytes(source.read_bytes())
            if copy.read_bytes() != source.read_bytes():
                raise Refused("the backup did not read back")
    record = cfg / RECORD
    record.with_suffix(".tmp").write_text(json.dumps({"backup": folder.name, "id": item["id"]}))
    os.replace(record.with_suffix(".tmp"), record)

    untouched = (others(saved), others(live), sorted(k for k in panels if k != ADDRESS),
                 layout_files(cfg, layout.name))
    ok, answer = ha.ws({"type": "lovelace/dashboards/delete", "dashboard_id": item["id"]})
    if not ok and at_address(saved_items(cfg / REGISTRY)) and page_mode(ha.must("get_panels")) == "storage":
        raise Refused(f"HA refused the delete ({answer})")

    # ---- read back
    problems = []
    if not saved_until(cfg, lambda items: not at_address(items)):
        problems.append("still-in-saved-list")
    saved, live, panels = snapshot(cfg, ha)
    if at_address(live) or ADDRESS in panels:
        problems.append("still-live")
    if layout.exists():
        problems.append("layout-file-left")
    now = (others(saved), others(live), sorted(k for k in panels if k != ADDRESS), layout_files(cfg, layout.name))
    changed = [n for n, a, b in zip(("saved", "live", "pages", "layouts"), untouched, now) if a != b]
    if changed:
        problems.append("others-differ:" + ",".join(changed))
    logerr = log_errors(ha, since)
    where = f"saved=ranr_backup/{folder.name}"
    if problems or logerr != "0":
        return f"RMV CHECK LOGERR={logerr} {' '.join(problems) or 'see log'}; {where}; {DIAG}"
    return f"RMV OK LOGERR=0 addr=FREE removed=1 others={len(untouched[0])} same; {where}; no restart needed"


def rollback(cfg: pathlib.Path, ha: HA) -> str:
    since = time.time()
    record = cfg / RECORD
    if not record.is_file():
        return "RMV NOTHING TO ROLL BACK; nothing changed"
    folder = cfg / "ranr_backup" / json.loads(record.read_text())["backup"]
    wanted = at_address(saved_items(folder / ".storage/lovelace_dashboards"))
    if len(wanted) != 1:
        raise Refused("the backup does not hold the dashboard")
    item = wanted[0]
    saved, live, panels = snapshot(cfg, ha)
    if at_address(saved) or at_address(live) or ADDRESS in panels:
        if screen_made(saved) == [item] and page_mode(panels) == "storage":
            return "RMV ROLLBACK: the dashboard is already back; nothing changed"
        raise Refused(f"/{ADDRESS} is in use (if 042 is installed: roll it back, restart HA)")
    before = others(saved)
    ok, made = ha.ws({"type": "lovelace/dashboards/create", **{k: item[k] for k in SETTINGS if k in item}})
    if not ok:
        raise Refused(f"HA refused to make the dashboard ({made})")
    problems = []
    config = layout_config(folder / ".storage" / f"lovelace.{item['id']}")
    if config is not None:
        ok, answer = ha.ws({"type": "lovelace/config/save", "url_path": ADDRESS, "config": config})
        if not ok or ha.ws({"type": "lovelace/config", "url_path": ADDRESS, "force": True}) != (True, config):
            problems.append("layout-not-restored")
    if not saved_until(cfg, lambda items: bool(at_address(items))):
        problems.append("not-in-saved-list")
    saved, live, panels = snapshot(cfg, ha)
    back = at_address(saved)
    if len(back) != 1 or {k: v for k, v in back[0].items() if k != "id"} != {k: v for k, v in item.items() if k != "id"}:
        problems.append("entry-differs")
    if others(saved) != before:
        problems.append("others-differ")
    logerr = log_errors(ha, since)
    if problems:
        return f"RMV CHECK LOGERR={logerr} rollback: {' '.join(problems)}; backup=ranr_backup/{folder.name}; {DIAG}"
    os.replace(record, folder / record.name)
    return (f"RMV ROLLED BACK LOGERR={logerr} id={'same' if back[0]['id'] == item['id'] else back[0]['id']} "
            f"layout={'restored' if config is not None else 'none'} others={len(before)} same")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    code = 0
    diag("run", stamp(), "mode", "rollback" if args.rollback else "remove")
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
        result = rollback(cfg, ha) if args.rollback else remove(cfg, ha)
    except Refused as e:
        result, code = f"RMV STOP: {e}; nothing changed; {DIAG}", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"RMV FAILED: {type(e).__name__}; check ranr_backup before anything else; {DIAG}", 1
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
OUT=$(printf '%s' "$TOK" | proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/freehome.py" \
  --config /opt/haconfig $MODE 2>&1)
# the diagnostics stay on the phone, added to the end of one file; only the last line is reported
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: RMV FAILED: no result line; diag=work/045-freehome.diag" ;;
esac
puller_report "045-freehome" "${LAST#RESULT: }" "$SELF_SHA"
echo "package 045 done"
