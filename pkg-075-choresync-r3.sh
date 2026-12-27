#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 075-choresync: the house half of the chores copy (family board to the three chore lists).
# Never restarts Home Assistant, never deletes a file, never writes a list. Self-contained. Needs package 029
# (S0a freshness) and the three Local To-do lists. HA's config check runs before and after.
# OWED AFTER IT: one restart of Home Assistant (after 07:00), then: check.
# Roll this back BEFORE rolling back 069: both edit the S0a feed settings.
# Source and notes: RANR repo, muse/workers/code/outbox/0076-choresync.md.
# In Termux on the phone:  bash ~/puller/work/pkg-075-choresync.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-075-choresync.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-075-choresync"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/075-choresync.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE/component"; then
  puller_report "075-choresync" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/component/__init__.py" <<'RANR_EOF'
"""RANR chores keeper, the Home Assistant half.

Ranr's scheduled job reads the family board and calls `ranr_choresync.apply` with one list's chores. This adds what is
new, edits its own unticked items, removes its own unticked items whose card is gone, and then stamps the time with
Home Assistant's own clock. The rules are in core.py. It writes only the three Local To-do lists named in YAML.
Errors, logs and responses carry counts, list slots and fingerprints, never a chore's wording.

`ranr_choresync.reset_cycle` starts a new cycle: it deletes the keeper's own ticked chores whose card is gone and
its own ticked one-off chores, and unticks its own chores of that cadence. A list where more than max(5, half of the
keeper's ticked items) would go as card-gone is left exactly as it is, logged as an error and counted in the answer
(purge_refused_lists, purge_held); `allow_big_purge: true` overrides. Nothing runs it on a clock: that waits until
the board is known to carry a cadence and a time is chosen.
"""
from __future__ import annotations

import asyncio
import logging

import voluptuous as vol

from homeassistant.components.todo import TodoItem
from homeassistant.components.todo.const import DATA_COMPONENT
from homeassistant.core import HomeAssistant, ServiceCall, SupportsResponse
from homeassistant.exceptions import HomeAssistantError, ServiceValidationError
from homeassistant.helpers import config_validation as cv, entity_registry as er
from homeassistant.helpers.discovery import async_load_platform
from homeassistant.helpers.service import async_register_admin_service
from homeassistant.helpers.storage import Store
from homeassistant.util import dt as dt_util

from . import core

_LOGGER = logging.getLogger(__name__)
DOMAIN = "ranr_choresync"
STORE_KEY = "ranr_choresync_fids"           # .storage: item ids and fingerprints only


def _three_lists(lists: dict) -> dict:
    if len(set(lists.values())) != len(lists):
        raise vol.Invalid("each slot needs its own list")
    return lists


CONFIG_SCHEMA = vol.Schema(
    {DOMAIN: vol.Schema({vol.Required("lists"): vol.All(
        vol.Schema({vol.Required(slot): cv.entity_domain("todo") for slot in core.SLOTS}), _three_lists)})},
    extra=vol.ALLOW_EXTRA)
# No field rules here on purpose: a schema error can quote the value it rejects, and the values are chores.
ANY_FIELDS = vol.Schema({}, extra=vol.ALLOW_EXTRA)


async def async_setup(hass: HomeAssistant, config) -> bool:
    if DOMAIN not in config:
        return True
    lists = dict(config[DOMAIN]["lists"])
    data = hass.data[DOMAIN] = {"lists": lists, "sensors": {}}
    store = Store(hass, 1, STORE_KEY)
    saved = await store.async_load() or {}
    saved.setdefault("created", {})                 # list -> {item uid: fingerprint} the keeper made
    saved.setdefault("board", {})                   # slot -> {fingerprint: cadence} at the last good copy
    saved.setdefault("done", {})                    # list -> fingerprints of one-off chores already finished
    lock = asyncio.Lock()

    def usable(entity_id: str):
        registered = er.async_get(hass).async_get(entity_id)
        if registered is None or registered.platform != "local_todo":
            return None
        return hass.data[DATA_COMPONENT].get_entity(entity_id)

    async def apply(call: ServiceCall) -> dict:
        args = call.data
        try:
            slot, entity_id = core.target(args, lists)
            entity, sensor = usable(entity_id), data["sensors"].get(slot)
            if entity is None or sensor is None:
                raise core.Refused("that list is not there, or is not a Local To-do list")
            rows = core.check_payload(args, dt_util.now())

            def deleted(fid: str) -> None:           # a warning, so it is in the log at HA's default level
                _LOGGER.warning("chores sync deleted an unticked item it made (card gone): slot=%s fid=%s", slot, fid)

            async with lock:
                done = set(saved["done"].get(entity_id, []))
                try:
                    result = await core.sync(entity, saved["created"].setdefault(entity_id, {}), rows, TodoItem,
                                             allow_empty=args.get("allow_empty") is True,
                                             allow_big_change=args.get("allow_big_change") is True,
                                             on_delete=deleted, done=done)
                except core.Stopped:                 # these cards are on the board: the reset must not purge them
                    board = core.board_after_stop(saved["board"].get(slot), rows)
                    if board is not None:
                        saved["board"][slot] = board
                    raise
                finally:                             # a half-done run must still know what it made
                    saved["done"][entity_id] = sorted(done)
                    await store.async_save(saved)
                saved["board"][slot] = core.board_of(rows)
                await store.async_save(saved)
                stamped = dt_util.now().replace(microsecond=0)
                sensor.stamp(stamped)
        except core.Refused as err:
            raise ServiceValidationError(f"chores sync refused: {err}") from None
        except core.Stopped as err:
            raise HomeAssistantError(str(err)) from None
        return {"slot": slot, **result, "stamped": stamped.isoformat()}

    async def reset_cycle(call: ServiceCall) -> dict:
        cadence = call.data.get("cadence")
        if cadence not in ("daily", "weekly"):
            raise ServiceValidationError("chores reset refused: cadence must be daily or weekly")
        allow_big_purge = call.data.get("allow_big_purge") is True
        reopened = skipped = refused = held = 0
        purged = {"purged_removed": 0, "purged_oneoff": 0}
        async with lock:
            for slot, entity_id in lists.items():
                entity = usable(entity_id)
                if entity is None:
                    skipped += 1
                    continue
                created, board = saved["created"].setdefault(entity_id, {}), saved["board"].get(slot)
                done = set(saved["done"].get(entity_id, []))

                def deleted(fid: str) -> None:
                    _LOGGER.warning("chores reset deleted a ticked item: slot=%s fid=%s", slot, fid)

                try:
                    out = await core.purge(entity, created, board, done, on_delete=deleted,
                                           allow_big_purge=allow_big_purge)
                    if out["purge_held"]:            # an error, so the package's check counts it; list untouched
                        _LOGGER.error("chores reset refused to purge, list left as it was: slot=%s held=%d; check "
                                      "the board, then send allow_big_purge true", slot, out["purge_held"])
                        refused, held = refused + 1, held + out["purge_held"]
                        continue
                    reopened += await core.reopen(entity, created, set(board or ()), cadence, TodoItem)
                except core.Stopped as err:
                    raise HomeAssistantError(str(err)) from None
                finally:
                    saved["done"][entity_id] = sorted(done)
                    await store.async_save(saved)
                for key in purged:
                    purged[key] += out[key]
        return {"cadence": cadence, "reopened": reopened, **purged, "purge_refused_lists": refused,
                "purge_held": held, "skipped_lists": skipped}

    hass.async_create_task(async_load_platform(hass, "sensor", DOMAIN, {}, config))
    for name, handler in (("apply", apply), ("reset_cycle", reset_cycle)):
        async_register_admin_service(hass, DOMAIN, name, handler, schema=ANY_FIELDS,
                                     supports_response=SupportsResponse.OPTIONAL)
    return True
RANR_EOF
cat > "$STAGE/component/core.py" <<'RANR_EOF'
"""RANR chores keeper: the rules, with no Home Assistant in them (so they can be tested on their own).

What the keeper may do to a list, and nothing else:
- ADD a chore the board has and the list does not.
- EDIT the wording or due date of an item it made itself that is still unticked. It never writes the tick state.
- DELETE, at a sync, an item only when all of these hold: it made it, it is unticked, and its card is gone.
- DELETE, at the cycle reset only (purge), a ticked item it made when its card is gone, or a ticked one-off chore it
  made. A one-off it has finished is not added again while the board still shows it. One reset removes at most
  max(5, half of the keeper's ticked items in that list) as card-gone; over that it changes nothing in the list
  unless the call says allow_big_purge.
An item with no tag is never edited or deleted. A sync never edits or deletes a ticked item.

"Made it itself" is kept as `created` = {item uid: fingerprint}, saved by Home Assistant, and only that record counts:
the tag sits on the HA item and can be copied by hand. An item with a tag but no matching record is never edited or
deleted, by a sync or by the reset. It still stops a second copy being added.

`board` = {fingerprint: cadence} for one list at its last good copy. `done` = fingerprints of one-off chores the
purge has finished.
"""
from __future__ import annotations

import re
import unicodedata
import uuid
from datetime import date, datetime, timedelta
from typing import NamedTuple

SLOTS = ("family", "child_a", "child_b")
CADENCES = ("daily", "weekly", "one_off")
SUMMARY_MAX = 80
ITEMS_MAX = 200
PULL_MAX_AGE = timedelta(minutes=30)
AHEAD_SLACK = timedelta(minutes=5)
BIG_FLOOR = 5
OPEN = "needs_action"
FID = re.compile(r"[0-9a-f]{16}")
TAG = re.compile(r"ranr:fid=([0-9a-f]{16})(?![0-9a-zA-Z])(?: \| (daily|weekly|one_off)\b)?")


class Refused(Exception):
    """Nothing was written. The text holds counts and positions only."""


class Stopped(Exception):
    """A write failed part way. The text holds a count and an error type only."""

    def __init__(self, done: int, kind: str) -> None:
        super().__init__(f"chores sync stopped after {done} changes ({kind}); not stamped")


class Row(NamedTuple):
    fid: str
    summary: str
    due: date | None
    cadence: str | None


def tag_of(description) -> tuple:
    """(fingerprint, cadence) from an item's description, or (None, None) for an item with no tag."""
    found = TAG.match(description or "")
    return (found.group(1), found.group(2)) if found else (None, None)


def tag_text(fid: str, cadence: str | None) -> str:
    return f"ranr:fid={fid}" + (f" | {cadence}" if cadence else "")


def target(args, lists: dict) -> tuple:
    """(slot, list) for a call. Only the three configured lists can be named."""
    slot = args.get("slot")
    if slot not in SLOTS or slot not in lists:
        raise Refused("not one of the lists this keeps")
    if args.get("list", lists[slot]) != lists[slot]:
        raise Refused("that list is not the one for this slot")
    return slot, lists[slot]


def _row(n: int, item) -> Row:
    if not isinstance(item, dict):
        raise Refused(f"item {n} is not a mapping")
    fid, summary = item.get("fid"), item.get("summary")
    if not isinstance(fid, str) or not FID.fullmatch(fid):
        raise Refused(f"item {n} has no 16 character fingerprint")
    if not isinstance(summary, str) or not summary.strip() or len(summary) > SUMMARY_MAX:
        raise Refused(f"item {n} needs 1 to {SUMMARY_MAX} characters of wording")
    if any(unicodedata.category(ch) in ("Cc", "Cs", "Zl", "Zp") for ch in summary):
        raise Refused(f"item {n} has control characters")
    due, cadence = item.get("due"), item.get("cadence")
    if due is not None:
        try:
            if len(due) != 10:
                raise ValueError
            due = date.fromisoformat(due)
        except (TypeError, ValueError):
            raise Refused(f"item {n} due date must be YYYY-MM-DD") from None
    if cadence is not None and cadence not in CADENCES:
        raise Refused(f"item {n} cadence is not daily, weekly or one_off")
    return Row(fid, summary.strip(), due, cadence)


def check_payload(args, now: datetime) -> list:
    """The rows of one call, or Refused."""
    try:
        pulled = datetime.fromisoformat(args.get("pulled_at"))
    except (TypeError, ValueError):
        pulled = None
    if pulled is None or pulled.tzinfo is None:
        raise Refused("pulled_at must be an ISO time with its UTC offset")
    if not now - PULL_MAX_AGE <= pulled <= now + AHEAD_SLACK:
        raise Refused("pulled_at is not from the last 30 minutes")
    items = args.get("items")
    if not isinstance(items, list) or len(items) > ITEMS_MAX:
        raise Refused(f"items must be a list of at most {ITEMS_MAX}")
    if type(args.get("count")) not in (int, float) or args.get("count") != len(items):
        raise Refused("count does not match the number of items received")
    rows = [_row(n, item) for n, item in enumerate(items)]
    if len({r.fid for r in rows}) != len(rows):
        raise Refused("a fingerprint appears twice")
    return rows


def board_of(rows) -> dict:
    """What the board showed for one list: {fingerprint: cadence}."""
    return {r.fid: r.cadence for r in rows}


def board_after_stop(before: dict | None, rows) -> dict | None:
    """A copy stopped part way: its cards are on the board too, so the purge must not call them gone. With no good
    copy before it there is still no record, and nothing is purged."""
    return None if before is None else {**before, **board_of(rows)}


def _find(todo, uid):
    return next((i for i in todo.todo_items or [] if i.uid == uid), None)


async def _look(todo) -> None:
    """Re-read the list, after any write already under way (a tick from the app) has finished."""
    lock = getattr(todo, "_calendar_lock", None)          # HA's local_todo holds this while it writes
    if lock is not None:
        async with lock:
            pass
    await todo.async_update()


async def sync(todo, created: dict, rows: list, make_item, allow_empty: bool = False,
               allow_big_change: bool = False, on_delete=None, done: set | None = None) -> dict:
    """Bring one list up to date with the board. `created` and `done` are changed in place; the caller saves them."""
    await _look(todo)
    have = list(todo.todo_items or [])
    there = {i.uid for i in have}
    for uid in [u for u in created if u not in there]:
        del created[uid]
    wanted = {r.fid: r for r in rows}
    out = dict.fromkeys(("added", "updated", "removed", "kept", "kept_ticked", "kept_ticked_removed", "unmanaged"), 0)
    present, drop, edit, managed_open = set(), [], [], 0
    for item in have:
        fid, cadence = tag_of(item.description)
        if fid is None:
            out["unmanaged"] += 1
            continue
        present.add(fid)
        row = wanted.get(fid)
        if item.status != OPEN:
            out["kept_ticked" if row else "kept_ticked_removed"] += 1
        elif created.get(item.uid) != fid:
            out["unmanaged"] += 1
        else:
            managed_open += 1
            if row is None:
                drop.append((item.uid, fid))
            elif (item.summary, item.due, cadence) != (row.summary, row.due, row.cadence):
                edit.append((item.uid, row))
            else:
                out["kept"] += 1
    finished = done or set()
    add = [r for r in rows if r.fid not in present and not (r.cadence == "one_off" and r.fid in finished)]

    if managed_open and not rows and not allow_empty:
        raise Refused(f"no items sent but {managed_open} unticked are there; send allow_empty true if that is right")
    if rows and len(drop) > max(BIG_FLOOR, managed_open // 2) and not allow_big_change:
        raise Refused(f"it would remove {len(drop)} of {managed_open}; check the board, "
                      "then send allow_big_change true")

    deleted, writes = [], 0
    try:
        for uid, fid in drop:
            await _look(todo)
            item = _find(todo, uid)
            if item is None:
                continue
            if item.status != OPEN:                       # ticked since the first look: it stays
                out["kept_ticked_removed"] += 1
                continue
            await todo.async_delete_todo_items([uid])
            writes += 1
            del created[uid]
            deleted.append(fid)
            if on_delete:                                 # logged now: a later failure must not hide it
                on_delete(fid)
        for uid, row in edit:
            await _look(todo)
            item = _find(todo, uid)
            if item is None:
                continue
            if item.status != OPEN:
                out["kept_ticked"] += 1
                continue
            old = TAG.match(item.description)
            description = item.description if old.group(2) == row.cadence else (
                tag_text(row.fid, row.cadence) + item.description[old.end():])
            # no status: local_todo then leaves the tick state exactly as it is
            await todo.async_update_todo_item(make_item(uid=uid, summary=row.summary, due=row.due,
                                                        description=description))
            writes += 1
            out["updated"] += 1
        for row in add:
            uid = str(uuid.uuid4())
            created[uid] = row.fid                        # before the write: a half-done add is still ours
            await todo.async_create_todo_item(make_item(uid=uid, summary=row.summary, status=OPEN, due=row.due,
                                                        description=tag_text(row.fid, row.cadence)))
            writes += 1
            out["added"] += 1
    except Exception as err:                              # type only: a message could quote a chore
        raise Stopped(writes, type(err).__name__) from None
    if done is not None:                                  # forget a finished chore once it is no longer a one-off card
        done &= {r.fid for r in rows if r.cadence == "one_off"}
    out["removed"], out["deleted"] = len(deleted), deleted
    return out


async def purge(todo, created: dict, board: dict | None, done: set, on_delete=None,
                allow_big_purge: bool = False) -> dict:
    """The cycle reset's clean-up (design 3.3), so ticked chores do not pile up. Only ticked items that the keeper's
    own record says it made, and that still carry that tag:
    - its card is gone from the board; or
    - both its tag and the board say one-off (it goes into `done`).
    With no good copy of the board yet, nothing is purged.
    Size guard: if more than max(5, half of the keeper's ticked items here) are card-gone, nothing is deleted and
    `purge_held` says how many there were."""
    out = {"purged_removed": 0, "purged_oneoff": 0, "purge_held": 0, "purged": []}
    if board is None:
        return out

    def mine(item):                                       # ticked, and on record as the keeper's own
        fid = tag_of(item.description)[0]
        return fid is not None and item.status != OPEN and created.get(item.uid) == fid

    def why(item):
        fid, cadence = tag_of(item.description)
        if not mine(item):
            return fid, None
        if fid not in board:
            return fid, "purged_removed"
        if cadence == "one_off" and board[fid] == "one_off":
            return fid, "purged_oneoff"
        return fid, None

    await _look(todo)
    have = list(todo.todo_items or [])
    gone = sum(why(i)[1] == "purged_removed" for i in have)
    if gone > max(BIG_FLOOR, sum(map(mine, have)) // 2) and not allow_big_purge:
        out["purge_held"] = gone
        return out
    try:
        for uid in [i.uid for i in have if why(i)[1]]:
            await _look(todo)
            item = _find(todo, uid)
            if item is None:
                continue
            fid, reason = why(item)                       # unticked since the first look: it stays
            if reason is None:
                continue
            if reason == "purged_oneoff":
                done.add(fid)                             # before the delete, so it can never be added again
            await todo.async_delete_todo_items([uid])
            created.pop(uid, None)
            out[reason] += 1
            out["purged"].append(fid)
            if on_delete:                                 # logged now: a later failure must not hide it
                on_delete(fid)
    except Exception as err:
        raise Stopped(len(out["purged"]), type(err).__name__) from None
    return out


async def reopen(todo, created: dict, active: set, cadence: str, make_item) -> int:
    """A new cycle: untick the keeper's own items of this cadence whose card is still on the board.
    It never deletes (purge does that, and runs first). A ticked item whose card is gone is never unticked."""
    await _look(todo)
    done = 0
    try:
        for item in list(todo.todo_items or []):
            fid, its = tag_of(item.description)
            if item.status == OPEN or its != cadence or fid not in active or created.get(item.uid) != fid:
                continue
            await todo.async_update_todo_item(make_item(uid=item.uid, summary=item.summary, status=OPEN,
                                                        due=item.due, description=item.description))
            done += 1
    except Exception as err:
        raise Stopped(done, type(err).__name__) from None
    return done
RANR_EOF
cat > "$STAGE/component/manifest.json" <<'RANR_EOF'
{
  "domain": "ranr_choresync",
  "name": "RANR chores keeper",
  "version": "1.0.0",
  "dependencies": ["todo"],
  "codeowners": [],
  "iot_class": "local_push",
  "requirements": []
}
RANR_EOF
cat > "$STAGE/component/sensor.py" <<'RANR_EOF'
"""One "last good copy" time per list, and `sensor.ranr_choresync_all`: the oldest of the three.

Only a finished copy moves a stamp (not a tick, not a reset); stamps survive a restart. A missing list makes its
stamp, and "all", unavailable. None of this touches the lists, so ticking goes on however old the stamp is.
"""
from __future__ import annotations

from datetime import datetime

from homeassistant.components.sensor import RestoreSensor, SensorDeviceClass, SensorEntity
from homeassistant.core import HomeAssistant, callback
from homeassistant.helpers.event import async_track_state_change_event
from homeassistant.helpers.start import async_at_started


async def async_setup_platform(hass: HomeAssistant, config, async_add_entities, discovery_info=None) -> None:
    if discovery_info is None:
        return
    data = hass.data["ranr_choresync"]
    async_add_entities([*(CopyStamp(data, slot) for slot in data["lists"]), OldestStamp(data)])


def _there(hass: HomeAssistant, entity_id: str) -> bool:
    state = hass.states.get(entity_id)
    return state is not None and state.state != "unavailable"


class _Base:
    """What both kinds share: redraw when a list comes or goes, and once HA has started."""

    _attr_device_class = SensorDeviceClass.TIMESTAMP
    _attr_should_poll = False

    def _watch(self, lists: list) -> None:
        self.async_on_remove(async_track_state_change_event(self.hass, lists, self._redraw))
        self.async_on_remove(async_at_started(self.hass, self._redraw))

    @callback
    def _redraw(self, _=None) -> None:
        self.async_write_ha_state()


class CopyStamp(_Base, RestoreSensor):
    def __init__(self, data: dict, slot: str) -> None:
        self._data, self._slot = data, slot
        self.entity_id = f"sensor.ranr_choresync_{slot}"
        self._attr_unique_id = f"ranr_choresync_{slot}"
        self._attr_name = f"RANR choresync {slot}"

    async def async_added_to_hass(self) -> None:
        await super().async_added_to_hass()
        last = await self.async_get_last_sensor_data()
        if last is not None and isinstance(last.native_value, datetime):
            self._attr_native_value = last.native_value
        self._data["sensors"][self._slot] = self
        self._watch([self._data["lists"][self._slot]])

    @property
    def available(self) -> bool:
        return _there(self.hass, self._data["lists"][self._slot])

    @callback
    def stamp(self, when: datetime) -> None:
        self._attr_native_value = when
        self.async_write_ha_state()


class OldestStamp(_Base, SensorEntity):
    """What the Chores feed reads. Unknown until all three lists have been copied once."""

    def __init__(self, data: dict) -> None:
        self._data = data
        self.entity_id = "sensor.ranr_choresync_all"
        self._attr_unique_id = "ranr_choresync_all"
        self._attr_name = "RANR choresync all"

    async def async_added_to_hass(self) -> None:
        await super().async_added_to_hass()
        self._watch([*self._data["lists"].values(), *(f"sensor.ranr_choresync_{s}" for s in self._data["lists"])])

    @property
    def available(self) -> bool:
        return all(_there(self.hass, entity_id) for entity_id in self._data["lists"].values())

    @property
    def native_value(self) -> datetime | None:
        stamps = [getattr(self._data["sensors"].get(slot), "native_value", None) for slot in self._data["lists"]]
        return min(stamps) if all(stamps) else None
RANR_EOF
cat > "$STAGE/component/services.yaml" <<'RANR_EOF'
apply:
  fields:
    slot:
      required: true
      selector:
        select:
          options:
            - family
            - child_a
            - child_b
    pulled_at:
      required: true
      example: "2026-12-26T09:00:00+11:00"
      selector:
        text:
    count:
      required: true
      selector:
        number:
          min: 0
          max: 200
          mode: box
    items:
      required: true
      selector:
        object:
    allow_empty:
      selector:
        boolean:
    allow_big_change:
      selector:
        boolean:
reset_cycle:
  fields:
    cadence:
      required: true
      selector:
        select:
          options:
            - daily
            - weekly
    allow_big_purge:
      selector:
        boolean:
RANR_EOF
cat > "$STAGE/ranr_choresync.yaml" <<'RANR_EOF'
# RANR chores copy, house half (marker: ranr-choresync). Ranr's job calls ranr_choresync.apply.
# It writes only these three Local To-do lists. They stay usable however old the copy is.
# Removing the package: its rollback (moves files, never deletes).
ranr_choresync:
  lists:
    family: @family@
    child_a: @child_a@
    child_b: @child_b@

# The Chores feed word (Live / Stale / No feed / Error), by S0a's own rules: line 'chores' in its feed settings.
template:
  - triggers:
      - trigger: homeassistant
        event: start
      - trigger: time_pattern
        minutes: "/1"
      - trigger: state
        entity_id: sensor.ranr_choresync_all
      - trigger: event
        event_type: event_template_reloaded
    actions:
      - variables:
          feed: "{% from 'ranr_s0a.jinja' import info %}{{ info('chores') | from_json }}"
    sensor:
      - name: RANR feed chores
        unique_id: ranr_s0a_chores
        icon: mdi:timer-sand
        state: "{{ feed.state }}"
        attributes:
          last_report: "{{ feed.last_report }}"
          stale_since: "{{ feed.stale_since }}"
          limit_min: "{{ feed.limit_min }}"
RANR_EOF
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "label": "075-choresync",
 "lists": {
  "family": "todo.chores",
  "child_a": "__FP_32a8a67e3160733b09e1befb__",
  "child_b": "__FP_faa3b9464ff96d83cd8b80f1__"
 }
}
RANR_EOF
cat > "$STAGE/common.py" <<'RANR_EOF'
"""Shared by every installer in this set. Runs inside the Debian proot with HA's own Python.

No installer restarts Home Assistant, deletes a file, or prints a token, an address or a config line. A file that
goes out is moved into ranr_backup. Lines before the last one are diagnostics; the last line is `RESULT: ...`.
"""
import argparse
import asyncio
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request


class Refused(Exception):
    """Stop before anything is changed."""


class Undo(Exception):
    """Something of ours is wrong: put things back."""


def diag(*words) -> None:
    print("DIAG", *words, flush=True)


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fp(value: str) -> str:
    return "__FP_" + sha(value.encode())[:24] + "__"


def resolve(text: str, ids) -> str:
    """Put the phone's real ids where the package has fingerprints."""
    wanted = set(re.findall(r"__FP_[0-9a-f]{24}__", text))
    for real in ids:
        mark = fp(real)
        if mark in wanted:
            text = text.replace(mark, real)
            wanted.discard(mark)
    if wanted:
        raise Refused(f"{len(wanted)} of the dashboard's entities are not in HA")
    return text


def stamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


class HA:
    def __init__(self, url: str, token: str):
        self.url, self.token = url.rstrip("/"), token
        handlers = {} if self.url.startswith("http://127.0.0.1") else None
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler(handlers)).open

    def raw(self, path, auth=True, data=None, method=None) -> bytes:
        headers = {"Authorization": "Bearer " + self.token} if auth else {}
        body = None
        if data is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(data).encode()
        with self.open(urllib.request.Request(self.url + path, data=body, headers=headers, method=method), timeout=120) as r:
            return r.read()

    def get(self, path):
        return json.loads(self.raw(path) or b"null")

    def post(self, path, data):
        return json.loads(self.raw(path, data=data, method="POST") or b"null")

    def states(self) -> dict:
        return {s["entity_id"]: s for s in self.get("/api/states")}

    def ws_all(self, *messages):
        """One websocket session; (ok, result-or-error-code) for each message."""
        import aiohttp

        async def go():
            async with aiohttp.ClientSession() as session:
                async with session.ws_connect(self.url.replace("http", "ws", 1) + "/api/websocket",
                                              max_msg_size=64 * 1024 * 1024) as sock:
                    await sock.receive_json()
                    await sock.send_json({"type": "auth", "access_token": self.token})
                    if (await sock.receive_json()).get("type") != "auth_ok":
                        raise ConnectionError("websocket auth")
                    out = []
                    for n, message in enumerate(messages, 1):
                        await sock.send_json({"id": n, **message})
                        while True:
                            reply = await sock.receive_json()
                            if reply.get("id") == n and reply.get("type") == "result":
                                break
                        ok = bool(reply.get("success"))
                        out.append((ok, reply.get("result") if ok else (reply.get("error") or {}).get("code")))
                    return out

        async def bounded():
            return await asyncio.wait_for(go(), 600)

        return asyncio.run(bounded())

    def ws(self, kind: str, **fields):
        """The result of one command; Refused when HA says no."""
        ok, result = self.ws_all({"type": kind, **fields})[0]
        if not ok:
            raise Refused(f"HA refused {kind} ({result})")
        return result

    def need_admin(self) -> None:
        if not (self.ws("auth/current_user") or {}).get("is_admin"):
            raise Refused("the local token is not an administrator's")


def config_report(cfg: pathlib.Path, hass: str):
    """{(kind, domain, message)} of HA's own errors and warnings, or None if its check could not judge."""
    r = subprocess.run([hass, "--script", "check_config", "-c", str(cfg), "--json"],
                       capture_output=True, text=True, timeout=900)
    start = re.search(r"(?m)^\{$", r.stdout)
    if not start or "Fatal error while loading config" in r.stdout:
        return None
    try:
        data = json.JSONDecoder().raw_decode(r.stdout, start.start())[0]
        return {(kind, domain, item) for kind in ("errors", "warnings")
                for domain, items in data[kind].items() for item in items if isinstance(item, str)}
    except (ValueError, KeyError, AttributeError, TypeError):
        return None


def judge_config(before, after) -> str:
    """OK, or BLIND when the check could not judge beforehand; Undo on anything new."""
    if before is None:
        return "BLIND"
    if after is None:
        raise Undo("HA config check stopped working")
    if after - before:
        for row in sorted(after - before):
            diag("config", *[str(x)[:200] for x in row])
        raise Undo("HA config check: new problem in " + ",".join(sorted({d for _, d, _ in after - before})))
    return "OK"


def log_errors(ha: HA, since: float, words) -> str:
    """Errors since the install that name this work. A full 50-row log cannot prove none: then "+"."""
    try:
        rows = ha.ws("system_log/list")
        bad = [r for r in rows if r.get("level") in ("ERROR", "CRITICAL") and r.get("timestamp", 0) >= since]
        ours = [r for r in bad if any(w in " ".join(str(r.get(k)) for k in ("name", "message", "exception", "source")).lower()
                                      for w in words)]
        for r in ours:
            diag("logerr", str(r.get("name"))[:60], str(r.get("message"))[:160])
        diag("log rows", len(rows), "errors since install", len(bad), "ours", len(ours))
        return f"{len(ours)}" + ("+" if len(rows) >= 50 else "")
    except Exception as e:
        diag("logerr-unread", type(e).__name__)
        return "unread"


def served(ha: HA, url: str, want: bytes) -> bool:
    try:
        return ha.raw(url, auth=False) == want
    except urllib.error.URLError as e:
        diag("card-url", type(e).__name__, getattr(e, "code", ""))
        return False


def write(path: pathlib.Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".ranr-new")
    tmp.write_bytes(data)
    tmp.chmod(0o644)
    os.replace(tmp, path)


def archive(cfg: pathlib.Path, rels, label: str, copy: bool = False) -> pathlib.Path:
    """Move (or copy) files into ranr_backup/<label>-<stamp>/. Never deletes."""
    arch = cfg / "ranr_backup" / f"{label}-{stamp()}"
    for rel in rels:
        src = cfg / rel
        if not src.is_file():
            continue
        dest = arch / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        if copy:
            dest.write_bytes(src.read_bytes())
        else:
            os.replace(src, dest)
    return arch


def load_json(path: pathlib.Path, default):
    return json.loads(path.read_text()) if path.is_file() else default


def save_json(path: pathlib.Path, data) -> None:
    write(path, json.dumps(data, indent=1).encode())


def run(label: str, modes, offline=("rollback",), argv=None) -> int:
    """The command line every installer shares. modes = {name: f(args, cfg, ha) -> result text}; "" is install."""
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--hass", default="/opt/havenv312/bin/hass")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    group = ap.add_mutually_exclusive_group()
    for name in modes:
        if name:
            group.add_argument(f"--{name}", dest="mode", action="store_const", const=name)
    ap.set_defaults(mode="")
    args = ap.parse_args(argv)
    cfg = pathlib.Path(args.config)
    token = sys.stdin.read().strip()
    diag_tail = f"diag=work/{label}.diag"
    code = 0
    diag("run", stamp(), "mode", args.mode or "install")
    try:
        ha = None
        if token:
            ha = HA(args.url, token)
            try:
                ha.get("/api/")
            except Exception:
                ha = None
        if ha is None and args.mode not in offline:
            raise Refused("the local HA API did not answer" if token else "no local HA token")
        result = modes[args.mode](args, cfg, ha)
    except Refused as e:
        result, code = f"STOP: {e}; nothing changed", 1
    except Exception as e:                                  # type only: a message could quote a config
        result, code = f"FAILED: {type(e).__name__}", 1
    print(f"RESULT: {label.upper()} {result}; {diag_tail}"[:193], flush=True)
    return code
RANR_EOF
cat > "$STAGE/install_075.py" <<'RANR_EOF'
"""Package 075: the house half of the chores copy.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install_075.py [--config /opt/haconfig] [--check | --rollback]

It adds the ranr_choresync integration, its package file (the three lists and `sensor.ranr_feed_chores`) and one
new `chores` line in S0a's feed settings. It never writes a to-do list. HA's own config check runs before and after;
anything new puts the old files back. It never restarts Home Assistant: the restart is owed. After it the chores
feed reads "No feed" until the first copy.
"""
import json
import pathlib
import time

from common import (HA, Refused, Undo, archive, config_report, diag, judge_config, load_json, log_errors, resolve,
                    run, save_json, sha, write)

HERE = pathlib.Path(__file__).resolve().parent
FEEDS_REL = "custom_templates/ranr_s0a_feeds.jinja"
MACRO_REL = "custom_templates/ranr_s0a.jinja"
PKG_REL = "packages/ranr_choresync.yaml"
COMPONENT = "custom_components/ranr_choresync"
RECORD = "ranr_backup/075.installed.json"
FEED_SENSOR = "sensor.ranr_feed_chores"
STAMPS = ["sensor.ranr_choresync_family", "sensor.ranr_choresync_child_a", "sensor.ranr_choresync_child_b",
          "sensor.ranr_choresync_all"]
FEED = {"kind": "value", "limit": 480, "src": ["sensor.ranr_choresync_all"]}     # Stale after 8 h
FEED_LINE = f"  'chores': {FEED!r},\n"


def spec() -> dict:
    return json.loads((HERE / "stage.json").read_text())


def feeds_of(text: str) -> dict:
    import jinja2
    try:
        return dict(jinja2.Environment().from_string(text).module.FEEDS)
    except Exception:
        raise Refused("the feed settings file is not as expected") from None


def add_feed(text: str) -> str:
    """The same settings with one more line, just before the line that closes FEEDS."""
    old = feeds_of(text)
    end = text.rfind("\n} %}")
    if "chores" in old or end < 0:
        raise Refused("the feed settings file is not as expected")
    head, tail = text[:end + 1], text[end + 1:]
    if not head.rstrip().endswith((",", "{")):
        head = head.rstrip() + ",\n"
    out = head + FEED_LINE + tail
    if feeds_of(out) != dict(old, chores=FEED):
        raise Refused("the edited feed settings do not read back as intended")
    return out


def our_files(lists: dict) -> dict:
    out = {f"{COMPONENT}/{p.name}": p.read_bytes() for p in sorted((HERE / "component").iterdir()) if p.is_file()}
    package = (HERE / "ranr_choresync.yaml").read_text()
    for slot, entity_id in lists.items():
        package = package.replace(f"@{slot}@", entity_id)
    out[PKG_REL] = package.encode()
    return out


def same(cfg: pathlib.Path, rel: str, digest: str) -> bool:
    return (cfg / rel).is_file() and sha((cfg / rel).read_bytes()) == digest


def changed_files(cfg: pathlib.Path, record: dict) -> list:
    """Ours that are no longer as installed. The feed settings are S0a's and get edited: only our line counts."""
    changed = [rel for rel, digest in record["files"].items() if rel != FEEDS_REL and not same(cfg, rel, digest)]
    try:
        line_ok = feeds_of((cfg / FEEDS_REL).read_text()).get("chores") == FEED
    except (OSError, Refused):
        line_ok = False
    return changed + ([] if line_ok else [FEEDS_REL])


def our_sensor(ha: HA) -> bool:
    """After a rollback HA still remembers the sensor this package made: that one is ours to take up again."""
    ok, entry = ha.ws_all({"type": "config/entity_registry/get", "entity_id": FEED_SENSOR})[0]
    return ok and (entry or {}).get("unique_id") == "ranr_s0a_chores"


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    ha.need_admin()
    states = ha.states()
    lists = {slot: resolve(value, states) for slot, value in spec()["lists"].items()}
    missing = [e for e in lists.values() if e not in states]
    if missing:
        raise Refused(f"{len(missing)} of the three chore lists are not there")
    for slot, entity_id in lists.items():
        if (ha.ws("config/entity_registry/get", entity_id=entity_id) or {}).get("platform") != "local_todo":
            raise Refused(f"the {slot} list is not a Local To-do list")
    if not (cfg / FEEDS_REL).is_file() or not (cfg / MACRO_REL).is_file():
        raise Refused("the S0a freshness files are not there")

    record = load_json(cfg / RECORD, None)
    if record and not changed_files(cfg, record):
        return "OK already in place; nothing changed"
    if FEED_SENSOR in states and not record and not our_sensor(ha):
        raise Refused(f"{FEED_SENSOR} already exists and is not ours")
    wanted = our_files(lists)
    for rel, data in wanted.items():
        if (cfg / rel).exists() and (cfg / rel).read_bytes() != data:
            raise Refused(f"{rel} exists and is not ours")
    feeds = (cfg / FEEDS_REL).read_bytes()
    wanted[FEEDS_REL] = add_feed(feeds.decode()).encode()

    since = time.time()
    before = config_report(cfg, args.hass)
    kept = archive(cfg, [FEEDS_REL], "075-replaced", copy=True)
    added = [rel for rel in wanted if rel != FEEDS_REL]
    try:
        for rel, data in wanted.items():
            write(cfg / rel, data)
        checked = judge_config(before, config_report(cfg, args.hass))
    except BaseException as e:
        write(cfg / FEEDS_REL, feeds)
        archive(cfg, added, "075-undone")
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}; no restart"

    save_json(cfg / RECORD, {"at": since, "backup": kept.name, "previous": sha(feeds),
                             "files": {rel: sha(data) for rel, data in wanted.items()}})
    return f"OK chk={checked} files={len(wanted)}; OWED restart HA, then: check; chores reads No feed until first copy"


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "CHECK: not installed"
    changed = changed_files(cfg, record)
    for rel in changed:
        diag("changed", rel)
    action = "ready" if any(d.get("domain") == "ranr_choresync" and {"apply", "reset_cycle"} <= set(d.get("services", {}))
                            for d in ha.get("/api/services")) else "MISSING"
    states = ha.states()
    sensors = sum(entity_id in states for entity_id in STAMPS)
    word = states.get(FEED_SENSOR, {}).get("state", "MISSING")
    logerr = log_errors(ha, record["at"], ("ranr_choresync", "chores sync"))
    stamped = states.get(STAMPS[-1], {}).get("state") not in (None, "unknown", "unavailable")
    ok = (not changed and action == "ready" and sensors == 4 and logerr == "0"
          and word in ("No feed", "Live", "Stale") and (stamped or word == "No feed"))
    return (f"RESTART-CHECK {'OK' if ok else 'CHECK'} LOGERR={logerr} action={action} stamps={sensors}/4 "
            f"feed={word} changed={len(changed)}")


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "NOTHING TO ROLL BACK"
    kept = cfg / "ranr_backup" / record["backup"] / FEEDS_REL
    if not kept.is_file() or sha(kept.read_bytes()) != record["previous"]:
        raise Refused("the backup of the feed settings is not there")
    path = cfg / FEEDS_REL
    now = path.read_bytes() if path.is_file() else b""
    if sha(now) == record["previous"]:
        back = now
    elif sha(now) == record["files"][FEEDS_REL]:
        back = kept.read_bytes()
    else:                                               # someone else edited it since: take out only our line
        text = now.decode()
        if text.count(FEED_LINE) != 1:
            raise Refused(f"{FEEDS_REL} was changed and our line is not as written")
        old = feeds_of(text)
        old.pop("chores")
        back = text.replace(FEED_LINE, "").encode()
        if feeds_of(back.decode()) != old:
            raise Refused(f"{FEEDS_REL} would not read back without our line")
    archive(cfg, [rel for rel in record["files"] if rel != FEEDS_REL] + [RECORD], "075-rolledback")
    if back != now:
        write(path, back)
    return "ROLLED BACK; lists untouched; OWED restart HA"


def main(argv=None) -> int:
    return run(spec()["label"], {"": install, "check": check, "rollback": rollback}, argv=argv)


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
# a stuck run must never block the packages behind it: give up after 25 minutes
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install_075.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 075-choresync FAILED: no result line (stopped or timed out); diag=work/075-choresync.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "075-choresync" "$LAST" "$SELF_SHA"
echo "package 075-choresync done"
