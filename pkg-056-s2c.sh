#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 056-s2c: RANR Home Today tab.
# Never restarts Home Assistant, never deletes. Self-contained.
# SCREEN TESTS (test copy of HA 2026.12.2, Chromium at 411x722, 25/12): all four tabs draw; none taller than 850;
# buttons 48 or more; nothing past the edge; no raw unavailable or unknown; the six-item bottom bar fits.
# NOT PROVEN IN A BROWSER: tapping a light, holding a safe plug, Stop all. That part of the run was stopped for the
# deadline (the never-switch and Stop-all rules passed without a browser). Earlier blank screens were the test
# machine lacking Python parts Home Assistant needs, not this package.
# WHEN LANDING, after the restart, on both phones: every tab opens; Stop all leaves the night-sound speakers playing.
# Source and notes: RANR repo, muse/workers/code/outbox/0060-dashboard-finish.md.
# In Termux on the phone:  bash ~/puller/work/pkg-056-s2c.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-056-s2c.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-056-s2c"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/056-s2c.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "056-s2c" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/ranr-home-today.js" <<'RANR_EOF'
/* RANR Home - stage S2c: the Today tab. Own code. Needs ranr-home-kit.js beside it.
 * A tile with no feed says "No feed"; a stale one says "Stale" and shows no reading.
 * The only actions: tick a shopping item, start or cancel a kitchen timer, stop media (asks first).
 */
import {
  Card, UNUSABLE, actRow, addDays, byDomain, dayLabel, dead, defineOnce, esc, feed, head, lookOf, nameOf, num, parts, plural, row, tile, timeText, usable,
} from './ranr-home-kit.js?v=K1';

export const VERSION = 'S2c-1';

const startMs = (e) => Date.parse(e.start.dateTime || `${e.start.date}T00:00:00`);
const endMs = (e) => Date.parse(e.end.dateTime || `${e.end.date}T00:00:00`);
const startKey = (e, tz) => e.start.date || parts(Date.parse(e.start.dateTime), tz).key;

/** Events from every calendar -> the next one and a seven-day count. */
export function week(events, nowMs, tz) {
  const today = parts(nowMs, tz).key;
  const sorted = [...events].sort((a, b) => startMs(a) - startMs(b));
  const next = sorted.find((e) => endMs(e) > nowMs) || null;
  const days = [];
  for (let i = 0; i < 7; i += 1) {
    const key = addDays(today, i);
    const list = sorted.filter((e) => startKey(e, tz) === key || (e.start.date && e.start.date < key && e.end.date > key));
    days.push({ key, label: dayLabel(key), list });
  }
  return { next, days };
}

export function whenText(e, nowMs, tz) {
  const key = startKey(e, tz);
  const today = parts(nowMs, tz).key;
  const day = key <= today ? 'Today' : key === addDays(today, 1) ? 'Tomorrow' : dayLabel(key);
  return e.start.dateTime ? `${day} ${timeText(startMs(e), tz)}` : day;
}

export const players = (hass, keep) => byDomain(hass, 'media_player').filter((id) => hass.states[id].state === 'playing' && !(keep || []).includes(id));

export function mealsModel(hass, cfg) {
  const f = feed(hass.states, cfg.meals_feed);
  if (f.state !== 'Live') return { state: f.state, since: f.since };
  const read = (id) => (usable(hass.states[id]) && hass.states[id].state.trim() ? hass.states[id].state : null);
  return { state: 'Live', tonight: read(cfg.meals_tonight), tomorrow: read(cfg.meals_tomorrow) };
}

const feedTile = (label, f, word, open) => (f.state === 'Live' && word
  ? tile({ word, label, open })
  : tile({ word: f.state === 'Live' ? 'No feed' : f.state, label, tone: 'grey', look: lookOf(f.state === 'Live' ? 'No feed' : f.state), open }));
const noFeed = (label, open) => tile({ word: 'No feed', label, tone: 'grey', look: 'nofeed', open });

export const TodayCard = Card ? class extends Card {
  _calendars() {
    const skip = this._c.skip_calendars || [];
    return byDomain(this._hass, 'calendar').filter((id) => !skip.includes(id));
  }

  _fetch() {
    const now = Date.now();
    if (!this._hass.callApi || (this._asked && now - this._asked < 300000)) return;
    this._asked = now;
    const range = `start=${encodeURIComponent(new Date(now - 86400000).toISOString())}&end=${encodeURIComponent(new Date(now + 8 * 86400000).toISOString())}`;
    Promise.all(this._calendars().map((id) => this._hass.callApi('GET', `calendars/${id}?${range}`)
      .then((list) => list.map((e) => ({ ...e, calendar: id })))))
      .then((lists) => { this._events = lists.flat(); this._update(true); })
      .catch(() => { this._events = null; this._asked = 0; });
  }

  _todos() {
    const id = this._c.shopping;
    if (!id || !this._hass.states[id] || !this._hass.callWS) return;
    const stamp = this._hass.states[id].state + this._hass.states[id].last_updated;
    if (stamp === this._todoStamp) return;
    this._todoStamp = stamp;
    this._hass.callWS({ type: 'todo/item/list', entity_id: id })
      .then((r) => { this._items = r.items.filter((i) => i.status === 'needs_action'); this._update(true); })
      .catch(() => { this._items = null; this._todoStamp = null; });
  }

  view() {
    const hass = this._hass;
    if (!this.live) return dead('No feed', 'No connection to Home Assistant.');
    this._fetch();
    this._todos();
    const c = this._c;
    const now = Date.now();
    const tz = this.tz;
    const cals = this._calendars();
    const w = week(this._events || [], now, tz);
    let h = '';
    h += this._events && w.next
      ? `<button type="button" class="glass tile" data-open="week"><b>${esc(w.next.summary)}</b><small>Next: ${esc(whenText(w.next, now, tz))} · ${esc(nameOf(hass.states, w.next.calendar))}</small></button>`
      : `<button type="button" class="glass tile look-nofeed tone-grey" data-open="week"><b>${this._events ? 'Nothing coming up' : 'No feed'}</b><small>Next event</small></button>`;
    h += `<div class="glass box"><div class="grid3">${w.days.slice(0, 6).map((d) => tile({ word: this._events ? (d.list.length ? plural(d.list.length, 'event', 'events') : 'Free') : 'No feed', label: d.label, tone: this._events ? 'plain' : 'grey', open: `day:${d.key}` })).join('')}</div></div>`;

    const meals = mealsModel(hass, c);
    const bins = feed(hass.states, c.bins_feed);
    const b = hass.states[c.bins];
    const playing = players(hass, c.keep_playing);
    const timers = byDomain(hass, 'timer');
    const active = timers.find((id) => hass.states[id].state !== 'idle');
    const schedules = byDomain(hass, 'switch').filter((id) => id.startsWith('switch.schedule_'));
    const washer = byDomain(hass, 'sensor').find((id) => /washer.*(state|status)$|washing_machine_(run_state|current_status)$/.test(id));
    const draw = num(hass.states[c.washer_power]);
    const todo = c.shopping && hass.states[c.shopping];
    const cals_missing = (c.kids_feeds || []).map((id) => feed(hass.states, id)).find((f) => f.state !== 'Live');

    h += `<div class="grid">
      ${feedTile('Meals tonight', meals, meals.tonight, 'meals')}
      ${feedTile('Bins', bins, usable(b) ? String(b.state).split(' (')[0] : null, 'bins')}
      ${todo && !UNUSABLE.includes(todo.state) ? tile({ word: plural(Number(todo.state), 'item', 'items'), label: 'Shopping', open: 'shopping' }) : noFeed('Shopping', 'shopping')}
      ${noFeed('Chores', 'chores')}
      ${cals_missing ? tile({ word: cals_missing.state, label: 'Kids: school and care', tone: 'grey', look: lookOf(cals_missing.state), open: 'kids' }) : noFeed('Kids: school and care', 'kids')}
      ${noFeed('Countdown', 'countdown')}
      ${timers.length ? tile({ word: active ? (hass.states[active].state === 'paused' ? 'Paused' : 'Running') : 'Idle', label: nameOf(hass.states, active || timers[0]), tone: active ? 'amber' : 'plain', open: 'timers' }) : noFeed('Timers', 'timers')}
      ${schedules.length ? tile({ word: plural(schedules.filter((id) => hass.states[id].state === 'on').length, 'on', 'on'), label: 'Scheduler', open: 'scheduler' }) : noFeed('Scheduler', 'scheduler')}
      ${washer && usable(hass.states[washer]) ? tile({ word: hass.states[washer].state, label: 'Washer', open: 'washer' }) : tile({ word: 'No feed', label: draw === null ? 'Washer' : `Washer · plug ${Math.round(draw)} W`, tone: 'grey', look: 'nofeed', open: 'washer' })}
      ${tile({ word: playing.length ? plural(playing.length, 'playing', 'playing') : 'Quiet', label: 'Media', tone: playing.length ? 'amber' : 'plain', open: 'media' })}
    </div>`;
    h += `<div class="foot">${esc(cals.length ? `${plural(cals.length, 'calendar', 'calendars')} · ` : '')}RANR Home ${VERSION}</div>`;
    return h;
  }

  sheet(name, arg) {
    const hass = this._hass;
    const c = this._c;
    const now = Date.now();
    const tz = this.tz;
    const w = week(this._events || [], now, tz);
    const eventRow = (e) => row(e.summary, e.start.dateTime ? timeText(startMs(e), tz) : 'All day', 'plain', nameOf(hass.states, e.calendar));
    if (name === 'week' || name === 'day') {
      if (!this._events) return { title: 'Week', body: dead('No feed', 'The calendars could not be read.') };
      const days = name === 'day' ? w.days.filter((d) => d.key === arg) : w.days.filter((d) => d.list.length);
      return { title: name === 'day' && days[0] ? days[0].label : 'This week', body: days.map((d) => head(d.label) + (d.list.map(eventRow).join('') || row('Nothing on', '', 'plain'))).join('') || row('Nothing on', '', 'plain') };
    }
    if (name === 'meals') {
      const m = mealsModel(hass, c);
      return { title: 'Meals', body: m.state === 'Live' ? row('Tonight', m.tonight || 'Not set') + row('Tomorrow', m.tomorrow || 'Not set') : dead(m.state, 'The meals copy has not been renewed, so no meal is shown.') };
    }
    if (name === 'bins') {
      const f = feed(hass.states, c.bins_feed);
      const b = hass.states[c.bins];
      if (f.state !== 'Live' || !usable(b)) return { title: 'Bins', body: dead(f.state === 'Live' ? 'No feed' : f.state) };
      return { title: 'Bins', body: row('Next', b.state) + String(b.attributes.following || '').split('; ').filter(Boolean).map((x) => row('Then', x)).join('') };
    }
    if (name === 'shopping') {
      if (!this._items) return { title: 'Shopping', body: dead('No feed') };
      const more = this._items.length - 8;
      return { title: 'Shopping', body: (this._items.slice(0, 8).map((i) => actRow(i.summary, 'Tick off', 'tick', i.uid)).join('') || row('The list is empty', '', 'plain')) + (more > 0 ? row(`${more} more`, '', 'plain') : '') };
    }
    if (name === 'timers') {
      return {
        title: 'Timers',
        body: byDomain(hass, 'timer').map((id) => {
          const s = hass.states[id];
          const ends = s.state === 'active' && s.attributes.finishes_at ? `Ends ${timeText(Date.parse(s.attributes.finishes_at), tz)}` : s.state === 'paused' ? 'Paused' : 'Not running';
          return row(nameOf(hass.states, id), ends, s.state === 'idle' ? 'plain' : 'amber') + actRow(s.state === 'idle' ? 'Start' : 'Cancel', '', s.state === 'idle' ? 'start' : 'cancel', id);
        }).join('') || dead('No feed'),
      };
    }
    if (name === 'scheduler') {
      const list = byDomain(hass, 'switch').filter((id) => id.startsWith('switch.schedule_'));
      return { title: 'Scheduler', body: list.map((id) => row(nameOf(hass.states, id), hass.states[id].state === 'on' ? 'On' : 'Off', hass.states[id].state === 'on' ? 'amber' : 'grey')).join('') || dead('No feed', 'No schedule is set up yet.') };
    }
    if (name === 'media') {
      const playing = players(hass, c.keep_playing);
      let body = playing.map((id) => row(nameOf(hass.states, id), 'Playing', 'amber', hass.states[id].attributes.media_title || '')).join('') || row('Nothing is playing', '', 'plain');
      if (playing.length) body += `<button type="button" class="btn" data-act="stop" data-arg="all">${this._confirm === 'stop' ? `Tap again to stop ${esc(plural(playing.length, 'player', 'players'))}` : 'Stop all'}</button>`;
      if ((c.keep_playing || []).length) body += '<small class="note">Stop all never touches the night-sound speakers.</small>';
      return { title: 'Media', body };
    }
    const notes = {
      chores: ['Chores', 'The chores copy stopped and has no live source yet.'],
      kids: ['Kids', 'No school or care calendar is in Home Assistant yet.'],
      countdown: ['Countdown', 'No countdown is set up yet.'],
      washer: ['Washer', 'The washer is not connected to Home Assistant yet.'],
    };
    const [title, note] = notes[name] || ['Unknown', ''];
    return { title, body: dead('No feed', note) };
  }

  act(act, arg) {
    if (act === 'tick') this.call('todo', 'update_item', { entity_id: this._c.shopping, item: arg, status: 'completed' });
    else if ((act === 'start' || act === 'cancel') && arg.startsWith('timer.')) this.call('timer', act, { entity_id: arg });
    else if (act === 'stop' && this.confirmed('stop')) {
      const ids = players(this._hass, this._c.keep_playing);
      if (ids.length) this.call('media_player', 'media_stop', { entity_id: ids });
    }
  }
} : null;

defineOnce('ranr-home-today', TodayCard);
RANR_EOF
cat > "$STAGE/30_today.yaml" <<'RANR_EOF'
title: Today
path: today
icon: mdi:calendar-today
type: panel
background: '#05070f'
cards:
  - type: vertical-stack
    cards:
      - type: custom:ranr-home-today
        meals_feed: sensor.ranr_feed_meals
        meals_tonight: input_text.meals_tonight
        meals_tomorrow: input_text.meals_tomorrow
        bins_feed: sensor.ranr_feed_bins
        bins: sensor.ranr_bins_next
        shopping: todo.shopping_list
        washer_power: sensor.washing_machine_plug_power
        kids_feeds:
          - sensor.ranr_feed_cal_routines
          - __FP_b182e019dccdb19e8d917f1b__
        skip_calendars:
          - calendar.workday_sensor_au_calendar
        keep_playing:
          - media_player.kids_room_speaker
          - media_player.middle_room_speaker
          - media_player.hallway_display
      - type: custom:ranr-home-tabs
        hide_top_bar: true
RANR_EOF
cat > "$STAGE/ranr_home_s2c.yaml" <<'RANR_EOF'
# RANR Home - S2c (marker: ranr-home-s2c): loads this tab's card file. Needs a restart.
# Removing it: the package's rollback (moves files, never deletes).
frontend:
  extra_module_url:
    - /local/ranr/ranr-home-today.js?v=S2c-1
RANR_EOF
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "id": "S2c",
 "label": "056-s2c",
 "version": "S2c-1",
 "kit": "K1",
 "files": {
  "www/ranr/ranr-home-today.js": "ranr-home-today.js",
  "dashboards/ranr_home_views/30_today.yaml": "30_today.yaml",
  "packages/ranr_home_s2c.yaml": "ranr_home_s2c.yaml"
 },
 "paths": [
  "today"
 ]
}
RANR_EOF
cat > "$STAGE/ranr-home-kit.js" <<'RANR_EOF'
/* RANR Home - shared kit for the House, Today, Money and Me tabs. Own code, no dependencies.
 * Colours and sizes: muse/design/DESIGN.md (the package lint checks this file against it).
 * Element: custom:ranr-home-tabs - the bottom bar (one button per view), with a "More" button that holds
 * Home Assistant's side menu and the top bar switch. Pure helpers are exported for the unit tests.
 */

export const KIT = 'K1';

export const UNUSABLE = [undefined, null, '', 'unavailable', 'unknown', 'none', 'None', 'no feed', 'No feed'];
export const FEED_STATES = ['Live', 'Stale', 'No feed', 'Error'];
export const usable = (e) => !!e && !UNUSABLE.includes(e.state);
export const esc = (t) => String(t == null ? '' : t).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
export const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
export const nameOf = (states, id) => {
  const e = states[id];
  return (e && e.attributes && e.attributes.friendly_name) || String(id).split('.').pop().replace(/_/g, ' ');
};
export const num = (e) => (usable(e) && Number.isFinite(Number(e.state)) ? Number(e.state) : null);

/** One freshness sensor as {state, since}. No sensor at all is "No feed". */
export function feed(states, id) {
  const e = id ? states[id] : null;
  if (!e) return { state: 'No feed', since: '' };
  return { state: FEED_STATES.includes(e.state) ? e.state : 'Error', since: (e.attributes || {}).stale_since || '' };
}

export function parts(ms, tz) {
  const f = new Intl.DateTimeFormat('en-AU', { timeZone: tz, weekday: 'short', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
  const p = {};
  for (const x of f.formatToParts(new Date(ms))) p[x.type] = x.value;
  p.h = Number(p.hour) % 24;
  p.key = `${p.year}-${p.month}-${p.day}`;
  return p;
}
export const timeText = (ms, tz) => { const p = parts(ms, tz); return `${((p.h + 11) % 12) + 1}:${p.minute} ${p.h < 12 ? 'am' : 'pm'}`; };
export const addDays = (key, n) => new Date(Date.parse(key + 'T00:00:00Z') + n * 86400000).toISOString().slice(0, 10);
const WEEK = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
export const dayLabel = (key) => `${WEEK[new Date(key + 'T00:00:00Z').getUTCDay()]} ${key.slice(8, 10)}/${key.slice(5, 7)}`;

/** The entities a person should see: in the registry view, not hidden, not a config or diagnostic one. */
export function shown(hass, id) {
  const r = hass.entities && hass.entities[id];
  return !r || (!r.hidden && !r.entity_category);
}
export const byDomain = (hass, domain) => Object.keys(hass.states).filter((id) => id.startsWith(domain + '.') && shown(hass, id)).sort();
export const byClass = (hass, domain, cls) => byDomain(hass, domain).filter((id) => (hass.states[id].attributes || {}).device_class === cls);

/** The area an entity is in: its own, else its device's. Read from Home Assistant, never guessed. */
export function areaOf(hass, id) {
  const r = hass.entities && hass.entities[id];
  if (!r) return null;
  if (r.area_id) return r.area_id;
  const d = r.device_id && hass.devices && hass.devices[r.device_id];
  return (d && d.area_id) || null;
}

/** Plugs that must never be switched from a screen. */
export const NEVER_TOGGLE = /never|zigbee|slzb|coordinator|radio|router|modem|server|nlaptop|phoenix|(^|[._])pc_/i;
const SWITCH_NOISE = /child_lock|do_not_disturb|ir_blaster|permit_join|cloud_|led_disabled|learn|beep/i;
export const plugs = (hass) => byDomain(hass, 'switch').filter((id) => !SWITCH_NOISE.test(id) && (/plug|strip|outlet/i.test(id) || (hass.states[id].attributes || {}).device_class === 'outlet'));
export const mayToggle = (id) => id.startsWith('switch.') && !NEVER_TOGGLE.test(id) && !SWITCH_NOISE.test(id);

export const lookOf = (state) => ({ Live: 'live', Stale: 'stale', 'No feed': 'nofeed', Error: 'error' }[state] || 'error');
export const row = (left, right, tone = 'plain', small = '') => `<div class="row tone-${tone}"><span><b>${esc(left)}</b>${small ? `<small>${esc(small)}</small>` : ''}</span><em>${esc(right)}</em></div>`;
export const actRow = (left, right, act, arg, tone = 'plain', small = '', hold = false) => `<button type="button" class="row act tone-${tone}" data-${hold ? 'hold' : 'act'}="${esc(act)}" data-arg="${esc(arg)}"><span><b>${esc(left)}</b>${small ? `<small>${esc(small)}</small>` : ''}</span><em>${esc(right)}</em></button>`;
export const tile = (o) => `<button type="button" class="glass tile tone-${o.tone || 'plain'} look-${o.look || 'live'}"${o.open ? ` data-open="${esc(o.open)}"` : ''}${o.act ? ` data-act="${esc(o.act)}" data-arg="${esc(o.arg || '')}"` : ''}><b>${esc(o.word)}</b><small>${esc(o.label)}</small></button>`;
export const dead = (state, note) => `<div class="dead look-${lookOf(state)}"><b>${esc(state)}</b>${note ? `<small>${esc(note)}</small>` : ''}</div>`;
export const head = (text, right = '') => `<div class="head"><b>${esc(text)}</b>${right ? `<small>${esc(right)}</small>` : ''}</div>`;

export const CSS = `
  :host{display:block;font-family:Roboto,system-ui,sans-serif;color:#F2F5F9}
  *{box-sizing:border-box}
  button{font:inherit;color:inherit;text-align:left;cursor:pointer;margin:0;-webkit-user-select:none;user-select:none}
  b{font-weight:600} small{display:block;font-size:14px;color:#B4BDCC;line-height:1.3}
  .tone-green{--c:#3DDC84}.tone-amber{--c:#FFB020}.tone-red{--c:#FF5C5C}.tone-grey{--c:#8A94A6}.tone-plain{--c:#F2F5F9}
  .tab{display:flex;flex-direction:column;gap:8px;padding:8px 12px 0}
  .glass{background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.14);border-radius:20px}
  .look-stale{background:rgba(120,130,150,.10);box-shadow:inset 4px 0 0 #FFB020}
  .look-nofeed{background:rgba(120,130,150,.08);border:1px dashed rgba(160,170,190,.45)}
  .look-error{box-shadow:inset 0 0 0 2px #FF5C5C}
  .grid{display:grid;grid-template-columns:1fr 1fr;gap:8px}
  .grid3{display:grid;grid-template-columns:1fr 1fr 1fr;gap:8px}
  .tile{min-height:60px;padding:8px 12px;width:100%;min-width:0;display:block}
  .tile b{display:block;font-size:16px;line-height:1.25;color:var(--c);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .head{display:flex;justify-content:space-between;align-items:baseline;gap:8px;padding:4px 4px 0}
  .head b{font-size:16px}
  .box{display:flex;flex-direction:column;gap:2px;padding:6px 8px}
  .row{display:flex;justify-content:space-between;align-items:center;gap:10px;min-height:48px;padding:4px 6px;border:0;border-bottom:1px solid rgba(225,225,225,.12);background:none;width:100%;border-left:3px solid var(--c)}
  .row span{min-width:0}.row em{font-style:normal;text-align:right;color:var(--c)}
  .row.tone-plain{border-left-color:transparent}
  .btn{min-height:48px;padding:0 14px;border-radius:20px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);text-align:center;font-weight:600;width:100%}
  .dead{padding:12px;border-radius:12px}
  .dead b{display:block}
  .note{padding:0 6px}
  .foot{font-size:14px;color:#8A94A6;text-align:center;min-height:18px}
  .back{position:fixed;inset:0;z-index:5;background:rgba(17,17,17,.8);display:flex;flex-direction:column;justify-content:flex-end}
  .sheet{background:rgba(22,28,54,.78);border:1px solid rgba(255,255,255,.14);border-radius:28px;max-height:calc(100% - 48px);overflow-y:auto;padding:12px 12px calc(12px + var(--safe-area-inset-bottom, 0px))}
  .sheet header{display:flex;justify-content:space-between;align-items:center;gap:8px;padding:0 4px 8px}
  .sheet header b{font-size:18px}
  .sheet header button{min-width:48px;min-height:48px;border-radius:20px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);text-align:center;padding:0 14px}
  .pop{display:flex;flex-direction:column;gap:6px;background:#1c1c1c;border-radius:12px;padding:8px 10px;color:#e1e1e1;font-size:16px}
  .pop small{color:#9b9b9b}
`;

const hasDom = typeof window !== 'undefined' && typeof document !== 'undefined' && typeof customElements !== 'undefined';
export const HOLD_MS = 700;

export function navigate(path, replace = false) {
  history[replace ? 'replaceState' : 'pushState'](null, '', path);
  window.dispatchEvent(new CustomEvent('location-changed', { detail: { replace } }));
}

const whenCore = () => Promise.race([customElements.whenDefined('home-assistant'), new Promise((r) => setTimeout(r, 10000))]);
export const defineOnce = (tag, cls) => { if (hasDom) whenCore().then(() => { if (!customElements.get(tag)) customElements.define(tag, cls); }); };

/** A tab card: draws `view()` and, when one is open, a sheet `sheet(name, arg)` over it.
 *  Taps: data-open="name:arg" opens a sheet, data-act="x" calls act(x, arg), data-hold="x" needs a long press. */
export const Card = hasDom ? class extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({ mode: 'open' });
    this._c = {};
    this._open = null;
    this.shadowRoot.addEventListener('click', (e) => this._click(e));
    this.shadowRoot.addEventListener('pointerdown', (e) => this._down(e));
    for (const ev of ['pointerup', 'pointercancel', 'pointerleave']) this.shadowRoot.addEventListener(ev, () => clearTimeout(this._holding));
  }

  setConfig(c) { this._c = c || {}; this._sig = ''; }
  set hass(h) { this._hass = h; this._update(); }
  getCardSize() { return 12; }
  connectedCallback() { this._timer = setInterval(() => this._update(), 5000); this._sig = ''; this._update(); }
  disconnectedCallback() { clearInterval(this._timer); clearTimeout(this._holding); this._open = null; }

  get tz() { return this._hass.config.time_zone; }
  get live() { return this._hass.connected !== false; }
  /** Every state change can matter here (tiles are found by domain), so the signature is the states object. */
  _update(force = false) {
    if (!this._hass) return;
    const sig = `${Math.floor(Date.now() / 30000)}|${this.live}`;
    if (!force && this._states === this._hass.states && sig === this._sig) return;
    this._states = this._hass.states;
    this._sig = sig;
    this._render();
  }

  _render() {
    let inner = '';
    let sheet = '';
    try {
      inner = this.view();
      if (this._open) {
        const s = this.sheet(this._open.name, this._open.arg);
        sheet = `<div class="back" data-close="1"><div class="sheet" role="dialog"><header><b>${esc(s.title)}</b><button type="button" data-close="1">Close</button></header><div class="pop">${s.body}</div></div></div>`;
      }
    } catch (e) {
      inner = `<div class="dead look-error"><b>Error</b><small>This tab could not be drawn.</small></div>`;
      console.error('ranr-home', e);
    }
    const scroll = this.shadowRoot.querySelector('.sheet');
    const top = scroll ? scroll.scrollTop : 0;
    this.shadowRoot.innerHTML = `<style>${CSS}</style><div class="tab">${inner}</div>${sheet}`;
    const after = this.shadowRoot.querySelector('.sheet');
    if (after) after.scrollTop = top;
  }

  _down(e) {
    const b = e.target.closest('[data-hold]');
    clearTimeout(this._holding);
    if (!b || !this.live) return;
    const { hold, arg } = b.dataset;
    this._holding = setTimeout(() => { this.act(hold, arg); this._update(true); }, HOLD_MS);
  }

  _click(e) {
    const t = e.target;
    if (t.dataset && t.dataset.close) { this._open = null; this._confirm = null; this._render(); return; }
    const o = t.closest('[data-open]');
    if (o) {
      const [name, ...rest] = o.dataset.open.split(':');
      this._open = { name, arg: rest.join(':') };
      this._confirm = null;
      this._render();
      return;
    }
    const a = t.closest('[data-act]');
    if (a && this.live) { this.act(a.dataset.act, a.dataset.arg); this._update(true); }
  }

  /** true when `key` has been tapped twice within five seconds: the "asks first" rule. */
  confirmed(key) {
    if (this._confirm === key) { clearTimeout(this._confirmTimer); this._confirm = null; return true; }
    this._confirm = key;
    clearTimeout(this._confirmTimer);
    this._confirmTimer = setTimeout(() => { this._confirm = null; this._update(true); }, 5000);
    return false;
  }

  call(domain, service, data) { return this._hass.callService(domain, service, data); }
  view() { return ''; }
  sheet() { return { title: 'Unknown', body: '' }; }
  act() {}
} : null;

/* ------------------------------------------------------------------ chassis: the bottom bar */

/** One button per view this person would get a tab for (no subviews, no hidden views). */
export function navTabs(views, prefix, path, userId) {
  if (!Array.isArray(views)) return [];
  const all = views.map((v, i) => ({ v: v || {}, i, seg: v && v.path ? String(v.path) : String(i) }));
  const here = String(path || '').slice(String(prefix || '').length).replace(/^\/+/, '').split('/')[0];
  const cur = here === '' ? all[0] : all.find((x) => x.seg === here || String(x.i) === here);
  const allowed = (v) => !v.subview && v.visible !== false && (!Array.isArray(v.visible) || v.visible.some((u) => u && u.user === userId));
  return all.filter((x) => allowed(x.v)).map((x) => ({ title: x.v.title || 'View ' + (x.i + 1), icon: x.v.icon || 'mdi:circle-small', path: prefix + '/' + x.seg, current: x === cur }));
}

const NAV_CSS = `
  :host{display:block;height:68px;font-family:Roboto,system-ui,sans-serif}
  .nav{position:fixed;left:0;right:0;bottom:0;z-index:3;display:flex;gap:4px;padding:6px 8px calc(6px + var(--safe-area-inset-bottom, 0px));background:#111111;border-top:1px solid rgba(255,255,255,.14)}
  button{flex:1 1 0;min-width:48px;min-height:52px;padding:2px 0;border-radius:20px;border:1px solid transparent;background:none;color:#B4BDCC;font:500 14px Roboto,system-ui,sans-serif;cursor:pointer;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px}
  button ha-icon{--mdc-icon-size:22px}
  button[aria-current=page]{color:#F2F5F9;border-color:#F2F5F9}
  button.more{flex:0 0 48px}
  .menu{position:fixed;right:8px;bottom:calc(76px + var(--safe-area-inset-bottom, 0px));z-index:4;display:flex;flex-direction:column;gap:6px;background:#111111;border:1px solid rgba(255,255,255,.14);border-radius:20px;padding:8px}
  .menu button{flex:none;min-width:180px;flex-direction:row;border-color:rgba(255,255,255,.14);background:rgba(255,255,255,.08)}
`;

if (hasDom) {
  const BAR_KEY = 'ranr_top_bar';
  const HIDE_ID = 'ranr-home-hide-top-bar';
  const HIDE_CSS = '.header{display:none !important}hui-view-container{--header-height:0px !important;padding-top:calc(var(--safe-area-inset-top, 0px) + var(--view-container-padding-top, 0px)) !important}';
  const navCards = new Set();
  const hiddenRoots = new Set();
  const huiRootOf = (el) => { let n = el; while (n && n.localName !== 'hui-root') n = n.parentNode || n.host; return n || null; };
  const barShown = () => { try { return sessionStorage.getItem(BAR_KEY) === 'show'; } catch (e) { return false; } };

  const applyTopBar = () => {
    const want = new Set();
    for (const card of navCards) {
      const root = card.isConnected ? huiRootOf(card) : null;
      if (root && !barShown() && card._c.hide_top_bar && !(root.lovelace && root.lovelace.editMode)) want.add(root);
    }
    let changed = false;
    for (const root of hiddenRoots) {
      if (want.has(root)) continue;
      const st = root.shadowRoot.getElementById(HIDE_ID);
      if (st) st.remove();
      hiddenRoots.delete(root);
      changed = true;
    }
    for (const root of want) {
      const sr = root.shadowRoot;
      if (!sr || !sr.querySelector('.header') || !sr.querySelector('hui-view-container')) continue;   // fail open
      if (!sr.getElementById(HIDE_ID)) {
        const st = document.createElement('style');
        st.id = HIDE_ID;
        st.textContent = HIDE_CSS;
        sr.appendChild(st);
        changed = true;
      }
      hiddenRoots.add(root);
    }
    if (changed) window.dispatchEvent(new Event('resize'));
  };
  const schedule = () => setTimeout(applyTopBar, 0);

  class RanrHomeTabs extends HTMLElement {
    constructor() {
      super();
      this.attachShadow({ mode: 'open' });
      this._c = {};
      this._menu = false;
      this._on = () => { this._menu = false; this._render(); schedule(); };
    }
    setConfig(c) { this._c = c || {}; this._on(); }
    set hass(h) { const first = !this._hass; this._hass = h; if (first) this._render(); }
    getCardSize() { return 1; }
    connectedCallback() {
      navCards.add(this);
      window.addEventListener('location-changed', this._on);
      window.addEventListener('popstate', this._on);
      this._on();
    }
    disconnectedCallback() {
      navCards.delete(this);
      window.removeEventListener('location-changed', this._on);
      window.removeEventListener('popstate', this._on);
      schedule();
    }
    _render() {
      const root = huiRootOf(this);
      const views = root && root.lovelace && root.lovelace.config && root.lovelace.config.views;
      const prefix = (root && root.route && root.route.prefix) || '/' + location.pathname.split('/')[1];
      const tabs = navTabs(views, prefix, location.pathname, this._hass && this._hass.user && this._hass.user.id);
      this.shadowRoot.innerHTML = `<style>${NAV_CSS}</style><nav class="nav"></nav>${this._menu ? '<div class="menu"></div>' : ''}`;
      const add = (parent, label, icon, run, cls, current) => {
        const el = document.createElement('button');
        el.type = 'button';
        if (icon) { const i = document.createElement('ha-icon'); i.setAttribute('icon', icon); el.appendChild(i); }
        el.appendChild(document.createTextNode(label));
        if (cls) el.className = cls;
        if (current) el.setAttribute('aria-current', 'page');
        el.addEventListener('click', run);
        parent.appendChild(el);
      };
      const bar = this.shadowRoot.querySelector('.nav');
      for (const t of tabs) add(bar, t.title, t.icon, () => navigate(t.path, true), '', t.current);
      add(bar, 'More', 'mdi:dots-vertical', () => { this._menu = !this._menu; this._render(); }, 'more', false);
      const menu = this.shadowRoot.querySelector('.menu');
      if (menu) {
        add(menu, 'Menu', '', () => { this._menu = false; this._render(); this.dispatchEvent(new Event('hass-toggle-menu', { bubbles: true, composed: true })); });
        add(menu, barShown() ? 'Hide top bar' : 'Show top bar', '', () => {
          try { sessionStorage.setItem(BAR_KEY, barShown() ? '' : 'show'); } catch (e) { /* private mode */ }
          this._menu = false; this._render(); schedule();
        });
      }
    }
  }
  defineOnce('ranr-home-tabs', RanrHomeTabs);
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
cat > "$STAGE/install_view.py" <<'RANR_EOF'
"""RANR Home: add one tab stage (S2b House, S2c Today, S2d Me + Money) to the live S2a dashboard.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install_view.py [--config /opt/haconfig] [--check | --rollback]

The stage is described by stage.json beside this file. The first of these stages turns the one-file dashboard into
a folder of views (the Now view is carried over, its bottom bar swapped for the five-tab bar, and the original file
is kept in ranr_backup). Each stage then adds only its own view files, card module and package file, so they can
land in any order. --rollback takes this stage out again; taking out the last one puts the original file back.
S2b also files entities into rooms from the accepted name draft, only where an entity has no room yet.
"""
import json
import os
import pathlib
import re
import time

from common import (HA, Refused, Undo, archive, config_report, diag, fp, judge_config, load_json, log_errors, resolve,
                    run, save_json, served, sha, write)

HERE = pathlib.Path(__file__).resolve().parent
DASH = "dashboards/ranr_home.yaml"
VIEWS = "dashboards/ranr_home_views"
NOW = f"{VIEWS}/10_now.yaml"
KIT = "www/ranr/ranr-home-kit.js"
RECORD = "ranr_backup/dash.installed.json"
ORIGINAL = "ranr_backup/dash-original/ranr_home.yaml"
S2A_RECORD = "ranr_backup/S2a.installed.json"
SHELL = ("# RANR Home: one file per tab, in ranr_home_views/ (added from stage S2b on). The single-file original is\n"
         "# kept in ranr_backup/dash-original/.\n"
         "title: RANR Home\n"
         "views: !include_dir_list ranr_home_views\n")


def spec() -> dict:
    return json.loads((HERE / "stage.json").read_text())


def url_of(rel: str, version: str) -> str:
    return "/local/" + rel[len("www/"):] + "?v=" + version


def split_now(text: str) -> str:
    """The S2a dashboard's one view as its own file, with the five-tab bar."""
    head, mark, body = text.partition("\nviews:\n")
    lines = body.rstrip("\n").split("\n")
    if not mark or not lines[0].startswith("  - "):
        raise Refused("the dashboard file is not in the shape stage S2a left it")
    if any(x.startswith("  - ") for x in lines[1:]):
        raise Refused("the dashboard file already has more than one view")
    out = [lines[0][4:]]
    for line in lines[1:]:
        if line and not line.startswith("    "):
            raise Refused("the dashboard file is not in the shape stage S2a left it")
        out.append(line[4:])
    now = "\n".join(out) + "\n"
    if "type: custom:ranr-home-nav\n" not in now:
        raise Refused("the Now view has no bottom bar to swap")
    return now.replace("type: custom:ranr-home-nav\n", "type: custom:ranr-home-tabs\n")


def load_dashboard(cfg: pathlib.Path) -> list:
    from homeassistant.util.yaml import load_yaml_dict
    return load_yaml_dict(str(cfg / DASH)).get("views") or []


def gate(cfg: pathlib.Path, ha: HA, states: dict, stage: dict) -> None:
    conf = cfg / "configuration.yaml"
    if not conf.is_file() or not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$", conf.read_text(), re.M):
        raise Refused("configuration.yaml does not load packages/")
    if not (cfg / S2A_RECORD).is_file() or not (cfg / DASH).is_file():
        raise Refused("stage S2a is not in place")
    missing = [e for e in stage.get("needs", []) if e not in states]
    if missing:
        diag("missing", *missing)
        raise Refused(stage.get("needs_why", f"{len(missing)} sensors missing"))


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    stage = spec()
    name = stage["id"]
    states = ha.states()
    gate(cfg, ha, states, stage)
    record = load_json(cfg / RECORD, {"stages": {}, "shared": {}})
    mine = record["stages"].get(name, {}).get("files", {})

    wanted = {}
    for rel, src in stage["files"].items():
        data = (HERE / src).read_bytes()
        if rel.startswith(VIEWS):
            data = resolve(data.decode(), states).encode()
        wanted[rel] = data

    single = (cfg / DASH).read_text()
    convert = "!include_dir_list ranr_home_views" not in single
    shared = {}
    if convert:
        s2a = load_json(cfg / S2A_RECORD, {}).get("files", {})
        if s2a.get(DASH) != sha(single.encode()):
            raise Refused("the dashboard file was changed by hand since S2a")
        if (cfg / VIEWS).exists() and any((cfg / VIEWS).iterdir()):
            raise Refused("the views folder is already in use")
        shared[NOW] = split_now(single).encode()
        shared[DASH] = SHELL.encode()
    kit = (HERE / "ranr-home-kit.js").read_bytes()
    if (cfg / KIT).is_file() and (cfg / KIT).read_bytes() != kit:
        if record["shared"].get(KIT) != sha((cfg / KIT).read_bytes()):
            raise Refused(f"{KIT} exists and is not ours")
    shared[KIT] = kit

    writes = {}
    for rel, data in {**shared, **wanted}.items():
        dest = cfg / rel
        if dest.is_file() and dest.read_bytes() == data:
            continue
        known = mine.get(rel) if rel in wanted else record["shared"].get(rel)
        if dest.is_file() and rel != DASH and known != sha(dest.read_bytes()):
            raise Refused(f"{rel} exists and is not ours")
        writes[rel] = data

    since = record.get("installed_at") or time.time()
    checked = "OK"
    undo_label = f"{name}-undone"
    kept = archive(cfg, [r for r in writes if (cfg / r).is_file()], f"{name}-replaced", copy=True)
    fresh = [r for r in writes if not (cfg / r).is_file()]
    record_before = json.dumps(record)
    try:
        if writes:
            before = config_report(cfg, args.hass)
            if convert:
                write(cfg / ORIGINAL, single.encode())
                record["orig_sha"] = sha(single.encode())
            for rel, data in writes.items():
                write(cfg / rel, data)
            checked = judge_config(before, config_report(cfg, args.hass))
        views = load_dashboard(cfg)
        paths = [v.get("path") for v in views]
        if paths[:1] != ["now"] or any(p not in paths for p in stage["paths"]):
            raise Undo("the dashboard does not load with its tabs")
        if convert:
            from homeassistant.util.yaml import load_yaml_dict
            old = load_yaml_dict(str(cfg / ORIGINAL))["views"][0]
            new = json.loads(json.dumps(views[0]).replace('"custom:ranr-home-tabs"', '"custom:ranr-home-nav"'))
            if new != json.loads(json.dumps(old)):
                raise Undo("the Now tab changed while it was moved")
        for rel in [KIT, *[r for r in wanted if r.startswith("www/")]]:
            version = stage["kit"] if rel == KIT else stage["version"]
            if not served(ha, url_of(rel, version), (cfg / rel).read_bytes()):
                raise Undo("Home Assistant does not serve a card file")
    except BaseException as e:
        archive(cfg, fresh, undo_label)
        for rel in writes:
            if (kept / rel).is_file():
                write(cfg / rel, (kept / rel).read_bytes())
        if (cfg / DASH).is_file():
            os.utime(cfg / DASH)
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}; no restart"

    record = json.loads(record_before)
    record["installed_at"] = since
    if convert:
        record["orig_sha"] = sha(single.encode())
    record["shared"].update({rel: sha(data) for rel, data in shared.items()})
    record["stages"].setdefault(name, {})["files"] = {rel: sha(data) for rel, data in wanted.items()}
    record["stages"][name]["paths"] = stage["paths"]
    save_json(cfg / RECORD, record)
    os.utime(cfg / DASH)                                    # HA re-reads a YAML dashboard when this file's time moves

    extra = ""
    if stage.get("rooms"):
        try:
            extra = " " + file_rooms(cfg, ha, record)
        except Refused as e:
            extra = f" rooms=NOT-DONE({e})"
        except Exception as e:
            extra = f" rooms=FAILED({type(e).__name__})"
    verdict = "OK" if checked == "OK" and "NOT-DONE" not in extra and "FAILED" not in extra else "CHECK"
    return f"{verdict} chk={checked} files={len(wanted)}{extra}; OWED restart HA, then: check"


def file_rooms(cfg: pathlib.Path, ha: HA, record: dict) -> str:
    """Put entities with no room into the room the accepted name draft gives them. Never moves one that has a room."""
    ha.need_admin()
    draft = json.loads((HERE / "rooms.json").read_text())
    entities = ha.ws("config/entity_registry/list")
    devices = {d["id"]: d for d in ha.ws("config/device_registry/list")}
    areas = {fp(a["area_id"]): a["area_id"] for a in ha.ws("config/area_registry/list")}
    done = record.get("rooms", {})
    messages, todo, already, noarea = [], [], 0, 0
    for e in entities:
        mark = draft.get(fp(e["entity_id"]))
        if not mark:
            continue
        area = areas.get(mark)
        if not area:
            noarea += 1
        elif e.get("area_id") or (devices.get(e.get("device_id")) or {}).get("area_id"):
            already += 1
        else:
            todo.append((e["entity_id"], area))
            messages.append({"type": "config/entity_registry/update", "entity_id": e["entity_id"], "area_id": area})
    refused = 0
    if messages:
        for (entity_id, area), (ok, _) in zip(todo, ha.ws_all(*messages)):
            if ok:
                done[entity_id] = area
            else:
                refused += 1
    record["rooms"] = done
    save_json(cfg / RECORD, record)
    found = len(todo) + already + noarea
    diag("rooms draft", len(draft), "in registry", found, "assigned", len(todo) - refused, "had one", already,
         "area gone", noarea, "refused", refused)
    return f"rooms={len(todo) - refused}/{len(draft)} had={already} noreg={len(draft) - found}" + (f" refused={refused}" if refused else "")


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    stage = spec()
    record = load_json(cfg / RECORD, {"stages": {}, "shared": {}})
    mine = record["stages"].get(stage["id"])
    if not mine:
        return "CHECK: not installed"
    files = {**record["shared"], **mine["files"]}
    changed = [r for r, h in files.items() if not (cfg / r).is_file() or sha((cfg / r).read_bytes()) != h]
    for rel in changed:
        diag("changed", rel)
    config = ha.ws("lovelace/config", url_path="ranr-home", force=True)
    paths = [v.get("path") for v in config.get("views", [])]
    dash = "loaded" if all(p in paths for p in ["now", *stage["paths"]]) else "NOT-LOADED"
    page = ha.raw("/", auth=False).decode(errors="replace")
    modules = [r for r in mine["files"] if r.startswith("www/")]
    listed = "listed" if all(url_of(r, stage["version"]) in page for r in modules) else "NOT-LISTED"
    js = "served" if all((cfg / r).is_file() and served(ha, url_of(r, stage["version"]), (cfg / r).read_bytes()) for r in modules) else "NOT-SERVED"
    logerr = log_errors(ha, record.get("installed_at", 0), ("ranr_home", "ranr-home", "lovelace"))
    rooms = f" rooms={len(record.get('rooms', {}))}" if stage.get("rooms") else ""
    ok = not changed and dash == "loaded" and listed == "listed" and js == "served" and logerr == "0"
    return f"RESTART-CHECK {'OK' if ok else 'CHECK'} LOGERR={logerr} dash={dash} module={listed} js={js} changed={len(changed)} tabs={len(paths)}{rooms}"


def unfile_rooms(cfg: pathlib.Path, ha, record: dict) -> str:
    done = record.get("rooms", {})
    if not done:
        return ""
    if ha is None:
        return f" rooms=LEFT({len(done)}: HA not answering)"
    current = {e["entity_id"]: e.get("area_id") for e in ha.ws("config/entity_registry/list")}
    back = [e for e, area in done.items() if current.get(e) == area]      # one moved since by a person stays put
    if back:
        ha.ws_all(*[{"type": "config/entity_registry/update", "entity_id": e, "area_id": None} for e in back])
    record["rooms"] = {}
    return f" rooms-cleared={len(back)}"


def rollback(args, cfg: pathlib.Path, ha) -> str:
    stage = spec()
    record = load_json(cfg / RECORD, {"stages": {}, "shared": {}})
    mine = record["stages"].get(stage["id"])
    if not mine:
        return "NOTHING TO ROLL BACK"
    extra = unfile_rooms(cfg, ha, record) if stage.get("rooms") else ""
    record["stages"].pop(stage["id"])
    archive(cfg, mine["files"], f"{stage['id']}-rolledback")
    if not record["stages"]:
        original = cfg / ORIGINAL
        if original.is_file() and sha(original.read_bytes()) == record.get("orig_sha"):
            archive(cfg, [NOW, KIT], f"{stage['id']}-rolledback")
            write(cfg / DASH, original.read_bytes())
            record["shared"] = {}
            extra += " original=restored"
    if (cfg / DASH).is_file():
        os.utime(cfg / DASH)
    save_json(cfg / RECORD, record)
    return f"ROLLED BACK files={len(mine['files'])}{extra}; OWED restart HA"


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
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install_view.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 056-s2c FAILED: no result line (stopped or timed out); diag=work/056-s2c.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
case "$LAST" in "HIDE OK "*) LAST=${LAST%; diag=*} ;; esac
puller_report "056-s2c" "$LAST" "$SELF_SHA"
echo "package 056-s2c done"
