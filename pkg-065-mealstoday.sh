#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 065-mealstoday: fixed Today tab, and the meals copy inside Home Assistant.
# Never restarts Home Assistant, never deletes. Self-contained. Needs package 056 in place.
# HA's config check runs before and after; anything new puts the old files back.
# OWED AFTER IT: one restart of Home Assistant, then: check.
# Source and notes: RANR repo, muse/workers/code/outbox/0067-meals-card-records.md.
# In Termux on the phone:  bash ~/puller/work/pkg-065-mealstoday.sh [check | rollback]
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-065-mealstoday.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST_STAGE="/opt/stage-065-mealstoday"
STAGE="$ROOTFS$GUEST_STAGE"
DIAG="$HOME/puller/work/065-mealstoday.diag"
case "$1" in check) MODE="--check" ;; rollback) MODE="--rollback" ;; "") MODE="" ;; *) echo "unknown word: $1"; exit 2 ;; esac
if ! mkdir -p "$STAGE"; then
  puller_report "065-mealstoday" "ABORT: cannot create the stage folder; nothing changed" "$SELF_SHA"; exit 1
fi
cat > "$STAGE/ranr-home-today.js" <<'RANR_EOF'
/* RANR Home - stage S2c: the Today tab. Own code. Needs ranr-home-kit.js beside it.
 * A tile whose feed is not Live says "No feed" and shows no reading (the border still shows stale or error).
 * "Free" is only said when every listed calendar is Live, was read, and holds something later than that day.
 * The only actions: tick a shopping item, start or cancel a kitchen timer, stop media (asks first).
 */
import {
  Card, UNUSABLE, actRow, addDays, byDomain, dayLabel, dead, defineOnce, esc, feed, head, lookOf, nameOf, num, parts, plural, row, tile, timeText, usable,
} from './ranr-home-kit.js?v=K1';

export const VERSION = 'S2c-2';
const READ_AHEAD_DAYS = 31;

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

export function mealsModel(hass, cfg, nowMs, tz) {
  const f = feed(hass.states, cfg.meals_feed);
  if (f.state !== 'Live') return { state: f.state, since: f.since };
  // "tonight" belongs to the day it was copied: an older copy is not shown, whatever the 24-hour feed limit says
  const stamp = cfg.meals_stamp ? hass.states[cfg.meals_stamp] : null;
  if (cfg.meals_stamp && !(usable(stamp) && stamp.state.slice(0, 10) === parts(nowMs, tz).key)) return { state: 'Stale', since: '' };
  const read = (id) => {
    const v = usable(hass.states[id]) ? hass.states[id].state.trim() : '';
    return v && v !== 'not copied yet' ? v : null;
  };
  return { state: 'Live', tonight: read(cfg.meals_tonight), tomorrow: read(cfg.meals_tomorrow) };
}

/** The listed calendars, each only counted when its feed is Live, its entity is there and it was read. */
export function calendarState(hass, cfg, fetched) {
  const list = cfg.calendars || [];
  const ok = list.filter((c) => feed(hass.states, c.feed).state === 'Live' && usable(hass.states[c.entity])
    && fetched && Array.isArray(fetched[c.entity])).map((c) => c.entity);
  const missing = list.map((c) => c.entity).filter((id) => !ok.includes(id));
  return { ok, missing, all: list.length > 0 && !missing.length, events: ok.flatMap((id) => fetched[id]) };
}

/** True when the events reach past this day, so an empty day is a real empty day and not the end of the copy. */
const reaches = (events, key, tz) => events.some((e) => startKey(e, tz) > key);

export function dayWord(day, st, tz = 'Australia/Sydney') {
  if (!st.all) return 'No feed';
  if (day.list.length) return plural(day.list.length, 'event', 'events');
  return reaches(st.events, day.key, tz) ? 'Free' : 'No feed';
}

export const nextEvent = (st, nowMs) => (st.all ? [...st.events].sort((a, b) => startMs(a) - startMs(b)).find((e) => endMs(e) > nowMs) || null : null);

/** The kids' own calendar only: the shared routines calendar also holds a parent's private items. */
export function kidsModel(hass, cfg, st, nowMs, tz) {
  if (!st.ok.includes(cfg.kids_calendar)) return { word: 'No feed', events: [] };
  const today = parts(nowMs, tz).key;
  const mine = st.events.filter((e) => e.calendar === cfg.kids_calendar);
  const days = week(mine, nowMs, tz).days.slice(0, 3);
  const events = [...new Set(days.flatMap((d) => d.list))].filter((e) => endMs(e) > nowMs);
  const left = days[0].list.filter((e) => endMs(e) > nowMs).length;
  if (left) return { word: `${left} today`, events };
  return { word: reaches(mine, today, tz) ? 'Nothing today' : 'No feed', events };
}

/** A feed that is not Live reads "No feed"; the border still says whether it is stale or broken. */
const feedTile = (label, f, word, open) => (f.state === 'Live' && word
  ? tile({ word, label, open })
  : tile({ word: 'No feed', label, tone: 'grey', look: lookOf(f.state === 'Live' ? 'No feed' : f.state), open }));
const noFeed = (label, open) => tile({ word: 'No feed', label, tone: 'grey', look: 'nofeed', open });

export const TodayCard = Card ? class extends Card {
  _fetch() {
    const now = Date.now();
    if (!this._hass.callApi || (this._asked && now - this._asked < 300000)) return;
    this._asked = now;
    const range = `start=${encodeURIComponent(new Date(now - 86400000).toISOString())}&end=${encodeURIComponent(new Date(now + READ_AHEAD_DAYS * 86400000).toISOString())}`;
    const ids = (this._c.calendars || []).map((c) => c.entity).filter((id) => this._hass.states[id]);
    Promise.all(ids.map((id) => this._hass.callApi('GET', `calendars/${id}?${range}`)
      .then((list) => [id, list.map((e) => ({ ...e, calendar: id }))])
      .catch(() => { this._asked = now - 240000; return [id, null]; })))   // one calendar failing: try again in a minute
      .then((pairs) => { this._fetched = Object.fromEntries(pairs); this._update(true); });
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
    const st = calendarState(hass, c, this._fetched);
    const w = week(st.events, now, tz);
    const next = nextEvent(st, now);
    let h = '';
    h += next
      ? `<button type="button" class="glass tile" data-open="week"><b>${esc(next.summary)}</b><small>Next: ${esc(whenText(next, now, tz))} · ${esc(nameOf(hass.states, next.calendar))}</small></button>`
      : `<button type="button" class="glass tile look-nofeed tone-grey" data-open="week"><b>No feed</b><small>Next event</small></button>`;
    h += `<div class="glass box"><div class="grid3">${w.days.slice(0, 6).map((d) => {
      const word = dayWord(d, st, tz);
      return tile({ word, label: d.label, tone: word === 'No feed' ? 'grey' : 'plain', look: word === 'No feed' ? 'nofeed' : 'live', open: `day:${d.key}` });
    }).join('')}</div></div>`;

    const meals = mealsModel(hass, c, now, tz);
    const kids = kidsModel(hass, c, st, now, tz);
    const bins = feed(hass.states, c.bins_feed);
    const b = hass.states[c.bins];
    const playing = players(hass, c.keep_playing);
    const timers = byDomain(hass, 'timer');
    const active = timers.find((id) => hass.states[id].state !== 'idle');
    const schedules = byDomain(hass, 'switch').filter((id) => id.startsWith('switch.schedule_'));
    const washer = byDomain(hass, 'sensor').find((id) => /washer.*(state|status)$|washing_machine_(run_state|current_status)$/.test(id));
    const draw = num(hass.states[c.washer_power]);
    const todo = c.shopping && hass.states[c.shopping];

    h += `<div class="grid">
      ${feedTile('Meals tonight', meals, meals.tonight, 'meals')}
      ${feedTile('Bins', bins, usable(b) ? String(b.state).split(' (')[0] : null, 'bins')}
      ${todo && !UNUSABLE.includes(todo.state) ? tile({ word: plural(Number(todo.state), 'item', 'items'), label: 'Shopping', open: 'shopping' }) : noFeed('Shopping', 'shopping')}
      ${noFeed('Chores', 'chores')}
      ${kids.word === 'No feed' ? noFeed('Kids: school and care', 'kids') : tile({ word: kids.word, label: 'Kids: school and care', open: 'kids' })}
      ${noFeed('Countdown', 'countdown')}
      ${timers.length ? tile({ word: active ? (hass.states[active].state === 'paused' ? 'Paused' : 'Running') : 'Idle', label: nameOf(hass.states, active || timers[0]), tone: active ? 'amber' : 'plain', open: 'timers' }) : noFeed('Timers', 'timers')}
      ${schedules.length ? tile({ word: plural(schedules.filter((id) => hass.states[id].state === 'on').length, 'on', 'on'), label: 'Scheduler', open: 'scheduler' }) : noFeed('Scheduler', 'scheduler')}
      ${washer && usable(hass.states[washer]) ? tile({ word: hass.states[washer].state, label: 'Washer', open: 'washer' }) : tile({ word: 'No feed', label: draw === null ? 'Washer' : `Washer · plug ${Math.round(draw)} W`, tone: 'grey', look: 'nofeed', open: 'washer' })}
      ${tile({ word: playing.length ? plural(playing.length, 'playing', 'playing') : 'Quiet', label: 'Media', tone: playing.length ? 'amber' : 'plain', open: 'media' })}
    </div>`;
    h += `<div class="foot">${esc(`${st.ok.length} of ${(c.calendars || []).length} calendars live · `)}RANR Home ${VERSION}</div>`;
    return h;
  }

  sheet(name, arg) {
    const hass = this._hass;
    const c = this._c;
    const now = Date.now();
    const tz = this.tz;
    const st = calendarState(hass, c, this._fetched);
    const w = week(st.events, now, tz);
    const eventRow = (e) => row(e.summary, e.start.dateTime ? timeText(startMs(e), tz) : 'All day', 'plain', nameOf(hass.states, e.calendar));
    if (name === 'week' || name === 'day') {
      if (!st.ok.length) return { title: 'Week', body: dead('No feed', 'No calendar is live.') };
      const days = name === 'day' ? w.days.filter((d) => d.key === arg) : w.days.filter((d) => d.list.length);
      const note = st.all ? '' : dead('No feed', `Not shown: ${st.missing.map((id) => nameOf(hass.states, id)).join(', ')}.`);
      const empty = (d) => (d && dayWord(d, st, tz) === 'Free' ? row('Nothing on', '', 'plain') : dead('No feed', 'The calendar copy does not show this day.'));
      return {
        title: name === 'day' && days[0] ? days[0].label : 'This week',
        body: note + (days.map((d) => head(d.label) + (d.list.map(eventRow).join('') || empty(d))).join('') || dead('No feed', 'No events to show.')),
      };
    }
    if (name === 'meals') {
      const m = mealsModel(hass, c, now, tz);
      return { title: 'Meals', body: m.state === 'Live' ? row('Tonight', m.tonight || 'Not set') + row('Tomorrow', m.tomorrow || 'Not set') : dead('No feed', `The meals copy is ${m.state === 'Error' ? 'broken (check its time stamp)' : 'not current'}, so no meal is shown.`) };
    }
    if (name === 'kids') {
      const k = kidsModel(hass, c, st, now, tz);
      if (k.word === 'No feed') return { title: 'Kids', body: dead('No feed', 'The kids\u2019 calendar is not live, or the copy has run out.') };
      return { title: 'Kids', body: k.events.map((e) => row(e.summary, whenText(e, now, tz))).join('') || row('Nothing on', '', 'plain') };
    }
    if (name === 'bins') {
      const f = feed(hass.states, c.bins_feed);
      const b = hass.states[c.bins];
      if (f.state !== 'Live' || !usable(b)) return { title: 'Bins', body: dead('No feed') };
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
        meals_stamp: input_datetime.lifeos_meals_last_copy
        kids_calendar: __FP_270372bc24773b463fa80e87__
        calendars:
          - {entity: calendar.own, feed: sensor.ranr_feed_cal_own}
          - {entity: calendar.family, feed: sensor.ranr_feed_cal_family}
          - {entity: calendar.routines, feed: sensor.ranr_feed_cal_routines}
          - {entity: __FP_270372bc24773b463fa80e87__, feed: __FP_b182e019dccdb19e8d917f1b__}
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
    - /local/ranr/ranr-home-today.js?v=S2c-2
RANR_EOF
cat > "$STAGE/ranr_meals_copy.yaml" <<'RANR_EOF'
# RANR - meals copy inside Home Assistant (marker: ranr-meals-copy). Replaces the old PC timer.
# Reads dinners for today and tomorrow and writes input_text.meals_tonight / meals_tomorrow, then stamps
# input_datetime.lifeos_meals_last_copy with NOW (never a typed time: a future stamp reads "Error").
# Sources: all-day events on calendar.meals (a dinners-only calendar, used if it exists) and on calendar.family
# (there only food-looking all-day events count, so holidays and birthdays are not dinners).
# No dinner found for either day: nothing is written and nothing is stamped, so the feed goes Stale by itself.
# Removing it: the package's rollback (moves the file, never deletes).
automation:
  - id: ranr_meals_copy
    alias: "RANR Meals: copy tonight and tomorrow"
    mode: queued
    max: 3
    max_exceeded: silent
    triggers:
      - trigger: homeassistant
        event: start
      - trigger: time
        at: "00:02:00"
      - trigger: time_pattern
        minutes: 7
      - trigger: state
        entity_id:
          - calendar.family
    actions:
      - variables:
          sources: "{{ ['calendar.meals', 'calendar.family'] | select('has_value') | list }}"
      - condition: template
        value_template: "{{ sources | count > 0 }}"
      - action: calendar.get_events
        target:
          entity_id: "{{ sources }}"
        data:
          start_date_time: "{{ today_at('00:00').strftime('%Y-%m-%d %H:%M:%S') }}"
          end_date_time: "{{ (today_at('00:00') + timedelta(days=2)).strftime('%Y-%m-%d %H:%M:%S') }}"
        response_variable: found
      - variables:
          dinners: >-
            {%- set food = '(?i)\\b\\d/\\d\\b|curry|mince|chicken|beef|lamb|fish|prawn|salmon|pasta|spaghetti|lasagn|rice|taco|burger|pizza|soup|stir|roast|sausage|steak|salad|noodle|bake|dinner|chips|kebab|biryani|dal\\b|daal|wrap|schnitzel|nugget|pie\\b|pita|shawarma|bbq|takeaway|leftover' -%}
            {%- set not_dinner = '(?i)holiday|birthday|bday|work|school|appointment|reservation|leave|off\\b|trip|flight|stay\\b|lunch|breakfast|brekkie|hotel|motel|\\bday\\b|token|party|visit|camp|excursion|shift|physio|doctor|dentist' -%}
            {%- set d0 = now().date().isoformat() -%}
            {%- set d1 = (now().date() + timedelta(days=1)).isoformat() -%}
            {%- set ns = namespace(tonight='', tomorrow='') -%}
            {%- for cal in sources -%}
              {%- for e in found.get(cal, {}).get('events', []) if e.start | length == 10 -%}
                {%- set s = e.summary | default('', true) | trim -%}
                {%- if s and (cal == 'calendar.meals' or (s is search(food) and s is not search(not_dinner))) -%}
                  {%- if s is search('\\s2/2\\s*$') -%}
                    {%- set s = (s | regex_replace('\\s*2/2\\s*$', '')) ~ ' (leftovers)' -%}
                  {%- else -%}
                    {%- set s = s | regex_replace('\\s+1/2\\s*$', '') -%}
                  {%- endif -%}
                  {%- set s = (s[:1] | upper ~ s[1:])[:250] -%}
                  {%- if not ns.tonight and e.start <= d0 and d0 < e.end -%}{%- set ns.tonight = s -%}{%- endif -%}
                  {%- if not ns.tomorrow and e.start <= d1 and d1 < e.end -%}{%- set ns.tomorrow = s -%}{%- endif -%}
                {%- endif -%}
              {%- endfor -%}
            {%- endfor -%}
            {{ {'tonight': ns.tonight, 'tomorrow': ns.tomorrow} | to_json }}
      - if:
          - condition: template
            value_template: "{{ dinners.tonight != '' or dinners.tomorrow != '' }}"
        then:
          - action: input_text.set_value
            target:
              entity_id: input_text.meals_tonight
            data:
              value: "{{ dinners.tonight or 'Not planned' }}"
          - action: input_text.set_value
            target:
              entity_id: input_text.meals_tomorrow
            data:
              value: "{{ dinners.tomorrow or 'Not planned' }}"
          - action: input_datetime.set_datetime
            target:
              entity_id: input_datetime.lifeos_meals_last_copy
            data:
              datetime: "{{ now().strftime('%Y-%m-%d %H:%M:%S') }}"
          - action: input_text.set_value
            target:
              entity_id: input_text.lifeos_meals_last_note
            data:
              value: "copied from the calendar"
        else:
          - action: input_text.set_value
            target:
              entity_id: input_text.lifeos_meals_last_note
            data:
              value: "no dinner on the calendar for today or tomorrow; left as is"
RANR_EOF
cat > "$STAGE/stage.json" <<'RANR_EOF'
{
 "label": "065-mealstoday",
 "version": "S2c-2",
 "files": {
  "www/ranr/ranr-home-today.js": "ranr-home-today.js",
  "dashboards/ranr_home_views/30_today.yaml": "30_today.yaml",
  "packages/ranr_home_s2c.yaml": "ranr_home_s2c.yaml",
  "packages/ranr_meals_copy.yaml": "ranr_meals_copy.yaml"
 },
 "needs": [
  "calendar.own",
  "calendar.family",
  "calendar.routines",
  "__FP_270372bc24773b463fa80e87__",
  "sensor.ranr_feed_cal_own",
  "sensor.ranr_feed_cal_family",
  "sensor.ranr_feed_cal_routines",
  "__FP_b182e019dccdb19e8d917f1b__",
  "sensor.ranr_feed_meals",
  "input_text.meals_tonight",
  "input_text.meals_tomorrow",
  "input_text.lifeos_meals_last_note",
  "input_datetime.lifeos_meals_last_copy"
 ]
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
cat > "$STAGE/install_065.py" <<'RANR_EOF'
"""RANR Home package 065: the fixed Today card, and the meals copy inside Home Assistant.

    printf %s "$TOKEN" | /opt/havenv312/bin/python install_065.py [--config /opt/haconfig] [--check | --rollback]

It replaces the three files stage S2c (package 056) placed - only if they are still exactly as 056 left them - and
adds one new package file. A copy of each replaced file is kept in ranr_backup. HA's own config check runs before
and after the change; anything new puts the old files back. It never restarts Home Assistant: the restart is owed.
"""
import json
import os
import pathlib
import time

from common import (HA, Refused, Undo, archive, config_report, diag, judge_config, load_json, log_errors, resolve,
                    run, save_json, served, sha, write)

HERE = pathlib.Path(__file__).resolve().parent
DASH = "dashboards/ranr_home.yaml"
RECORD = "ranr_backup/065.installed.json"
DASH_RECORD = "ranr_backup/dash.installed.json"
CARD = "www/ranr/ranr-home-today.js"
VIEW = "dashboards/ranr_home_views/30_today.yaml"
MODULE = "packages/ranr_home_s2c.yaml"
MEALS = "packages/ranr_meals_copy.yaml"


def spec() -> dict:
    return json.loads((HERE / "stage.json").read_text())


def card_url(version: str) -> str:
    return "/local/ranr/ranr-home-today.js?v=" + version


def wanted_files(states: dict) -> dict:
    out = {}
    for rel, src in spec()["files"].items():
        data = (HERE / src).read_bytes()
        out[rel] = resolve(data.decode(), states).encode() if rel == VIEW else data
    return out


def today_view(cfg: pathlib.Path) -> dict:
    from homeassistant.util.yaml import load_yaml_dict
    views = load_yaml_dict(str(cfg / DASH)).get("views") or []
    return next((v for v in views if v.get("path") == "today"), {})


def card_config(view) -> dict:
    """The ranr-home-today card inside a view, wherever it is nested."""
    if isinstance(view, dict):
        if view.get("type") == "custom:ranr-home-today":
            return view
        view = list(view.values())
    if isinstance(view, list):
        for item in view:
            found = card_config(item)
            if found:
                return found
    return {}


def install(args, cfg: pathlib.Path, ha: HA) -> str:
    stage = spec()
    states = ha.states()
    needs = json.loads(resolve(json.dumps(stage["needs"]), states)) if stage["needs"] else []
    missing = [e for e in needs if e not in states]
    if missing:
        diag("missing", *missing)
        raise Refused(f"{len(missing)} calendars, feeds or meals helpers are missing")
    dash = load_json(cfg / DASH_RECORD, {})
    owned = dash.get("stages", {}).get("S2c", {}).get("files", {})
    if not all(rel in owned for rel in (CARD, VIEW, MODULE)):
        raise Refused("the Today tab of package 056 is not in place")

    wanted = wanted_files(states)
    record = load_json(cfg / RECORD, None)
    if all((cfg / r).is_file() and (cfg / r).read_bytes() == data for r, data in wanted.items()):
        return "OK already in place; nothing changed" if record else "CHECK: files match but no record"
    for rel in (CARD, VIEW, MODULE):
        if not (cfg / rel).is_file() or sha((cfg / rel).read_bytes()) != owned[rel]:
            raise Refused(f"{rel} was changed since package 056")
    if (cfg / MEALS).is_file() and (cfg / MEALS).read_bytes() != wanted[MEALS]:
        raise Refused(f"{MEALS} exists and is not ours")

    since = time.time()
    before = config_report(cfg, args.hass)
    kept = archive(cfg, [CARD, VIEW, MODULE], "065-replaced", copy=True)
    try:
        for rel, data in wanted.items():
            write(cfg / rel, data)
        checked = judge_config(before, config_report(cfg, args.hass))
        if card_config(today_view(cfg)).get("calendars") is None:
            raise Undo("the dashboard does not load with the new Today tab")
        if not served(ha, card_url(stage["version"]), wanted[CARD]):
            raise Undo("Home Assistant does not serve the card file")
    except BaseException as e:
        for rel in (CARD, VIEW, MODULE):
            write(cfg / rel, (kept / rel).read_bytes())
        archive(cfg, [MEALS], "065-undone")
        os.utime(cfg / DASH)
        why = str(e) if isinstance(e, (Undo, Refused)) else type(e).__name__[:40]
        return f"UNDONE: {why}; no restart"

    save_json(cfg / RECORD, {"at": since, "backup": kept.name, "files": {r: sha(d) for r, d in wanted.items()},
                             "previous": {r: owned[r] for r in (CARD, VIEW, MODULE)}})
    for rel in (CARD, VIEW, MODULE):                          # stage S2c stays the owner of its three files
        owned[rel] = sha(wanted[rel])
    save_json(cfg / DASH_RECORD, dash)
    os.utime(cfg / DASH)                                      # HA re-reads a YAML dashboard when this time moves
    return f"OK chk={checked} files={len(wanted)}; OWED restart HA, then: check"


def check(args, cfg: pathlib.Path, ha: HA) -> str:
    stage = spec()
    record = load_json(cfg / RECORD, None)
    if not record:
        return "CHECK: not installed"
    changed = [r for r, h in record["files"].items() if not (cfg / r).is_file() or sha((cfg / r).read_bytes()) != h]
    for rel in changed:
        diag("changed", rel)
    config = ha.ws("lovelace/config", url_path="ranr-home", force=True)
    today = next((v for v in config.get("views", []) if v.get("path") == "today"), {})
    tab = "new" if card_config(today).get("calendars") else "OLD"
    page = ha.raw("/", auth=False).decode(errors="replace")
    listed = "listed" if card_url(stage["version"]) in page else "NOT-LISTED"
    js = "served" if (cfg / CARD).is_file() and served(ha, card_url(stage["version"]), (cfg / CARD).read_bytes()) else "NOT-SERVED"
    states = ha.states()
    auto = next((s["state"] for s in states.values()
                 if s["entity_id"].startswith("automation.") and s["attributes"].get("id") == "ranr_meals_copy"), "MISSING")
    meals = states.get("sensor.ranr_feed_meals", {}).get("state", "MISSING")
    logerr = log_errors(ha, record["at"], ("ranr_home", "ranr-home", "lovelace", "ranr meals", "ranr_meals"))
    ok = not changed and tab == "new" and listed == "listed" and js == "served" and auto == "on" and logerr == "0"
    return (f"RESTART-CHECK {'OK' if ok else 'CHECK'} LOGERR={logerr} tab={tab} module={listed} js={js} "
            f"copy={auto} meals={meals} changed={len(changed)}")


def rollback(args, cfg: pathlib.Path, ha) -> str:
    record = load_json(cfg / RECORD, None)
    if not record:
        return "NOTHING TO ROLL BACK"
    kept = cfg / "ranr_backup" / record["backup"]
    for rel, was in record["previous"].items():
        if not (kept / rel).is_file() or sha((kept / rel).read_bytes()) != was:
            raise Refused(f"the backup of {rel} is not there")
        if not (cfg / rel).is_file() or sha((cfg / rel).read_bytes()) not in (record["files"][rel], was):
            raise Refused(f"{rel} was changed since package 065")
    archive(cfg, [*record["previous"], MEALS], "065-rolledback")
    for rel in record["previous"]:
        write(cfg / rel, (kept / rel).read_bytes())
    dash = load_json(cfg / DASH_RECORD, {})
    owned = dash.get("stages", {}).get("S2c", {}).get("files")
    if owned is not None:
        owned.update(record["previous"])
        save_json(cfg / DASH_RECORD, dash)
    os.replace(cfg / RECORD, kept / "065.installed.rolledback.json")
    os.utime(cfg / DASH)
    return "ROLLED BACK files=4; OWED restart HA"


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
OUT=$(printf '%s' "$TOK" | timeout -k 30 1500 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST_STAGE/install_065.py" \
  --config /opt/haconfig --hass /opt/havenv312/bin/hass $MODE 2>&1)
printf '%s\n' "$OUT" >> "$DIAG"
printf '%s\n' "$OUT"
LAST=$(printf '%s\n' "$OUT" | tail -1)
case "$LAST" in
  "RESULT: "*) ;;
  *) LAST="RESULT: 065-mealstoday FAILED: no result line (stopped or timed out); diag=work/065-mealstoday.diag" ;;
esac
LAST=${LAST#RESULT: }; LAST=${LAST#* }                  # the report already starts with the package name
puller_report "065-mealstoday" "$LAST" "$SELF_SHA"
echo "package 065-mealstoday done"
