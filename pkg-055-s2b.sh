#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 055-s2b: RANR Home House tab, and rooms filed from the accepted name draft.
# Never restarts Home Assistant, never deletes. Self-contained.
# SCREEN TESTS (test copy of HA 2026.12.2, Chromium at 411x722, 25/12): all four tabs draw; none taller than 850;
# buttons 48 or more; nothing past the edge; no raw unavailable or unknown; the six-item bottom bar fits.
# NOT PROVEN IN A BROWSER: tapping a light, holding a safe plug, Stop all. That part of the run was stopped for the
# deadline (the never-switch and Stop-all rules passed without a browser). Earlier blank screens were the test
# machine lacking Python parts Home Assistant needs, not this package.
# WHEN LANDING, after the restart, on both phones: every tab opens; one light tap works; one plug hold works.
# Source and notes: RANR repo, muse/workers/code/outbox/0060-dashboard-finish.md.
# In Termux on the phone:  bash ~/puller/work/pkg-055-s2b.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-055-s2b.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-055-s2b"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/055-s2b.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "055-s2b" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/ranr-home-house.js" <<'RANR_EOF'
/* RANR Home - stage S2b: the House tab. Own code. Needs ranr-home-kit.js beside it.
 * Rooms come from Home Assistant's own area registry at run time: nothing here guesses a room.
 * The only actions: lights on/off/toggle, and a long press on a plug that is safe to switch.
 */
import {
  Card, actRow, areaOf, byClass, byDomain, dead, defineOnce, esc, head, mayToggle, nameOf, num, plugs, plural, row, shown, tile, timeText,
} from './ranr-home-kit.js?v=K1';

export const VERSION = 'S2b-1';

export function lights(hass) {
  return byDomain(hass, 'light').map((id) => {
    const s = hass.states[id].state;
    return { id, name: nameOf(hass.states, id), state: s === 'on' || s === 'off' ? s : 'offline', area: areaOf(hass, id) };
  });
}

/** Rooms that have something to show, in Home Assistant's order. */
export function rooms(hass) {
  const all = lights(hass);
  const temps = byClass(hass, 'sensor', 'temperature');
  const out = [];
  for (const area of Object.values(hass.areas || {})) {
    const id = area.area_id;
    const ls = all.filter((l) => l.area === id);
    const ts = temps.filter((t) => areaOf(hass, t) === id);
    const ps = plugs(hass).filter((p) => areaOf(hass, p) === id);
    if (!ls.length && !ts.length && !ps.length) continue;
    const temp = ts.map((t) => num(hass.states[t])).find((v) => v !== null);
    const on = ls.filter((l) => l.state === 'on').length;
    const offline = ls.filter((l) => l.state === 'offline').length;
    const reading = ts.length + ls.length + ps.length;
    const deadOnes = offline + ts.filter((t) => num(hass.states[t]) === null).length + ps.filter((p) => !['on', 'off'].includes(hass.states[p].state)).length;
    out.push({
      id, name: area.name, lights: ls, temps: ts, plugs: ps, on, offline,
      temp: temp === undefined ? null : Math.round(temp * 10) / 10,
      status: deadOnes === reading ? 'No feed' : deadOnes ? `${deadOnes} not reading` : 'All fine',
      tone: deadOnes === reading ? 'grey' : deadOnes ? 'amber' : on ? 'amber' : 'plain',
    });
  }
  return out;
}

export const assigned = (hass) => Object.keys(hass.states).filter((id) => areaOf(hass, id)).length;

export function lightCall(hass, act, arg) {
  if (act === 'toggle' && arg.startsWith('light.') && hass.states[arg]) return ['light', 'toggle', { entity_id: arg }];
  if (act === 'off') {
    const on = lights(hass).filter((l) => l.state === 'on' && (arg === 'all' || l.area === arg)).map((l) => l.id);
    return on.length ? ['light', 'turn_off', { entity_id: on }] : null;
  }
  return null;
}

export function lastActivity(hass, tz) {
  const ids = [...byDomain(hass, 'light'), ...plugs(hass)].filter((id) => ['on', 'off'].includes(hass.states[id].state));
  let best = null;
  for (const id of ids) {
    const at = Date.parse(hass.states[id].last_changed);
    if (Number.isFinite(at) && (!best || at > best.at)) best = { id, at };
  }
  return best ? `Last: ${nameOf(hass.states, best.id)} ${hass.states[best.id].state}, ${timeText(best.at, tz)}` : '';
}

const lightRow = (l) => (l.state === 'offline' ? row(l.name, 'Offline', 'grey') : actRow(l.name, l.state === 'on' ? 'On' : 'Off', 'toggle', l.id, l.state === 'on' ? 'amber' : 'grey'));
const plugRow = (hass, id) => {
  const s = hass.states[id].state;
  if (s !== 'on' && s !== 'off') return row(nameOf(hass.states, id), 'Offline', 'grey');
  if (!mayToggle(id)) return row(nameOf(hass.states, id), s === 'on' ? 'On' : 'Off', s === 'on' ? 'amber' : 'grey', 'Status only. Never switched from here.');
  return actRow(nameOf(hass.states, id), s === 'on' ? 'On' : 'Off', 'plug', id, s === 'on' ? 'amber' : 'grey', 'Press and hold', true);
};
const reading = (hass, id, unit) => {
  const v = num(hass.states[id]);
  return row(nameOf(hass.states, id), v === null ? 'No feed' : `${Math.round(v * 10) / 10}${unit}`, v === null ? 'grey' : 'plain');
};

export const HouseCard = Card ? class extends Card {
  view() {
    const hass = this._hass;
    if (!this.live) return dead('No feed', 'No connection to Home Assistant.');
    const c = this._c;
    const all = lights(hass);
    const on = all.filter((l) => l.state === 'on').length;
    const off = all.filter((l) => l.state === 'offline').length;
    const rs = rooms(hass);
    const bridge = c.bridge && hass.states[c.bridge];
    let h = '';
    if (bridge && bridge.state !== 'on') h += `<div class="dead look-error"><b>Zigbee is offline</b><small>Lights and sensors may not answer.</small></div>`;
    else if (off) h += `<div class="dead look-stale"><b>${esc(plural(off, 'light offline', 'lights offline'))}</b></div>`;

    const favs = (c.favourites || []).map((id) => all.find((l) => l.id === id)).filter(Boolean);
    h += head('Favourites', `${on} on`);
    h += `<div class="grid3">${favs.map((l) => (l.state === 'offline'
      ? tile({ word: 'Offline', label: l.name, tone: 'grey', look: 'nofeed' })
      : tile({ word: l.state === 'on' ? 'On' : 'Off', label: l.name, tone: l.state === 'on' ? 'amber' : 'grey', act: 'toggle', arg: l.id }))).join('')}</div>`;
    if (on) h += `<button type="button" class="btn" data-act="off" data-arg="all">${this._confirm === 'off:all' ? `Tap again to turn ${esc(plural(on, 'light', 'lights'))} off` : 'Turn all lights off'}</button>`;

    h += head('Rooms', lastActivity(hass, this.tz));
    h += rs.length
      ? `<div class="grid3">${rs.map((r) => tile({ word: r.temp === null ? (r.on ? `${r.on} on` : r.name) : `${r.temp}°`, label: r.temp === null ? (r.on ? r.name : r.status) : `${r.name}${r.on ? ` · ${r.on} on` : ''}`, tone: r.tone, open: `room:${r.id}` })).join('')}</div>`
      : dead('No feed', 'Rooms are not set up in Home Assistant yet.');

    const cameras = byDomain(hass, 'camera').length;
    const temps = byClass(hass, 'sensor', 'temperature').filter((id) => areaOf(hass, id)).length;
    h += head('Devices');
    h += `<div class="grid3">
      ${tile({ word: 'Lights', label: `${all.length - off} of ${all.length} answering`, open: 'lights' })}
      ${tile({ word: 'Plugs', label: plural(plugs(hass).length, 'plug', 'plugs'), open: 'plugs' })}
      ${tile({ word: 'Climate', label: byDomain(hass, 'climate').length ? 'AC and rooms' : `${temps} room sensors`, open: 'climate' })}
      ${tile({ word: 'Sensors', label: 'Motion and buttons', open: 'sensors' })}
      ${tile(cameras ? { word: 'Cameras', label: plural(cameras, 'camera', 'cameras'), open: 'cameras' } : { word: 'No feed', label: 'Cameras', tone: 'grey', look: 'nofeed', open: 'cameras' })}
      ${tile({ word: 'Unknown', label: 'Doors', tone: 'amber', open: 'doors' })}
      ${tile({ word: 'Map', label: 'Home or away', open: 'map' })}
      ${tile({ word: 'No feed', label: 'Alert history', tone: 'grey', look: 'nofeed', open: 'history' })}
    </div>`;
    return `${h}<div class="foot">RANR Home ${VERSION}</div>`;
  }

  sheet(name, arg) {
    const hass = this._hass;
    if (name === 'room') {
      const r = rooms(hass).find((x) => x.id === arg);
      if (!r) return { title: 'Room', body: dead('No feed') };
      let b = r.lights.map(lightRow).join('') + r.plugs.map((p) => plugRow(hass, p)).join('') + r.temps.map((t) => reading(hass, t, '°')).join('');
      if (r.on) b += `<button type="button" class="btn" data-act="off" data-arg="${esc(r.id)}">${this._confirm === `off:${r.id}` ? 'Tap again to confirm' : 'Room lights off'}</button>`;
      return { title: r.name, body: b };
    }
    if (name === 'lights') {
      const all = lights(hass);
      const groups = [...Object.values(hass.areas || {}).map((a) => [a.name, all.filter((l) => l.area === a.area_id)]), ['No room yet', all.filter((l) => !l.area)]];
      return { title: 'Lights', body: groups.filter(([, ls]) => ls.length).map(([n, ls]) => head(n) + ls.map(lightRow).join('')).join('') || dead('No feed') };
    }
    if (name === 'plugs') return { title: 'Plugs', body: plugs(hass).map((p) => plugRow(hass, p)).join('') || dead('No feed') };
    if (name === 'climate') {
      const acs = byDomain(hass, 'climate').map((id) => row(nameOf(hass.states, id), hass.states[id].state, 'plain')).join('');
      const temps = byClass(hass, 'sensor', 'temperature').filter((id) => areaOf(hass, id)).map((id) => reading(hass, id, '°')).join('');
      return { title: 'Climate', body: (acs || row('Air conditioner', 'No feed', 'grey', 'Not in Home Assistant yet.')) + temps };
    }
    if (name === 'sensors') {
      const binary = byDomain(hass, 'binary_sensor').filter((id) => ['motion', 'occupancy', 'door', 'window', 'moisture', 'smoke'].includes(hass.states[id].attributes.device_class));
      return {
        title: 'Sensors and more',
        body: binary.map((id) => {
          const s = hass.states[id].state;
          return row(nameOf(hass.states, id), s === 'on' ? 'Active' : s === 'off' ? 'Clear' : 'No feed', s === 'on' ? 'amber' : s === 'off' ? 'plain' : 'grey');
        }).join('') || dead('No feed', 'No motion or contact sensor is reading.'),
      };
    }
    if (name === 'cameras') {
      const cams = byDomain(hass, 'camera').filter((id) => shown(hass, id));
      return {
        title: 'Cameras',
        body: cams.map((id) => {
          const pic = hass.states[id].attributes.entity_picture;
          return pic ? `${head(nameOf(hass.states, id))}<img alt="${esc(nameOf(hass.states, id))}" src="${esc(pic)}" style="width:100%;border-radius:12px">` : row(nameOf(hass.states, id), 'No feed', 'grey');
        }).join('') || dead('No feed', 'No camera is in Home Assistant yet.'),
      };
    }
    if (name === 'doors') {
      return { title: 'Doors', body: row('Garage door', 'Unknown', 'amber', 'Its sensor is not trusted yet.') + row('Doors and locks', 'No feed', 'grey', 'No door or lock sensor is in Home Assistant yet.') + '<small class="note">Status only. Nothing here opens or locks anything.</small>' };
    }
    if (name === 'map') {
      const people = byDomain(hass, 'person').filter((id) => hass.states[id].attributes.user_id);
      return {
        title: "Who's home",
        body: people.map((id) => {
          const s = hass.states[id].state;
          const word = s === 'home' ? 'Home' : ['unknown', 'unavailable'].includes(s) ? 'Unknown' : 'Away';
          return row(nameOf(hass.states, id), word, word === 'Home' ? 'green' : word === 'Away' ? 'plain' : 'grey');
        }).join('') + '<small class="note">Home or away only. No places.</small>',
      };
    }
    return { title: 'Alert history', body: dead('No feed', 'No alert history is stored yet.') };
  }

  act(act, arg) {
    if (act === 'off' && !this.confirmed(`off:${arg}`)) return;
    if (act === 'plug') {
      if (mayToggle(arg) && this._hass.states[arg]) this.call('switch', 'toggle', { entity_id: arg });
      return;
    }
    const call = lightCall(this._hass, act, arg);
    if (call) this.call(...call);
  }
} : null;

defineOnce('ranr-home-house', HouseCard);
RANR_EOF
cat > "$STAGE/20_house.yaml" <<'RANR_EOF'
title: House
path: house
icon: mdi:home-floor-1
type: panel
background: '#05070f'
cards:
  - type: vertical-stack
    cards:
      - type: custom:ranr-home-house
        bridge: binary_sensor.zigbee2mqtt_bridge_connection_state
        favourites:
          - light.kitchen_light_1
          - light.kitchen_light_2
          - light.dining_light
          - light.hallway_light
          - light.front_door_light
          - light.back_door_light
      - type: custom:ranr-home-tabs
        hide_top_bar: true
RANR_EOF
cat > "$STAGE/ranr_home_s2b.yaml" <<'RANR_EOF'
# RANR Home - S2b (marker: ranr-home-s2b): loads this tab's card file. Needs a restart.
# Removing it: the package's rollback (moves files, never deletes).
frontend:
  extra_module_url:
    - /local/ranr/ranr-home-house.js?v=S2b-1
RANR_EOF
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "id": "S2b",
 "label": "055-s2b",
 "version": "S2b-1",
 "kit": "K1",
 "files": {
  "www/ranr/ranr-home-house.js": "ranr-home-house.js",
  "dashboards/ranr_home_views/20_house.yaml": "20_house.yaml",
  "packages/ranr_home_s2b.yaml": "ranr_home_s2b.yaml"
 },
 "paths": [
  "house"
 ],
 "rooms": true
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
cat > "$STAGE/rooms.json" <<'RANR_EOF'
{
"__FP_008ec2d14c14b8ead5634ba3__": "__FP_fd965e9890a231412d91c545__",
"__FP_00cfe36efed6158b129719f3__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_016715bd72307c8ca846dbaa__": "__FP_3486577cd905f87072a2d812__",
"__FP_024ddd0071442952e0b3c8f8__": "__FP_fd965e9890a231412d91c545__",
"__FP_043ec972d78de59be8bf8971__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_0470111b2c9da2031ab8d349__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_062fe29c878d880628d745ab__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_06f3a9634f29f283c07330a1__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_07020b476cfd74f606d8fa11__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_08150b3abedd4ead9307426f__": "__FP_fd965e9890a231412d91c545__",
"__FP_09b8c8d1da6e077f0d8a1a82__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_0a5ce7da89884973dc6bc3c6__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_0a79bc13e3f4d928888b1a2f__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_0b76fea29f506860343cbf29__": "__FP_fd965e9890a231412d91c545__",
"__FP_0c0f7b1e8e431e4da2cbcb78__": "__FP_3486577cd905f87072a2d812__",
"__FP_0eecbcbde5b6b8d415f6e60c__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_10038668f7743479f94ad06c__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_11a5df7b578faa8f8d16bf46__": "__FP_3486577cd905f87072a2d812__",
"__FP_121f4123c4b00bf9c0a6db58__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_15a50fd678c83480eed577fb__": "__FP_3486577cd905f87072a2d812__",
"__FP_16ca376e8f5dd406e34a49fc__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_16e4204eb8ad714d04dda1eb__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_1702f0fe9d253f0c86c0e557__": "__FP_fd965e9890a231412d91c545__",
"__FP_18e5fb7e9acf4e3de44e5050__": "__FP_3486577cd905f87072a2d812__",
"__FP_192a11a82fd9f5e30c0ff0b7__": "__FP_2d8d693177ac44895fc02c00__",
"__FP_1a08d25637c77444f0b7e4e1__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_1bb7d4695812235fdeb6cfc7__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_1c1f9d0a5644e48613b4ab0d__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_1e4d65d53f35268b848760e3__": "__FP_fd965e9890a231412d91c545__",
"__FP_1fd59aadb5ecd4c10788b5f5__": "__FP_fd965e9890a231412d91c545__",
"__FP_20f0f145ada63ea7fb5ecea9__": "__FP_fd965e9890a231412d91c545__",
"__FP_216da65fb4780de193f8a722__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_21a56c3e10ff765ab1f9eeae__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_2447360f303ba3ac43995536__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_250e3c1ef2259e2398ff267c__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_2a32c6b48617ffe561085e5b__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_2a7b18160ac2f7f9863efa8d__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_2e0de5017d5c0223ef50bc40__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_2ebf1d2cdeb4ebbccf47b884__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_30026003f73efe990ca17add__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_303278a10254bb4dbc661e2b__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_30754ff4a343d9c2aacae9e7__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_358a8063731880b9ef1c5807__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_361cd4182e034b9c995695e9__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_36e6fc845ce8fc4d61c05591__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_3850b3efc9f19de02f42074d__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_38e6e7506332407c94283e83__": "__FP_fd965e9890a231412d91c545__",
"__FP_397c0330da5307b1400e276d__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_3b74b39d35751a8fa3ed7cfd__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_3c1145f6e0c26eb3150d9dea__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_3c887a7a3d42b781814f5861__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_3cd8fca012ac14e3aeba19f8__": "__FP_21b747de22dbb757fde3b699__",
"__FP_3cf8fbdffdfce69db1adb4b9__": "__FP_2d8d693177ac44895fc02c00__",
"__FP_3e30328c012fedce99d06761__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_3e6545e3c30a8ded7a8ace96__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_3f7aa850c788986777d13899__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_3f871161e90d2feb12cb08e1__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_3fe0ec0a8be11a962a4b25f4__": "__FP_fd965e9890a231412d91c545__",
"__FP_4289f45ac66fba0e82c87046__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_4405771b3441920863aa61dc__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_448e1586d2f0b9d03a00e5ec__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_45a24c633cf8322cde3d05b8__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_46e85b45a603eda954439e38__": "__FP_fd965e9890a231412d91c545__",
"__FP_492dbe1960701f6787dba0e3__": "__FP_fd965e9890a231412d91c545__",
"__FP_4c74b2ca57eccb83928a0be1__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_4d5860ac0040dadc7752b71e__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_4df08898951d8af511a8c3b1__": "__FP_3486577cd905f87072a2d812__",
"__FP_530c584ddeb240467b2a1aee__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_53b3c6a9a42197425bee7bce__": "__FP_3486577cd905f87072a2d812__",
"__FP_53ef26b53be0749750a51a3e__": "__FP_fd965e9890a231412d91c545__",
"__FP_53f7a977c911b53287b9aaa3__": "__FP_3486577cd905f87072a2d812__",
"__FP_556cd7dffd6b0d7b6bc39853__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_55f1f331ac631bb7a120e6ee__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_593052d21d9693fc97e7e2eb__": "__FP_fd965e9890a231412d91c545__",
"__FP_5b4169e92ceac8886928e49d__": "__FP_3486577cd905f87072a2d812__",
"__FP_5c9f95eedd02d1b197a6b3f2__": "__FP_3486577cd905f87072a2d812__",
"__FP_5d0e6eb040c8bc2b2b80efc6__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_5db90ce6886915cada62bc6d__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_5e4a25f72ea7a11cc238fa8b__": "__FP_3486577cd905f87072a2d812__",
"__FP_5e82c88fc91d3158dec9adbc__": "__FP_3486577cd905f87072a2d812__",
"__FP_5ea0e00f4ffb457a3d1fe8c7__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_5f6f266ce80222a409cca536__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_5fa152b24f2c64fe435efcca__": "__FP_fd965e9890a231412d91c545__",
"__FP_60e19b62d712955da39eb60d__": "__FP_fd965e9890a231412d91c545__",
"__FP_6257ff44ee77329f77fdc68b__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_65bbcaed3a5268bd190b96b3__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_66643649dcb22c654017d5f8__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_66ad25af4ae1e8c77f7b3896__": "__FP_3486577cd905f87072a2d812__",
"__FP_66ee590129018245dfc6eb82__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_69eaa0f09e52ab9a71dc70dc__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_6a8aada4fa1f6f058658541c__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_6c020dcff4ddb665f2919b01__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_6d123a633f7fbd07356d79ce__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_70b6f3c97d715715fbe1a832__": "__FP_fd965e9890a231412d91c545__",
"__FP_74ec90174e3331c3e13149ea__": "__FP_fd965e9890a231412d91c545__",
"__FP_753bd5806490d9c3b12726fb__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_75c4e0fb6d10b5ea99fa55c4__": "__FP_fd965e9890a231412d91c545__",
"__FP_75cbd8c9003de7519ea0e183__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_78972632fa7c0cb34896694d__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_789db48e3a9605cc0ea6dfe6__": "__FP_fd965e9890a231412d91c545__",
"__FP_7a4f015bfbe8eec1ad9a8ab7__": "__FP_fd965e9890a231412d91c545__",
"__FP_7adc24d8ae7d3339a32667f7__": "__FP_fd965e9890a231412d91c545__",
"__FP_7ca2f762b7d1d91630255231__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_7dcdeb832e7490e5d24e029c__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_7e96227302b83f87cf3f506a__": "__FP_fd965e9890a231412d91c545__",
"__FP_7ea2f96a8f981a9f4c8182de__": "__FP_fd965e9890a231412d91c545__",
"__FP_7faaceedb0894c9fc1f42b1a__": "__FP_21b747de22dbb757fde3b699__",
"__FP_80b44dabdee3d16d97e08d6f__": "__FP_3486577cd905f87072a2d812__",
"__FP_81429db50eb21cd34be8632e__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_81b08f9b2fa9b901ac23ad0e__": "__FP_21b747de22dbb757fde3b699__",
"__FP_83601b8386de41bd8b9f4995__": "__FP_fd965e9890a231412d91c545__",
"__FP_855011869da1eae1bcf6f1b0__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_86c5779b399c6d7eacded279__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_87721b4b12c35ae3877238db__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_886756fb553b65adcfaab95a__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_8a3705b9223e91cd9d8cfd33__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_8a56a6942f5f544de1f3f2c9__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_8bd44c6b41a0b26435dd0215__": "__FP_fd965e9890a231412d91c545__",
"__FP_8cdbc51b484a02c11740ebf7__": "__FP_3486577cd905f87072a2d812__",
"__FP_8de4d4fe7f5e8773c6df0d10__": "__FP_fd965e9890a231412d91c545__",
"__FP_8f0a21b1e080f587cb0e255f__": "__FP_fd965e9890a231412d91c545__",
"__FP_9174b3f5d9a9ebd7f9109c7c__": "__FP_fd965e9890a231412d91c545__",
"__FP_9228cbd20d3ff645b6344e2a__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_935a63e19b2c08ee2b38c18b__": "__FP_fd965e9890a231412d91c545__",
"__FP_93ccab41ec0938b1f881307b__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_9454a28e4a7c93e1f5925bf8__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_94e1b3c47de4b0179c67d045__": "__FP_2d8d693177ac44895fc02c00__",
"__FP_957914bd15430687562b5a43__": "__FP_fd965e9890a231412d91c545__",
"__FP_98127972fc9c083cbbab56dc__": "__FP_3486577cd905f87072a2d812__",
"__FP_9955a3557ef1dd85f2e3f078__": "__FP_3486577cd905f87072a2d812__",
"__FP_9ab9544b27bcf44452f08a73__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_9b972440bce35c581c407e4e__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_9c380f9835700af5c7fb54e1__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_9d1e594cfb77fc4846e279a8__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_9dfe1a873c855147885501ba__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_9e76fe88dbe343745f4bdb04__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_a35c79ef3968135c63c24fcc__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_a510ff0eacf8496879dc2c35__": "__FP_3486577cd905f87072a2d812__",
"__FP_a5590f8d33d933a6e55e68d4__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_a601acfab26b2776cc6dd82f__": "__FP_fd965e9890a231412d91c545__",
"__FP_a6b17a97a5334bdc75aff036__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_a84869756b0b81d0d4081e3c__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_a9cca90cf7e9c8ed95fc65e8__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_ac228e7527eb4de9d9048257__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_ac4b894c33df466b43a7177c__": "__FP_3486577cd905f87072a2d812__",
"__FP_aca7569d2d8c32be77abd81c__": "__FP_fd965e9890a231412d91c545__",
"__FP_ad12678cb2f27c6a77093cf0__": "__FP_3486577cd905f87072a2d812__",
"__FP_ae1115cbe2970a9c96763f9d__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_b1f22b381c7d681573877e8c__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_b29c5e28f0ad0403c3eac01c__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_b31b2118bfd3e8ee3522551d__": "__FP_fd965e9890a231412d91c545__",
"__FP_b321cf0bd88e4a146a2b3df2__": "__FP_3486577cd905f87072a2d812__",
"__FP_b3786e4f8b17c0911e6ccae7__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_b4d83c309d0bcdc49100ce3e__": "__FP_fd965e9890a231412d91c545__",
"__FP_b5f7677a1ad21f6b4330f04b__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_b7cf3bf835a76cc9d49ba974__": "__FP_3486577cd905f87072a2d812__",
"__FP_b9d743b825b7c754edb42731__": "__FP_21b747de22dbb757fde3b699__",
"__FP_ba6ca5983ce3e51116c939e8__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_bafe12d67fa90442a96f8922__": "__FP_fd965e9890a231412d91c545__",
"__FP_bbfc014d2b108643c85cd647__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_bccc256b33319ac1638c09d6__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_bff3b1b7a0b2c6d4e0773acc__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_c0e1c98166dca60d052ec0b5__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_c1564a64d92f41761856bdcf__": "__FP_21b747de22dbb757fde3b699__",
"__FP_c166a68ea0c9ce7788ee2abb__": "__FP_fd965e9890a231412d91c545__",
"__FP_c1b4f50761dad2bc946a9ff7__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_c312c53dc1ec2ab9b84d8d79__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_c3218ac80048c330cf46acef__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_c36cec36f294e7b7ee48cb2c__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_c469e225816de5e8aea1a6af__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_c4d0383dd0f21c7481be1285__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_c4d34bac506abad3e58f52fb__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_c5064d8e2b3802f0e7fab53a__": "__FP_fd965e9890a231412d91c545__",
"__FP_c7cbb44c6da48b2f1d1a28bd__": "__FP_fd965e9890a231412d91c545__",
"__FP_c7fb3475f061d424f1a9e541__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_c8c53cdf963e70133c2dcf34__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_c97341cb361fb8cf321dd25a__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_cc501e4fc8e54100c9eb5459__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_cc570c441207f728cfa7b58f__": "__FP_2d8d693177ac44895fc02c00__",
"__FP_cda70f7c0ff903e317480f42__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_cdd5fddab58010a1a1411bcc__": "__FP_fd965e9890a231412d91c545__",
"__FP_d113c871f151bb7165604b3a__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_d152d119a051632b5222afab__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_d367c477a8e7b5c73c1b711f__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_d43c0938d4ea54930d0effd5__": "__FP_fd965e9890a231412d91c545__",
"__FP_d4dd3e18dc635b56c394e96c__": "__FP_fd965e9890a231412d91c545__",
"__FP_d68a24710519650e4dd284f7__": "__FP_47bcad0e6e0386dab4de837c__",
"__FP_d6baef28f4fc82d16f705f5d__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_d6d51826121c4bb8b2978b3d__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_d6dc2166ab0440c5055dd9b6__": "__FP_3486577cd905f87072a2d812__",
"__FP_d7efcc7a46114ab1bb43c0f3__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_d9498d36e02d1d573a25d82a__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_d9b896a8b661be89c2f36c32__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_dbd5027d3d1d7137d88928af__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_dbe5c8a5645db27358347f0d__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_dc1d9f46f3be2f3f7f935461__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_dc2c83c8629c8093bd69659a__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_dcb2abb1f2825317aa113227__": "__FP_fd965e9890a231412d91c545__",
"__FP_dd035d0838b146f81e2ffe34__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_dd7b79646560ff1f44120b9d__": "__FP_fd965e9890a231412d91c545__",
"__FP_dfce49c6c225e38327125e62__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_e15f79cad4e9add80b5ef23c__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_e2c194d08df61bb59133d1b9__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_e4205ea21d8d3b26e9b509ea__": "__FP_3171d89ad00530ffa19a244f__",
"__FP_e49c491bdf8796cc28ca3ddd__": "__FP_fd965e9890a231412d91c545__",
"__FP_e880543410efdb288c732583__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_e8b28d61127521f9c0cba8df__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_e9a3651361a2ca7dff482a7e__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_eab8a9ec5ad0b168f921675b__": "__FP_fd965e9890a231412d91c545__",
"__FP_eb3ab12d3d992355c626aa93__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_ecc48ff63c96609f6794a106__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_ecf56386a87551a7413af57d__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_ef612acdf4ba7a0726fe9649__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_f0082d53bf54fdef16708487__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_f05c81abc0794a7ba596ad36__": "__FP_8aec60838fedbc500ca805e5__",
"__FP_f0829bacc30fad79ec770a7b__": "__FP_ceb04a698ebb3a69277481ad__",
"__FP_f0de8c295284037029e0e01f__": "__FP_3486577cd905f87072a2d812__",
"__FP_f4bca895bffb25c2c3732dd0__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_f4cf38793c6c161f9de08c84__": "__FP_a05e6feb79c854166f6c7378__",
"__FP_f69c4845033e55c93d4c99f3__": "__FP_fd965e9890a231412d91c545__",
"__FP_f6dc0a0047ec2b3811d72231__": "__FP_2d8d693177ac44895fc02c00__",
"__FP_f736d9614a4dcb008ebce520__": "__FP_fd965e9890a231412d91c545__",
"__FP_ffb06b431e458ab0cfe0bfcf__": "__FP_2d8d693177ac44895fc02c00__"
}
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
  *) LAST="RESULT: 055-s2b FAILED: no result line (stopped or timed out); diag=work/055-s2b.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
case "$LAST" in "HIDE OK "*) LAST=${LAST%; diag=*} ;; esac
puller_report "055-s2b" "$LAST" "$SELF_SHA"
echo "package 055-s2b done"
