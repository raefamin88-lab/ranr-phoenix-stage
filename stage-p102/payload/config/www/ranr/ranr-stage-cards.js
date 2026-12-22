/* RANR Home — Stage P, package P-1 — staging cards (own code, no dependencies).
 *
 * One ES module, registered once through `frontend: extra_module_url` (see packages/ranr_stage_p1.yaml).
 * It provides:
 *   1. the CARD LOADER: reads /local/ranr/cards.json (never cached). A card marked `registered: true` is
 *      already a Lovelace resource: the loader does NOT import it a second time (that threw "already
 *      defined" in P-1.0.0); it only waits for it and reports whether it really defined its element.
 *      Any other PINNED card is loaded with ?v=<pinned release>; an unpinned entry is NOT loaded
 *      (fail-closed). Landing or bumping a card needs only a file change, not an HA restart.
 *   2. custom:ranr-version-footer   - version footer + loader report + "CACHED OLD JS" detector.
 *   3. custom:ranr-viewport-probe   - measures the usable height: the window's scrolling height minus the
 *      FIXED bars (header, bottom bar). P-1.0.0 reported the content height of the view by mistake.
 *   4. custom:ranr-hold-probe       - 0.8 s hold-to-confirm built on pointer events (D8 / check 15).
 *
 * Nothing here reads a credential, an entity other than the one a card is configured with, or the
 * network beyond /local/ranr/cards.json and the pinned card files.
 */

export const PACKAGE = 'P-1';
export const VERSION = 'P-1.0.2';
export const BUILT = '23/12';

/* ------------------------------------------------------------------ pure logic (unit-tested in node) */

/** Decide what the loader should do with each manifest entry. Pure: no DOM, no network. */
export function planLoads(manifest, isDefined) {
  const out = [];
  const cards = manifest && Array.isArray(manifest.cards) ? manifest.cards : null;
  if (!cards) return [{ id: '(manifest)', action: 'error', why: 'cards.json has no cards list' }];
  for (const c of cards) {
    const id = String(c && c.id || '?');
    if (!c || typeof c.url !== 'string' || !c.url.startsWith('/local/')) {
      out.push({ id, action: 'error', why: 'url must start with /local/' });
    } else if (c.registered === true) {
      // Already a Lovelace resource: importing it again makes customElements.define throw. Only the boolean true counts.
      out.push({ id, action: 'registered', tag: c.tag || null, release: typeof c.release === 'string' ? c.release.trim() : '', why: 'registered Lovelace resource; not imported a second time' });
    } else if (c.tag && isDefined(c.tag)) {
      out.push({ id, action: 'skip', why: 'already defined by another resource' });
    } else if (typeof c.release !== 'string' || !c.release.trim()) {
      out.push({ id, action: 'skip', why: 'not pinned (release is empty) - fail-closed' });
    } else {
      out.push({ id, action: 'load', url: c.url + '?v=' + encodeURIComponent(c.release.trim()), release: c.release.trim() });
    }
  }
  return out;
}

/**
 * Hold-to-confirm tracker. A press becomes a HOLD only if the pointer stays down for `holdMs` without
 * moving more than `tolerancePx`. A press that ends sooner is a TAP (hint only, never an action). A press
 * that moves too far (a scroll drag) is CANCELLED and must never fire. Timers are injected for testing.
 */
export function createHoldTracker({ holdMs = 800, tolerancePx = 10, setTimer = setTimeout, clearTimer = clearTimeout, now = () => Date.now(), onHold = () => {}, onEnd = () => {} } = {}) {
  let st = null; // {x, y, t0, timer, done}
  const finish = (result, extra) => {
    if (!st) return;
    const s = st; st = null;
    if (s.timer) clearTimer(s.timer);
    onEnd(Object.assign({ result, heldMs: now() - s.t0 }, extra || {}));
  };
  return {
    down(x, y) {
      if (st) return;
      st = { x, y, t0: now(), timer: null, done: false };
      st.timer = setTimer(() => {
        if (!st || st.done) return;
        st.done = true;
        st.timer = null;
        onHold({ heldMs: now() - st.t0 });
      }, holdMs);
    },
    move(x, y) {
      if (!st) return;
      if (Math.abs(x - st.x) > tolerancePx || Math.abs(y - st.y) > tolerancePx) finish('cancelled', { why: 'moved' });
    },
    up() {
      if (!st) return;
      finish(st.done ? 'hold' : 'tap');
    },
    cancel(why) { finish('cancelled', { why: why || 'cancelled' }); },
    get active() { return !!st; },
  };
}

/**
 * Usable height of the view, from plain numbers (pure, unit-tested). In Home Assistant the DOCUMENT scrolls:
 * `docClientHeight` is the window's height, and the app's top bar / any bottom bar are position:fixed.
 * `fixedRects` are the bounding boxes of fixed elements. Only WIDE, SHORT ones count as bars: a full-screen
 * overlay (snowflakes, a dialog) or a floating button is not a bar. Returns {usable, top, bottom}.
 */
export function usableHeight({ docClientHeight, innerHeight, innerWidth, fixedRects }) {
  const H = Number(innerHeight) || 0, W = Number(innerWidth) || 0;
  const total = Number(docClientHeight) > 0 ? Number(docClientHeight) : H;
  const bars = (fixedRects || []).filter((r) => r && r.width >= W * 0.6 && r.height > 20 && r.height <= H * 0.25);
  const top = Math.max(0, ...bars.filter((r) => r.top <= 1).map((r) => r.bottom));
  const bottom = Math.max(0, ...bars.filter((r) => r.bottom >= H - 1).map((r) => H - r.top));
  return { usable: Math.max(0, Math.round(total - top - bottom)), top: Math.round(top), bottom: Math.round(bottom) };
}

/** Format a duration in ms for the probes. */
export const fmtMs = (n) => (n == null || isNaN(n) ? '-' : n >= 1000 ? (n / 1000).toFixed(2) + ' s' : Math.round(n) + ' ms');

/* ------------------------------------------------------------------ browser-only part */

const hasDom = typeof window !== 'undefined' && typeof document !== 'undefined' && typeof customElements !== 'undefined';
const T_START = (typeof performance !== 'undefined' && performance.now) ? performance.now() : 0;

const REGISTERED_WAIT_MS = 8000;
const loaderReport = { started: false, done: false, items: [], manifestOk: null, ms: null };
const listeners = new Set();
const notify = () => listeners.forEach((f) => { try { f(); } catch (e) { /* a card gone from the page */ } });

async function runLoader() {
  if (loaderReport.started) return;
  loaderReport.started = true;
  const t0 = performance.now();
  let manifest = null;
  try {
    const r = await fetch('/local/ranr/cards.json?_=' + Date.now(), { cache: 'no-store' });
    if (!r.ok) throw new Error('HTTP ' + r.status);
    manifest = await r.json();
    loaderReport.manifestOk = true;
  } catch (e) {
    loaderReport.manifestOk = false;
    loaderReport.items = [{ id: '(manifest)', state: 'error', why: String(e && e.message || e) }];
  }
  if (manifest) {
    const plan = planLoads(manifest, (tag) => !!customElements.get(tag));
    loaderReport.items = plan.map((p) => ({ id: p.id, tag: p.tag || null, state: p.action === 'load' ? 'loading' : p.action === 'registered' ? 'waiting' : p.action === 'skip' ? 'skipped' : 'error', why: p.why || '', release: p.release }));
    notify();
    await Promise.all(plan.map(async (p, i) => {
      if (p.action === 'registered') {
        // Wait (up to REGISTERED_WAIT_MS) for the registered resource to define its element, and say plainly if it never does.
        const t1 = performance.now();
        if (!p.tag) { loaderReport.items[i] = { id: p.id, state: 'error', why: 'registered:true needs a tag to wait for', release: p.release }; notify(); return; }
        const ok = await Promise.race([customElements.whenDefined(p.tag).then(() => true), new Promise((r) => setTimeout(() => r(false), REGISTERED_WAIT_MS))]);
        loaderReport.items[i] = ok
          ? { id: p.id, tag: p.tag, state: 'registered', release: p.release, ms: Math.round(performance.now() - t1) }
          : { id: p.id, tag: p.tag, state: 'missing', release: p.release, why: `registered resource, but <${p.tag}> was not defined within ${REGISTERED_WAIT_MS / 1000} s (resource missing or failed?)` };
        notify();
        return;
      }
      if (p.action !== 'load') return;
      const t1 = performance.now();
      try {
        const head = await fetch(p.url, { method: 'HEAD', cache: 'no-store' });
        if (!head.ok) throw new Error('HTTP ' + head.status + ' (file not landed?)');
        await import(/* @vite-ignore */ p.url);
        loaderReport.items[i] = { id: p.id, state: 'loaded', release: p.release, ms: Math.round(performance.now() - t1) };
      } catch (e) {
        loaderReport.items[i] = { id: p.id, state: 'missing', why: String(e && e.message || e) };
      }
      notify();
    }));
  }
  loaderReport.done = true;
  loaderReport.ms = Math.round(performance.now() - t0);
  notify();
}

const css = `
  :host{display:block}
  .box{box-sizing:border-box;border-radius:12px;background:#1c1c1c;color:#F2F5F9;padding:12px 14px;font:14px/1.4 Roboto,system-ui,sans-serif}
  .dim{color:#B4BDCC}.ok{color:#3DDC84}.warn{color:#FFB020}.bad{color:#FF5C5C}
  b{font-weight:600} table{border-collapse:collapse;width:100%} td{padding:2px 6px 2px 0;vertical-align:top}
`;

/* Define our elements only AFTER Home Assistant's own core has defined <home-assistant>. This module is loaded
   (extra_module_url) before the core bundle has finished installing its own custom-elements registry; on a COLD
   first load of the frontend used by the local test rig (HA 2026.2.3) an element defined too early was invisible to the
   dashboard ("Custom element doesn't exist: ranr-version-footer") although the module had run. Waiting for the core is
   harmless when the order is the other way round, and a 10 s fallback defines anyway. */
const CORE_READY = hasDom
  ? Promise.race([customElements.whenDefined('home-assistant'), new Promise((r) => setTimeout(r, 10000))])
  : Promise.resolve();
function defineOnce(tag, cls) { if (hasDom) CORE_READY.then(() => { if (!customElements.get(tag)) customElements.define(tag, cls); }); }

if (hasDom) {
  window.__ranrStage = { version: VERSION, package: PACKAGE, built: BUILT, loaderReport };
  runLoader();

  /* ---- version footer ---- */
  class RanrVersionFooter extends HTMLElement {
    constructor() { super(); this.attachShadow({ mode: 'open' }); this._on = () => this._render(); }
    setConfig(c) { this._c = c || {}; this._render(); }
    getCardSize() { return 2; }
    connectedCallback() { listeners.add(this._on); this._render(); }
    disconnectedCallback() { listeners.delete(this._on); }
    _render() {
      const want = (this._c && this._c.expect_version) || '';
      const mismatch = want && want !== VERSION;
      const rows = loaderReport.items.map((it) => {
        const cls = (it.state === 'loaded' || it.state === 'registered') ? 'ok' : (it.state === 'loading' || it.state === 'waiting') ? 'dim' : it.state === 'skipped' ? 'warn' : 'bad';
        const rel = it.release ? ' ' + it.release : '';
        const live = it.tag ? (customElements.get(it.tag) ? ' · element defined: yes' : ' · element defined: NO') : '';
        const note = it.why || (it.ms != null ? (it.state === 'registered' ? 'defined after ' : '') + it.ms + ' ms' : '');
        return `<tr><td>${it.id}</td><td class="${cls}">${it.state}${rel}</td><td class="dim">${note}${live}</td></tr>`;
      }).join('');
      this.shadowRoot.innerHTML = `<style>${css}</style><div class="box">
        <div><b>RANR ${PACKAGE}</b> · module <b>${VERSION}</b> · built ${BUILT}${want ? ` · dashboard expects <b>${want}</b>` : ''}</div>
        ${mismatch ? `<div class="bad"><b>CACHED OLD JS</b>: this page loaded ${VERSION} but the dashboard expects ${want}. Reload the page; if it stays, clear the app cache.</div>` : (want ? `<div class="ok">Version matches the dashboard.</div>` : '')}
        <div class="dim">Card loader: ${loaderReport.done ? 'done in ' + fmtMs(loaderReport.ms) : loaderReport.started ? 'running' : 'not started'}${loaderReport.manifestOk === false ? ' · <span class="bad">cards.json not readable</span>' : ''}</div>
        ${rows ? `<table>${rows}</table>` : ''}
      </div>`;
    }
  }
  defineOnce('ranr-version-footer', RanrVersionFooter);

  /* ---- viewport probe ---- */
  class RanrViewportProbe extends HTMLElement {
    constructor() { super(); this.attachShadow({ mode: 'open' }); this._t0 = performance.now(); }
    setConfig(c) { this._c = c || {}; this._render(); }
    getCardSize() { return 4; }
    connectedCallback() {
      this._tc = Math.round(performance.now());
      this._rz = () => this._render();
      window.addEventListener('resize', this._rz);
      if (window.visualViewport) window.visualViewport.addEventListener('resize', this._rz);
      this._render();
      setTimeout(() => this._render(), 600);
      setTimeout(() => this._render(), 3000);
    }
    disconnectedCallback() {
      window.removeEventListener('resize', this._rz);
      if (window.visualViewport) window.visualViewport.removeEventListener('resize', this._rz);
    }
    /* Fixed elements anywhere on the page (through shadow roots): input for usableHeight(). */
    _fixedRects() {
      const out = [];
      const walk = (root) => root.querySelectorAll('*').forEach((e) => {
        if (e.shadowRoot) walk(e.shadowRoot);
        if (getComputedStyle(e).position === 'fixed') { const r = e.getBoundingClientRect(); out.push({ top: r.top, bottom: r.bottom, width: r.width, height: r.height, tag: e.tagName.toLowerCase() }); }
      });
      walk(document);
      return out;
    }
    _render() {
      const vv = window.visualViewport;
      const nav = (performance.getEntriesByType && performance.getEntriesByType('navigation')[0]) || null;
      const se = document.scrollingElement || document.documentElement;
      const m = usableHeight({ docClientHeight: se.clientHeight, innerHeight: window.innerHeight, innerWidth: window.innerWidth, fixedRects: this._fixedRects() });
      const hasView = m.usable > 0;
      const rows = [
        ['window.innerHeight × innerWidth', `${window.innerHeight} × ${window.innerWidth} px`],
        ['visualViewport height', vv ? Math.round(vv.height) + ' px' : 'n/a'],
        ['screen height × width / DPR', `${screen.height} × ${screen.width} / ${window.devicePixelRatio}`],
        ['Usable view height (window minus fixed bars)', hasView ? `<b>${m.usable} px</b> (top bar ${m.top} px, bottom bar ${m.bottom} px)` : 'not found'],
        ['"One screen" budget for the caps', hasView ? `1.0 = ${m.usable} px · tab cap 1.3 = ${Math.round(m.usable * 1.3)} px · popup cap 1.5 = ${Math.round(m.usable * 1.5)} px` : '-'],
        ['This page, in total (scroll height − top bar)', hasView ? `${Math.max(0, se.scrollHeight - m.top)} px = ${((se.scrollHeight - m.top) / m.usable).toFixed(2)} screens (this test view is long on purpose; the caps apply to real tabs)` : '-'],
        ['This card sits at', Math.round(this.getBoundingClientRect().top) + ' px from the top of the window'],
        ['Module evaluated / card attached', `${fmtMs(T_START)} / ${fmtMs(this._tc)} after page start`],
        ['Page DOM ready', nav ? fmtMs(nav.domContentLoadedEventEnd) : 'n/a'],
      ];
      this.shadowRoot.innerHTML = `<style>${css}</style><div class="box"><div><b>Viewport probe</b> <span class="dim">(read the numbers off the Pixel 6, portrait, in the companion app)</span></div>
        <table>${rows.map((r) => `<tr><td class="dim">${r[0]}</td><td>${r[1]}</td></tr>`).join('')}</table></div>`;
    }
  }
  defineOnce('ranr-viewport-probe', RanrViewportProbe);

  /* ---- hold probe (0.8 s hold-to-confirm) ---- */
  /* Built once, then only text is updated: re-rendering under a finger would swallow the pointer-up. */
  class RanrHoldProbe extends HTMLElement {
    constructor() { super(); this.attachShadow({ mode: 'open' }); this._log = []; this._count = 0; this._flash = false; }
    setConfig(c) {
      this._c = Object.assign({ hold_ms: 800, name: 'Hold to confirm', tolerance_px: 10 }, c || {});
      this._tracker = createHoldTracker({
        holdMs: Number(this._c.hold_ms) || 800, tolerancePx: Number(this._c.tolerance_px) || 10,
        onHold: () => this._fire(),
        onEnd: (e) => this._push(e.result === 'tap' ? `tap ${fmtMs(e.heldMs)} · hint only, nothing changed`
          : e.result === 'hold' ? `hold ${fmtMs(e.heldMs)} · action sent`
          : `cancelled (${e.why}) after ${fmtMs(e.heldMs)} · nothing changed`),
      });
      this._build();
    }
    set hass(h) { this._hass = h; }
    getCardSize() { return 3; }
    _build() {
      const hold = Number(this._c.hold_ms) || 800;
      this.shadowRoot.innerHTML = `<style>${css}
        .btn{touch-action:pan-y;user-select:none;-webkit-user-select:none;min-height:64px;display:flex;align-items:center;justify-content:center;flex-direction:column;
          border-radius:20px;border:1px solid rgba(255,255,255,.14);background:rgba(255,255,255,.08);cursor:pointer;text-align:center}
        .btn.flash{background:rgba(61,220,132,.28)}
        .hint{font-size:13px;color:#B4BDCC}</style>
        <div class="box"><div id="b" class="btn" role="button" tabindex="0" aria-label="${this._c.name}. Press and hold for ${hold} milliseconds to confirm.">
          <div><b>${this._c.name}</b></div><div class="hint" id="h"></div></div>
        <div class="dim" id="l" style="margin-top:6px"></div></div>`;
      const b = this.shadowRoot.getElementById('b');
      b.addEventListener('pointerdown', (e) => { try { b.setPointerCapture(e.pointerId); } catch (x) { /* optional */ } this._tracker.down(e.clientX, e.clientY); });
      b.addEventListener('pointermove', (e) => this._tracker.move(e.clientX, e.clientY));
      b.addEventListener('pointerup', () => this._tracker.up());
      b.addEventListener('pointercancel', () => this._tracker.cancel('pointer cancelled (scroll took over)'));
      b.addEventListener('contextmenu', (e) => e.preventDefault());
      this._update();
    }
    _update() {
      const r = this.shadowRoot;
      const b = r.getElementById('b'), h = r.getElementById('h'), l = r.getElementById('l');
      if (!b) return;
      b.classList.toggle('flash', this._flash);
      h.textContent = `${this._flash ? 'Confirmed' : `Hold ${((Number(this._c.hold_ms) || 800) / 1000).toFixed(1)} s`} · confirmed ${this._count}×`;
      l.innerHTML = this._log.length ? this._log.join('<br>') : 'Try: a quick tap, a full hold, then drag your finger across it while holding.';
    }
    _push(msg) { this._log.unshift(msg); this._log.length = Math.min(this._log.length, 5); this._update(); }
    _fire() {
      this._count++;
      this._flash = true;
      const ent = this._c.entity;
      if (this._hass && ent && ent.split('.')[0] === 'input_boolean') this._hass.callService('input_boolean', 'toggle', { entity_id: ent });
      this._update();
      setTimeout(() => { this._flash = false; this._update(); }, 700);
    }
  }
  defineOnce('ranr-hold-probe', RanrHoldProbe);

  window.customCards = window.customCards || [];
  [['ranr-version-footer', 'RANR version footer'], ['ranr-viewport-probe', 'RANR viewport probe'], ['ranr-hold-probe', 'RANR hold probe']]
    .forEach(([type, name]) => { if (!window.customCards.some((c) => c.type === type)) window.customCards.push({ type, name, description: 'RANR Stage P staging card (' + VERSION + ')' }); });
}
