/* glass-kit.js - Home Glass smooth entry + approvals (Claude 18/10/2026 for Raef: "approving things on HA isn't smooth").
 *  <glass-form-card>    every pop-up / page form: "Just say it" line ("Sat 10am Bunnings 2h"), big tap date strip + time chips,
 *                       the phone's own date/time picker, number pad + steppers + $ chips, choice chips, one Save button.
 *                       Fields are the same input_* helpers the save scripts already read, so nothing behind the scenes changes.
 *  <glass-approve-card> everything waiting for a yes: swipe right = yes, left = no, buttons too, "Approve all" with ticks,
 *                       no "are you sure?" - a 5-second Undo bar instead (nothing is sent until the bar runs out).
 * Loaded as a Lovelace module resource (/local/glass/glass-kit.js). Placed by tools/ha_glass_zz_forms.py. */
const GK_VER = "1.0.0";
const GC = { ok: "#5EE6C8", soon: "#FBBF24", now: "#FF6B6B", info: "#8CCBFF", violet: "#B6A6FF", off: "rgba(255,255,255,.35)" };
const pad = n => String(n).padStart(2, "0");
const isoD = d => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
const dmy = d => `${pad(d.getDate())}/${pad(d.getMonth() + 1)}/${d.getFullYear()}`;
const esc = s => String(s == null ? "" : s).replace(/[<>&"]/g, c => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", '"': "&quot;" })[c]);
const DAYS = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"];
const MONTHS = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
const dayLabel = (d, today) => { const t = new Date(today); t.setHours(0, 0, 0, 0); const x = new Date(d); x.setHours(0, 0, 0, 0);
  const diff = Math.round((x - t) / 864e5); if (diff === 0) return "Today"; if (diff === 1) return "Tmrw"; if (diff === -1) return "Yday";
  return x.toLocaleDateString("en-AU", { weekday: "short" }); };

/* ---------------------------------------------------------------- "Just say it" parser (Sydney, DD/MM) */
function parseSay(input, now = new Date()) {
  let s = " " + String(input || "").replace(/\s+/g, " ") + " ";
  const out = {}; const cut = re => { s = s.replace(re, " "); };
  let m;
  if ((m = s.match(/\$\s?(\d+(?:[.,]\d{1,2})?)/))) { out.amount = parseFloat(m[1].replace(",", ".")); cut(m[0]); }
  if ((m = s.match(/\bfor\s+(\d+(?:\.\d+)?)\s*(h|hr|hrs|hour|hours)\b/i) || s.match(/\b(\d+(?:\.\d+)?)\s*(h|hr|hrs|hours)\b/i))) { out.hours = parseFloat(m[1]); cut(m[0]); }
  else if ((m = s.match(/\bfor\s+(\d+)\s*(m|min|mins|minutes)\b/i))) { out.hours = Math.round(parseInt(m[1]) / 15) / 4; cut(m[0]); }
  if (/\ball[ -]?day\b/i.test(s)) { out.hours = 0; out.allDay = true; cut(/\ball[ -]?day\b/i); }
  if ((m = s.match(/\b(?:at\s+)?(\d{1,2})(?::|\.)?(\d{2})?\s?(am|pm|a\.m\.|p\.m\.)(?=\W)/i))) {
    let h = parseInt(m[1]) % 12; if (/p/i.test(m[3])) h += 12; out.time = `${pad(h)}:${m[2] || "00"}`; cut(m[0]);
  } else if ((m = s.match(/\b(?:at\s+)?([01]?\d|2[0-3])[:.]([0-5]\d)\b/))) { out.time = `${pad(m[1])}:${m[2]}`; cut(m[0]); }
  else if ((m = s.match(/\b(noon|midday)\b/i))) { out.time = "12:00"; cut(m[0]); }
  else if ((m = s.match(/\b(?:in the |this )?(morning|arvo|afternoon|evening|tonight)\b/i))) {
    out.time = { morning: "09:00", arvo: "15:00", afternoon: "15:00", evening: "18:00", tonight: "19:00" }[m[1].toLowerCase()];
    if (/tonight/i.test(m[1])) { const t = new Date(now); t.setHours(0, 0, 0, 0); out.date = t; } cut(m[0]); }
  const base = new Date(now); base.setHours(0, 0, 0, 0);
  if ((m = s.match(/\b(today)\b/i))) { out.date = new Date(base); cut(m[0]); }
  else if ((m = s.match(/\b(tomorrow|tmrw|tmr)\b/i))) { out.date = new Date(base.getTime() + 864e5); cut(m[0]); }
  else if ((m = s.match(/\b(yesterday)\b/i))) { out.date = new Date(base.getTime() - 864e5); cut(m[0]); }
  else if ((m = s.match(/\bin\s+(\d+)\s+(day|days|week|weeks)\b/i))) { const n = parseInt(m[1]) * (/week/i.test(m[2]) ? 7 : 1); out.date = new Date(base.getTime() + n * 864e5); cut(m[0]); }
  else if ((m = s.match(/\bnext week\b/i))) { out.date = new Date(base.getTime() + 7 * 864e5); cut(m[0]); }
  else if ((m = s.match(/\b(\d{1,2})[\/.-](\d{1,2})(?:[\/.-](\d{2,4}))?\b/))) {
    let y = m[3] ? parseInt(m[3]) : base.getFullYear(); if (y < 100) y += 2000; const d = new Date(y, parseInt(m[2]) - 1, parseInt(m[1]));
    if (!m[3] && d < base) d.setFullYear(y + 1); out.date = d; cut(m[0]);
  } else if ((m = s.match(new RegExp("\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+(" + MONTHS.join("|") + ")[a-z]*\\b", "i")) ||
             s.match(new RegExp("\\b(" + MONTHS.join("|") + ")[a-z]*\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b", "i")))) {
    const a = /\d/.test(m[1]) ? [m[1], m[2]] : [m[2], m[1]]; const mo = MONTHS.indexOf(a[1].slice(0, 3).toLowerCase());
    const d = new Date(base.getFullYear(), mo, parseInt(a[0])); if (d < base) d.setFullYear(d.getFullYear() + 1); out.date = d; cut(m[0]);
  } else if ((m = s.match(new RegExp("\\b(next\\s+|this\\s+|on\\s+)?(" + DAYS.map(d => d.slice(0, 3)).join("|") + ")[a-z]*\\b", "i")))) {
    const want = DAYS.findIndex(d => d.startsWith(m[2].toLowerCase().slice(0, 3))); let add = (want - base.getDay() + 7) % 7;
    if (add === 0 && !/this/i.test(m[1] || "")) add = 7;
    out.date = new Date(base.getTime() + add * 864e5); cut(m[0]);
  }
  s = s.replace(/\b(on|at|for|by|this|the)\s*$/i, " ").replace(/^\s*(on|at|for|by)\b/i, " ");
  out.title = s.replace(/\s+/g, " ").replace(/\s+([,.])/g, "$1").replace(/^[\s,.-]+|[\s,.-]+$/g, "");
  if (out.title) out.title = out.title[0].toUpperCase() + out.title.slice(1);
  return out;
}

/* ---------------------------------------------------------------- shared look */
const BASE_CSS = `
:host{display:block}
.wrap{display:flex;flex-direction:column;gap:12px;color:var(--primary-text-color,#fff);font-family:inherit}
.intro{font-size:13px;font-weight:700;opacity:.72;line-height:1.4;white-space:normal}
.lab{font-size:12px;font-weight:800;letter-spacing:.07em;opacity:.75;text-transform:uppercase;margin-bottom:6px}
.box{background:rgba(255,255,255,.045);border:1px solid rgba(255,255,255,.09);border-radius:18px;padding:12px}
input.txt{width:100%;box-sizing:border-box;font:inherit;font-size:17px;font-weight:700;color:inherit;background:rgba(255,255,255,.07);
  border:1px solid rgba(255,255,255,.14);border-radius:14px;padding:13px 14px;outline:none}
input.txt:focus{border-color:${GC.info}}
.say{border-color:${GC.violet}66}
.prev{display:flex;flex-wrap:wrap;gap:6px;margin-top:8px;min-height:4px}
.pill{font-size:12.5px;font-weight:800;padding:5px 10px;border-radius:999px;background:${GC.violet}22;color:${GC.violet}}
.strip{display:flex;flex-wrap:wrap;gap:8px;padding:2px 2px 6px}
.strip::-webkit-scrollbar{display:none}
.day{flex:0 0 58px;height:64px;border-radius:16px;scroll-snap-align:start;display:flex;flex-direction:column;align-items:center;justify-content:center;
  background:rgba(255,255,255,.07);border:1px solid rgba(255,255,255,.12);cursor:pointer;user-select:none}
.day b{font-size:19px;font-weight:900;line-height:1}.day span{font-size:12px;font-weight:800;opacity:.75;margin-top:3px}
.on{background:${GC.info}33!important;border-color:${GC.info}!important;color:#fff}
.chips{display:flex;flex-wrap:wrap;gap:8px}
.chip{min-height:44px;min-width:56px;padding:0 14px;border-radius:22px;display:inline-flex;align-items:center;justify-content:center;
  font-size:15px;font-weight:800;background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.14);cursor:pointer;user-select:none;box-sizing:border-box}
.chip.ghost{background:none;border-style:dashed}
.native{position:absolute;opacity:0;width:1px;height:1px;pointer-events:none}
.num{display:flex;align-items:center;gap:10px}
.num input{flex:1;text-align:center;font-size:24px;font-weight:900}
.step{width:52px;height:52px;border-radius:26px;font-size:26px;font-weight:900;display:flex;align-items:center;justify-content:center;
  background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.14);cursor:pointer;user-select:none;flex:none}
.save{min-height:52px;border-radius:18px;display:flex;align-items:center;justify-content:center;gap:8px;font-size:17px;font-weight:900;
  background:${GC.ok};color:#0d1420;cursor:pointer;user-select:none;border:none;font-family:inherit}
.save[busy]{opacity:.6;pointer-events:none}
.err{color:${GC.now};font-size:13px;font-weight:800}
.hint{font-size:12px;opacity:.65;font-weight:700;margin-top:6px}
`;

function gkBrowserId() { try { const v = localStorage.getItem("browser_mod-browser-id"); if (!v) return null; try { return JSON.parse(v); } catch (e) { return v; } } catch (e) { return null; } }
function gkToast(hass, msg) {
  const id = gkBrowserId(); if (!id) return;
  hass.callService("browser_mod", "notification", { message: msg, duration: 2500, browser_id: [id] }).catch(() => {});
}
function gkClosePopup(hass) {
  const id = gkBrowserId(); if (id) hass.callService("browser_mod", "close_popup", { browser_id: [id] }).catch(() => {});
}

/* ---------------------------------------------------------------- <glass-form-card> */
class GlassFormCard extends HTMLElement {
  setConfig(c) {
    if (!c || !Array.isArray(c.fields)) throw new Error("glass-form-card needs fields");
    this._c = c; this._v = {}; this._dirty = {}; this._built = false; this._seen = {};
    if (!this.shadowRoot) this.attachShadow({ mode: "open" });
  }
  getCardSize() { return 3 + (this._c ? this._c.fields.length : 0); }
  getGridOptions() { return { columns: 12, rows: "auto" }; }
  set hass(h) { this._hass = h; if (!this._built) this._build(); else this._sync(); }

  _st(e) { return (this._hass && this._hass.states[e]) || null; }
  _kind(f) {
    if (f.kind) return f.kind;
    const e = f.entity, dom = e.split(".")[0], st = this._st(e), a = (st && st.attributes) || {}, lab = (f.name || a.friendly_name || "").toLowerCase();
    if (dom === "input_datetime") return a.has_date && a.has_time ? "datetime" : (a.has_time ? "time" : "date");
    if (dom === "input_select") return "select";
    if (dom === "input_number") return /\$|aud/i.test(a.unit_of_measurement || "") || /amount|cost|price|\$|target|saved|limit|budget/.test(lab) ? "money" : "number";
    if ((/\b(day|date|due|when|birthday|born|dob)\b/.test(lab) || /dd\/mm|next charge/.test(lab)) && !/how|name|title/.test(lab)) return "date";
    if (/^where/.test(lab)) return "where";
    if (/amount|cost|price|\$|how much|target|saved|limit|budget/.test(lab)) return "money";
    if (/how many|qty|quantity|count|tokens|points/.test(lab)) return "count";
    return "text";
  }
  _cur(f) {
    if (f.entity in this._v) return this._v[f.entity];
    const st = this._st(f.entity); let v = st ? st.state : "";
    if (v === "unknown" || v === "unavailable") v = "";
    return v;
  }
  _set(f, v, fromUser = true) {
    this._v[f.entity] = v; if (fromUser) this._dirty[f.entity] = true;
    this._renderField(f); this._preview();
    if (fromUser && !this._c.submit) this._write(f).catch(() => {});
  }
  async _write(f) {
    const e = f.entity, dom = e.split(".")[0], v = this._cur(f), k = this._kind(f);
    if (dom === "input_text") return this._hass.callService("input_text", "set_value", { entity_id: e, value: String(v ?? "").slice(0, 255) });
    if (dom === "input_number") return this._hass.callService("input_number", "set_value", { entity_id: e, value: Number(v) || 0 });
    if (dom === "input_select") return v ? this._hass.callService("input_select", "select_option", { entity_id: e, option: v }) : null;
    if (dom === "input_datetime" && v) {
      if (k === "datetime") return this._hass.callService("input_datetime", "set_datetime", { entity_id: e, datetime: v.length === 16 ? v + ":00" : v });
      if (k === "date") return this._hass.callService("input_datetime", "set_datetime", { entity_id: e, date: v.slice(0, 10) });
      return this._hass.callService("input_datetime", "set_datetime", { entity_id: e, time: v.length === 5 ? v + ":00" : v });
    }
  }
  _sync() {   // the open-script fills the boxes just before the pop-up opens: follow HA until the person touches a field
    for (const f of this._c.fields) if (!this._dirty[f.entity]) { const st = this._st(f.entity); const v = st ? st.state : "";
      if (this._seen[f.entity] !== v) { this._seen[f.entity] = v; delete this._v[f.entity]; this._renderField(f); } }
  }
  _build() {
    this._built = true;
    const c = this._c, r = this.shadowRoot;
    const hasWhen = c.fields.some(f => ["date", "datetime"].includes(this._kind(f)));
    const hasTitle = c.fields.some(f => this._kind(f) === "text");
    const say = c.say !== false && hasWhen && hasTitle;
    r.innerHTML = `<style>${BASE_CSS}</style><div class="wrap">
      ${c.intro ? `<div class="intro">${esc(c.intro)}</div>` : ""}
      ${say ? `<div class="box"><div class="lab">✨ Just say it</div><input class="txt say" id="say" enterkeyhint="done" autocomplete="off"
         placeholder="e.g. Sat 10am Bunnings 2h"><div class="prev" id="prev"></div><div class="hint">Type it, or tap your keyboard's 🎤 - it fills everything below.</div></div>` : ""}
      ${c.fields.map((f, i) => `<div class="box" id="f${i}"></div>`).join("")}
      ${c.submit ? `<button class="save" id="save">${esc(c.submit.label || "Save")}</button><div class="err" id="err"></div>` : ""}
    </div>`;
    c.fields.forEach(f => { this._seen[f.entity] = (this._st(f.entity) || {}).state; this._renderField(f); });
    if (say) { const inp = r.getElementById("say"); let t; inp.addEventListener("input", () => { clearTimeout(t); t = setTimeout(() => this._applySay(inp.value), 250); }); }
    if (c.submit) r.getElementById("save").addEventListener("click", () => this._submit());
  }
  _applySay(text) {
    const p = parseSay(text); const F = this._c.fields;
    const title = F.find(f => this._kind(f) === "text");
    const sel = F.find(f => this._kind(f) === "select");
    let ttl = p.title || "";
    if (sel) { const opts = ((this._st(sel.entity) || {}).attributes || {}).options || [];
      const hit = opts.find(o => new RegExp("\\b" + o.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "\\b", "i").test(text));
      if (hit) { this._set(sel, hit); ttl = ttl.replace(new RegExp("\\s*\\b" + hit.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "\\b\\s*", "i"), " ").trim(); } }
    if (title && ttl) this._set(title, ttl[0].toUpperCase() + ttl.slice(1));
    const when = F.find(f => ["date", "datetime"].includes(this._kind(f)));
    if (when && (p.date || p.time)) {
      const k = this._kind(when); const cur = this._cur(when) || "";
      const d = p.date || (/^\d{4}-\d{2}-\d{2}/.test(cur) ? new Date(cur.slice(0, 10) + "T00:00") : new Date());
      if (k === "datetime") { const tm = p.time || (cur.length >= 16 ? cur.slice(11, 16) : "09:00"); this._set(when, `${isoD(d)} ${tm}`); }
      else if (when.entity.startsWith("input_text.")) this._set(when, dmy(d)); else this._set(when, isoD(d));
    }
    const hrs = F.find(f => /hour|long/.test((f.name || "").toLowerCase()) && f.entity.startsWith("input_number."));
    if (hrs && (p.hours != null || (p.date && !p.time))) this._set(hrs, String(p.hours != null ? p.hours : 0));
    const money = F.find(f => this._kind(f) === "money"); if (money && p.amount != null) this._set(money, String(p.amount));
  }
  _preview() {
    const el = this.shadowRoot.getElementById("prev"); if (!el) return; const pills = [];
    for (const f of this._c.fields) { const v = this._cur(f); if (v === "" || v == null || !this._dirty[f.entity]) continue;
      const k = this._kind(f); let t = v;
      if (k === "datetime") { const d = new Date(String(v).replace(" ", "T")); t = isNaN(d) ? v : d.toLocaleDateString("en-AU", { weekday: "short", day: "2-digit", month: "2-digit" }) + " " + String(v).slice(11, 16); }
      else if (k === "date" && /^\d{4}-/.test(v)) { const d = new Date(v + "T00:00"); t = d.toLocaleDateString("en-AU", { weekday: "short", day: "2-digit", month: "2-digit" }); }
      else if (k === "money") t = "$" + v; else if (/hour|long/.test((f.name || "").toLowerCase())) t = Number(v) === 0 ? "all day" : v + " h";
      pills.push(`<span class="pill">${esc(t)}</span>`); }
    el.innerHTML = pills.join("");
  }
  _renderField(f) {
    const i = this._c.fields.indexOf(f), box = this.shadowRoot.getElementById("f" + i); if (!box) return;
    const k = this._kind(f), v = this._cur(f), st = this._st(f.entity), a = (st && st.attributes) || {};
    const name = esc(f.name || a.friendly_name || f.entity);
    if (k === "text") {
      const inp0 = box.querySelector("#i");
      if (inp0 && this.shadowRoot.activeElement === inp0) return;   // don't rebuild under the person's fingers
      box.innerHTML = `<div class="lab">${name}</div><input class="txt" id="i" enterkeyhint="done" autocomplete="off" autocapitalize="sentences" value="${esc(v)}">`;
      const inp = box.querySelector("#i");
      inp.addEventListener("input", () => { this._v[f.entity] = inp.value; this._dirty[f.entity] = true; this._preview(); });
      inp.addEventListener("change", () => { if (!this._c.submit) this._write(f); });
      inp.addEventListener("keydown", e => { if (e.key === "Enter") inp.blur(); });
      return;
    }
    if (k === "date" || k === "datetime") return this._renderWhen(box, f, k, v, name);
    if (k === "time") return this._renderTime(box, f, String(v).slice(0, 5), name, false);
    if (k === "select" || k === "where") {
      const opts = k === "where" ? ["Pantry", "Fridge", "Freezer"] : (a.options || []);
      box.innerHTML = `<div class="lab">${name}</div><div class="chips">${opts.map(o => `<div class="chip ${o === v ? "on" : ""}" data-o="${esc(o)}">${esc(o)}</div>`).join("")}</div>`;
      box.querySelectorAll(".chip").forEach(ch => ch.addEventListener("click", () => this._set(f, ch.dataset.o)));
      return;
    }
    const inp0 = box.querySelector("#i"); if (inp0 && this.shadowRoot.activeElement === inp0) return;
    const step = Number(a.step) || 1, min = a.min != null ? Number(a.min) : 0, max = a.max != null ? Number(a.max) : 1e9;
    const hours = /hour|long/.test((f.name || "").toLowerCase());
    const quick = k === "money" ? [5, 10, 20, 50, 100] : (hours ? [0, 0.5, 1, 2, 3] : (k === "count" ? [1, 2, 3, 5] : []));
    const shown = v === "" ? "" : String(+Number(v).toFixed(2));
    box.innerHTML = `<div class="lab">${name}</div><div class="num"><div class="step" id="m">−</div>
      <input class="txt" id="i" inputmode="decimal" enterkeyhint="done" value="${esc(shown)}" placeholder="${k === "money" ? "$0" : "0"}">
      <div class="step" id="p">+</div></div>
      ${quick.length ? `<div class="chips" style="margin-top:8px">${quick.map(q => `<div class="chip" data-q="${q}">${k === "money" ? "+$" + q : (hours ? (q === 0 ? "All day" : q + " h") : String(q))}</div>`).join("")}</div>` : ""}`;
    const inp = box.querySelector("#i"), clamp = x => Math.min(max, Math.max(min, Math.round(x / step) * step));
    const put = x => this._set(f, String(+clamp(x).toFixed(2)));
    box.querySelector("#m").addEventListener("click", () => put((Number(this._cur(f)) || 0) - step));
    box.querySelector("#p").addEventListener("click", () => put((Number(this._cur(f)) || 0) + step));
    inp.addEventListener("input", () => { this._v[f.entity] = String(inp.value).replace(/[^0-9.\-]/g, ""); this._dirty[f.entity] = true; this._preview(); });
    inp.addEventListener("change", () => put(parseFloat(String(inp.value).replace(/[^0-9.\-]/g, "")) || 0));
    inp.addEventListener("keydown", e => { if (e.key === "Enter") inp.blur(); });
    box.querySelectorAll(".chip").forEach(ch => ch.addEventListener("click", () => {
      const q = Number(ch.dataset.q); put(k === "money" ? (Number(this._cur(f)) || 0) + q : q); }));
  }
  _renderWhen(box, f, k, v, name) {
    const today = new Date(); today.setHours(0, 0, 0, 0);
    let cur = null; v = String(v || "");
    if (/^\d{4}-\d{2}-\d{2}/.test(v)) cur = new Date(v.slice(0, 10) + "T00:00");
    else if (/^\d{1,2}\/\d{1,2}\/\d{4}$/.test(v)) { const [d, m, y] = v.split("/"); cur = new Date(+y, +m - 1, +d); }
    const tm = k === "datetime" && v.length >= 16 ? v.slice(11, 16) : "";
    const days = []; for (let n = -1; n < 28; n++) days.push(new Date(today.getTime() + n * 864e5));
    const sel = cur ? isoD(cur) : "";
    const prev = box.querySelector("#s"); const keep = prev ? prev.scrollLeft : null;
    box.innerHTML = `<div class="lab">${name}${cur ? ` · <span style="color:${GC.info}">${cur.toLocaleDateString("en-AU", { weekday: "long", day: "numeric", month: "short" })}${tm ? " " + tm : ""}</span>` : ""}</div>
      <div class="strip" id="s">${days.map(d => `<div class="day ${isoD(d) === sel ? "on" : ""}" data-d="${isoD(d)}"><b>${d.getDate()}</b><span>${dayLabel(d, today)}</span></div>`).join("")}
      <div class="day" id="pick" style="flex-basis:70px"><b>📅</b><span>Pick…</span></div></div>
      <input type="date" class="native" id="nd" value="${sel}">
      ${f.entity.startsWith("input_text.") ? `<div class="chips" style="margin-top:6px"><div class="chip ghost" id="nodate">No date</div></div>` : ""}
      ${k === "datetime" ? `<div id="t" style="margin-top:10px"></div>` : ""}`;
    const write = d => {
      if (k === "datetime") this._set(f, `${isoD(d)} ${tm || "09:00"}`);
      else if (f.entity.startsWith("input_text.")) this._set(f, dmy(d)); else this._set(f, isoD(d));
    };
    box.querySelectorAll(".day[data-d]").forEach(el => el.addEventListener("click", () => write(new Date(el.dataset.d + "T00:00"))));
    const nd = box.querySelector("#nd");
    box.querySelector("#pick").addEventListener("click", () => { try { nd.showPicker(); } catch (e) { nd.click(); } });
    nd.addEventListener("change", () => nd.value && write(new Date(nd.value + "T00:00")));
    const nod = box.querySelector("#nodate"); if (nod) nod.addEventListener("click", () => this._set(f, ""));
    const strip = box.querySelector("#s");
    if (keep != null) strip.scrollLeft = keep;
    else { const on = box.querySelector(".day.on"); if (on) setTimeout(() => { strip.scrollLeft = Math.max(0, on.offsetLeft - 70); }, 30); }
    if (k === "datetime") this._renderTime(box.querySelector("#t"), f, tm, "Time", true);
  }
  _renderTime(box, f, tm, name, inline) {
    const times = ["06:00", "07:00", "08:00", "09:00", "10:00", "12:00", "14:00", "15:00", "16:00", "17:00", "18:00", "19:00", "20:00"];
    const lab = t => { const [h, m] = t.split(":").map(Number); return (h % 12 || 12) + (m ? ":" + pad(m) : "") + (h < 12 ? "am" : "pm"); };
    const other = tm && !times.includes(tm);
    box.innerHTML = `${inline ? "" : `<div class="lab">${esc(name)}</div>`}<div class="chips">${times.map(t => `<div class="chip ${t === tm ? "on" : ""}" data-t="${t}">${lab(t)}</div>`).join("")}
      <div class="chip ghost ${other ? "on" : ""}" id="tp">🕑 ${other ? lab(tm) : "Other…"}</div></div><input type="time" class="native" id="nt" value="${tm}">`;
    const put = t => {
      if (this._kind(f) === "datetime") { const v = String(this._cur(f) || ""); const d = /^\d{4}-\d{2}-\d{2}/.test(v) ? v.slice(0, 10) : isoD(new Date()); this._set(f, `${d} ${t}`); }
      else this._set(f, t);
    };
    box.querySelectorAll(".chip[data-t]").forEach(el => el.addEventListener("click", () => put(el.dataset.t)));
    const nt = box.querySelector("#nt");
    box.querySelector("#tp").addEventListener("click", () => { try { nt.showPicker(); } catch (e) { nt.click(); } });
    nt.addEventListener("change", () => nt.value && put(nt.value.slice(0, 5)));
  }
  async _submit() {
    const btn = this.shadowRoot.getElementById("save"), err = this.shadowRoot.getElementById("err");
    const act = this.shadowRoot.activeElement; if (act && act.blur) act.blur();
    btn.setAttribute("busy", ""); err.textContent = "";
    try {
      for (const f of this._c.fields) if (this._dirty[f.entity]) await this._write(f);
      const s = this._c.submit;
      if (s.service) { const [d, sv] = s.service.split("."); await this._hass.callService(d, sv, s.data || {}); }
      this._dirty = {}; this._v = {};
      gkToast(this._hass, s.done || "Saved ✓");
      if (s.close !== false) gkClosePopup(this._hass);
    } catch (e) { err.textContent = "Not saved: " + (e && e.message ? e.message : e); }
    btn.removeAttribute("busy");
  }
}

/* ---------------------------------------------------------------- <glass-approve-card> */
class GlassApproveCard extends HTMLElement {
  setConfig(c) { this._c = Object.assign({ sources: ["plans", "meals", "rewards"], all: true }, c || {}); this._pending = []; this._gone = new Set();
    if (!this.shadowRoot) this.attachShadow({ mode: "open" }); }
  getCardSize() { return 4; }
  getGridOptions() { return { columns: 12, rows: "auto" }; }
  set hass(h) { this._hass = h; const sig = this._sig(); if (sig !== this._lastSig) { this._lastSig = sig; this._render(); } }
  disconnectedCallback() { this._flush(); }
  _sig() { const S = this._hass.states; return ["sensor.lifeos_reports", "sensor.lifeos_mealplan", "input_text.reward_req_aleenah", "input_text.reward_req_raniyah"]
      .map(e => (S[e] || {}).last_updated || "").join("|") + "|" + this._gone.size + "|" + (this._mode || ""); }
  _items() {
    const S = this._hass.states, out = [], src = this._c.sources;
    if (src.includes("plans")) {
      const Q = (((S["sensor.lifeos_reports"] || {}).attributes || {}).plans_queue) || [];
      for (const p of Q) { if (p.status !== "suggested" || p.tap) continue;
        const who = { nusrat: "Nusrat", family: "Family", aleenah: "Aleenah", raniyah: "Raniyah" }[p.who] || "You";
        out.push({ key: "plan:" + p.id, kind: "From your day", icon: "💡", title: p.title, sub: [p.when, who, (p.note || "").replace(/^live:\s*/, "")].filter(Boolean).join(" · "),
          yes: { s: "script.lifeos_plan", d: { id: p.id, action: "yes" } }, no: { s: "script.lifeos_plan", d: { id: p.id, action: "no" } },
          change: when => ({ s: "script.lifeos_plan", d: { id: p.id, action: "yes", when } }), yesWord: "Yes", noWord: "No" }); } }
    if (src.includes("meals")) {
      const A = ((S["sensor.lifeos_mealplan"] || {}).attributes || {}); const D = A.dinners || [];
      const dm = s => s ? new Date(s + "T00:00").toLocaleDateString("en-AU", { weekday: "short", day: "2-digit", month: "2-digit" }) : "";
      D.forEach((d, i) => { if (d.status !== "suggested") return;
        out.push({ key: "meal:" + d.id + ":" + d.cook, kind: "Dinner idea", icon: d.emoji || "🍽️", title: d.name, sub: dm(d.cook) + (d.left ? " + leftovers " + dm(d.left) : "") + " · " + d.mins + " min" + (d.kids ? " · girls: " + d.kids.name : ""),
          yes: { s: "script.meal_op", d: { op: "mp_approve", slot: i } }, no: { s: "script.meal_op", d: { op: "mp_swap", slot: i } }, yesWord: "OK", noWord: "Swap" }); });
      const L = A.lunch; if (L && L.status === "suggested")
        out.push({ key: "lunch:" + L.id, kind: "Work lunch", icon: L.emoji || "🥡", title: L.name, sub: `x${L.portions} · cook ${dm(L.cook)}`,
          yes: { s: "script.meal_op", d: { op: "mp_approve", slot: "lunch" } }, no: { s: "script.meal_op", d: { op: "mp_swap", slot: "lunch" } }, yesWord: "OK", noWord: "Swap" });
      if (A.week_of && A.daily && A.daily_status !== "approved")
        out.push({ key: "daily:" + A.week_of, kind: "Everyday meals", icon: "🎒", title: "Breakfasts, lunchboxes, snacks & Nusrat's lunches",
          sub: "OK = onto the Coles list · tap Meals to swap any day", yes: { s: "script.meal_op", d: { op: "mp_approve", slot: "daily" } }, no: null, yesWord: "OK", noWord: "Later" });
    }
    if (src.includes("rewards")) for (const kid of ["aleenah", "raniyah"]) {
      const q = String((S["input_text.reward_req_" + kid] || {}).state || "").split("|");
      if (+q[0] > 0) out.push({ key: "reward:" + kid + ":" + q[1], kind: kid[0].toUpperCase() + kid.slice(1) + " asks", icon: "🎁", title: q[1], sub: (q[2] || "?") + " tokens",
        yes: { s: "script.reward_answer", d: { kid, ok: true } }, no: { s: "script.reward_answer", d: { kid, ok: false } }, yesWord: "Give it", noWord: "Not now" });
    }
    return out.filter(x => !this._gone.has(x.key));
  }
  _render() {
    const items = this._items(), r = this.shadowRoot;
    r.innerHTML = `<style>${BASE_CSS}
      .row{position:relative;border-radius:18px;overflow:hidden;margin-top:8px;touch-action:pan-y}
      .bgy,.bgn{position:absolute;inset:0;display:flex;align-items:center;padding:0 20px;font-size:16px;font-weight:900}
      .bgy{background:${GC.ok}33;color:${GC.ok}}.bgn{background:${GC.now}33;color:${GC.now};justify-content:flex-end}
      .fg{position:relative;background:#161b26;border:1px solid rgba(255,255,255,.09);border-radius:18px;padding:12px;display:flex;gap:10px;align-items:center;transition:transform .18s}
      .ic{font-size:26px;flex:none}.tx{flex:1;min-width:0}.k{font-size:12px;font-weight:800;letter-spacing:.06em;opacity:.65;text-transform:uppercase}
      .t{font-size:15.5px;font-weight:800;line-height:1.2;white-space:normal}.s{font-size:12.5px;font-weight:700;opacity:.72;white-space:normal;margin-top:2px}
      .bt{display:flex;gap:6px;flex:none}.b{width:46px;height:46px;border-radius:23px;display:flex;align-items:center;justify-content:center;font-size:20px;font-weight:900;cursor:pointer;user-select:none}
      .by{background:${GC.ok}26;color:${GC.ok}}.bn{background:${GC.now}22;color:${GC.now}}.bc{background:${GC.info}22;color:${GC.info};font-size:17px}
      .head{display:flex;justify-content:space-between;align-items:center;gap:10px}.ht{font-size:17px;font-weight:900}
      .all{min-height:44px;padding:0 16px;border-radius:22px;background:${GC.ok};color:#0d1420;font-weight:900;display:flex;align-items:center;cursor:pointer;user-select:none;flex:none}
      .undo{position:sticky;bottom:8px;margin-top:10px;background:#20283a;border:1px solid ${GC.info}66;border-radius:16px;padding:10px 12px;display:flex;align-items:center;gap:10px}
      .undo .u{margin-left:auto;min-height:44px;padding:0 16px;border-radius:22px;background:${GC.info};color:#0d1420;font-weight:900;display:flex;align-items:center;cursor:pointer}
      .bar{height:3px;background:${GC.info};border-radius:2px;margin-top:6px}
      .ck{width:28px;height:28px;border-radius:8px;border:2px solid ${GC.ok};display:flex;align-items:center;justify-content:center;flex:none;font-weight:900;color:#0d1420}
      .ck.on{background:${GC.ok}}
      </style><div class="wrap">
      <div class="head"><div style="min-width:0"><div class="ht">${items.length ? items.length + " waiting for a yes" : "Nothing waiting 🎉"}</div>
        <div class="hint" style="margin-top:2px">${items.length ? "Swipe right = yes · left = no · nothing is sent for 5 s" : "New ideas from Fieldy, meals and the girls show up here."}</div></div>
        ${items.length > 1 && this._c.all && this._mode !== "all" ? `<div class="all" id="all">Approve all</div>` : ""}</div>
      <div id="list">${this._mode === "all" ? this._allHtml(items) : items.map((x, i) => this._rowHtml(x, i)).join("")}</div>
      <div id="u"></div></div>`;
    if (this._mode === "all") this._wireAll(items);
    else { const a = r.getElementById("all"); if (a) a.addEventListener("click", () => { this._mode = "all"; this._ticks = new Set(items.map(x => x.key)); this._lastSig = null; this._render(); });
      items.forEach((x, i) => this._wireRow(x, r.getElementById("r" + i))); }
    this._renderUndo();
  }
  _rowHtml(x, i) {
    return `<div class="row" id="r${i}"><div class="bgy">✓ ${esc(x.yesWord)}</div><div class="bgn">${esc(x.noWord)} ✕</div>
      <div class="fg"><div class="ic">${esc(x.icon)}</div><div class="tx"><div class="k">${esc(x.kind)}</div><div class="t">${esc(x.title)}</div><div class="s">${esc(x.sub)}</div></div>
      <div class="bt">${x.change ? `<div class="b bc" data-a="c">🕑</div>` : ""}<div class="b bn" data-a="n">✕</div><div class="b by" data-a="y">✓</div></div></div>
      <input type="datetime-local" class="native" data-a="dt"></div>`;
  }
  _wireRow(x, row) {
    const fg = row.querySelector(".fg"); let x0 = null, y0 = 0, dx = 0, w = 1, horiz = false;
    fg.addEventListener("pointerdown", e => { if (e.target.closest(".b")) return; x0 = e.clientX; y0 = e.clientY; dx = 0; horiz = false; w = row.offsetWidth; fg.style.transition = "none"; });
    fg.addEventListener("pointermove", e => { if (x0 == null) return; dx = e.clientX - x0;
      if (!horiz && Math.abs(dx) > 12 && Math.abs(dx) > Math.abs(e.clientY - y0)) horiz = true;
      if (horiz) fg.style.transform = `translateX(${dx}px)`; });
    const end = () => { if (x0 == null) return; fg.style.transition = ""; const frac = horiz ? dx / w : 0; x0 = null;
      if (frac > 0.33) { fg.style.transform = "translateX(110%)"; setTimeout(() => this._queue(x, "yes"), 150); }
      else if (frac < -0.33) { fg.style.transform = "translateX(-110%)"; setTimeout(() => this._queue(x, "no"), 150); }
      else fg.style.transform = ""; };
    fg.addEventListener("pointerup", end); fg.addEventListener("pointercancel", end);
    row.querySelector('[data-a="y"]').addEventListener("click", () => this._queue(x, "yes"));
    row.querySelector('[data-a="n"]').addEventListener("click", () => this._queue(x, "no"));
    const c = row.querySelector('[data-a="c"]');
    if (c) { const dt = row.querySelector('[data-a="dt"]');
      c.addEventListener("click", () => { try { dt.showPicker(); } catch (e) { dt.click(); } });
      dt.addEventListener("change", () => { if (!dt.value) return; this._queue(x, "change", dt.value.replace("T", " ").slice(0, 16)); }); }
  }
  _allHtml(items) {
    return `<div class="hint" style="margin:6px 0">Untick anything you don't want, then tap Approve.</div>` +
      items.map(x => `<div class="fg" style="margin-top:8px;cursor:pointer" data-k="${esc(x.key)}"><div class="ck ${this._ticks.has(x.key) ? "on" : ""}">${this._ticks.has(x.key) ? "✓" : ""}</div>
        <div class="ic">${esc(x.icon)}</div><div class="tx"><div class="k">${esc(x.kind)}</div><div class="t">${esc(x.title)}</div><div class="s">${esc(x.sub)}</div></div></div>`).join("") +
      `<div style="display:flex;gap:8px;margin-top:12px"><button class="save" id="go" style="flex:2">Approve ${this._ticks.size}</button>
       <button class="save" id="cx" style="flex:1;background:rgba(255,255,255,.1);color:#fff">Cancel</button></div>`;
  }
  _wireAll(items) {
    const r = this.shadowRoot;
    r.querySelectorAll("[data-k]").forEach(el => el.addEventListener("click", () => { const k = el.dataset.k; this._ticks.has(k) ? this._ticks.delete(k) : this._ticks.add(k); this._lastSig = null; this._render(); }));
    r.getElementById("cx").addEventListener("click", () => { this._mode = null; this._lastSig = null; this._render(); });
    r.getElementById("go").addEventListener("click", () => { const pick = items.filter(x => this._ticks.has(x.key)); this._mode = null;
      if (pick.length) this._queueMany(pick.map(x => [x, "yes"])); else { this._lastSig = null; this._render(); } });
  }
  _queue(x, how, when) { this._queueMany([[x, how, when]]); }
  _queueMany(list) {
    const job = { list, t: Date.now() };
    for (const [x] of list) this._gone.add(x.key);
    job.timer = setTimeout(() => this._commit(job), 5000);
    this._pending.push(job); this._lastSig = null; this._render();
  }
  _renderUndo() {
    const u = this.shadowRoot.getElementById("u"); if (!u) return;
    const job = this._pending[this._pending.length - 1]; if (!job) { u.innerHTML = ""; return; }
    const [x, how, when] = job.list[0]; const n = this._pending.reduce((a, j) => a + j.list.length, 0);
    const word = job.list.length > 1 ? `${job.list.length} approved` : (how === "no" ? `${x.noWord}: ${x.title}` : `${how === "change" ? "Yes at " + when.slice(11) : x.yesWord}: ${x.title}`);
    u.innerHTML = `<div class="undo"><div style="min-width:0;flex:1"><div style="font-size:14px;font-weight:800;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">${esc(word)}${n > job.list.length ? ` (+${n - job.list.length} more)` : ""}</div>
      <div class="bar" id="bar" style="width:100%"></div></div><div class="u" id="undo">Undo</div></div>`;
    const bar = u.querySelector("#bar"); const left = Math.max(0, 5000 - (Date.now() - job.t));
    bar.style.width = (100 * left / 5000) + "%";
    requestAnimationFrame(() => requestAnimationFrame(() => { bar.style.transition = `width ${left}ms linear`; bar.style.width = "0%"; }));
    u.querySelector("#undo").addEventListener("click", () => { clearTimeout(job.timer); this._pending = this._pending.filter(j => j !== job);
      for (const [y] of job.list) this._gone.delete(y.key); this._lastSig = null; this._render(); });
  }
  async _commit(job) {
    this._pending = this._pending.filter(j => j !== job);
    for (const [x, how, when] of job.list) {
      const a = how === "yes" ? x.yes : how === "no" ? x.no : x.change(when);
      if (!a) continue;   // "Later": just hides it until the page reloads
      try { const [d, s] = a.s.split("."); await this._hass.callService(d, s, a.d); }
      catch (e) { this._gone.delete(x.key); gkToast(this._hass, "Not saved: " + x.title); }
    }
    setTimeout(() => { this._lastSig = null; this._render(); }, 50);
  }
  _flush() { for (const j of this._pending.splice(0)) { clearTimeout(j.timer); this._commit(j); } }
}

/* ---------------------------------------------------------------- <glass-family-meals-card>  (18/10 Raef: a plan for the parents
 * and one for the girls, linked to shopping + bag packing). Data: sensor.lifeos_mealplan attrs daily / daily_status / today_menu /
 * tomorrow_menu. Tap any item = swap that one day (script.meal_op mp_dswap). "OK" = everyday meals onto the Coles list.
 * config: { who: "kids" | "parents" | "both" (tabs), today_only: false } */
class GlassFamilyMealsCard extends HTMLElement {
  setConfig(c) { this._c = Object.assign({ who: "both", today_only: false }, c || {}); this._tab = this._c.who === "parents" ? "parents" : "kids";
    if (!this.shadowRoot) this.attachShadow({ mode: "open" }); }
  getCardSize() { return 6; }
  getGridOptions() { return { columns: 12, rows: "auto" }; }
  set hass(h) { this._hass = h; const st = h.states["sensor.lifeos_mealplan"]; const sig = (st && st.last_updated) + "|" + this._tab + "|" + (this._busy || "");
    if (sig !== this._sig) { this._sig = sig; this._render(); } }
  _op(data, msg) { this._busy = JSON.stringify(data); this._sig = null; this._render();
    this._hass.callService("script", "meal_op", data).then(() => gkToast(this._hass, msg)).catch(e => gkToast(this._hass, "Not saved: " + (e.message || e)))
      .finally(() => { setTimeout(() => { this._busy = null; this._sig = null; this._render(); }, 1500); }); }
  _render() {
    const st = this._hass.states["sensor.lifeos_mealplan"]; const A = (st && st.attributes) || {}; const D = A.daily || {};
    const r = this.shadowRoot, tab = this._tab, ok = A.daily_status === "approved";
    const today = new Date(); const tIso = isoD(today);
    const dm = s => { const d = new Date(s + "T00:00"); return d.toLocaleDateString("en-AU", { weekday: "short" }) + " " + d.getDate(); };
    const SL = tab === "kids" ? [["kids.breakfast", "🥣 Breakfast"], ["kids.lunchbox", "🎒 Lunchbox"], ["kids.snack", "🍎 After school"]]
                              : [["parents.breakfast", "🍳 Breakfast"], ["parents.lunch", "🥗 Nusrat's lunch"], ["parents.snack", "🥚 Snack"]];
    const days = []; if (A.week_of) for (let i = 0; i < 7; i++) { const d = new Date(A.week_of + "T00:00"); d.setDate(d.getDate() + i); days.push(isoD(d)); }
    const din = iso => (A.dinners || []).find(x => x.cook === iso || x.left === iso);
    const cell = (key, iso) => { const x = (D[key] || []).find(y => y.d === iso); if (!x) return `<td class="na">–</td>`;
      const busy = this._busy && this._busy.includes(key) && this._busy.includes(iso);
      return `<td><div class="it" data-k="${key}" data-d="${iso}" title="Tap to swap">${busy ? "…" : esc(x.e) + " " + esc(x.n)}</div></td>`; };
    const tm = A.tomorrow_menu || {}, td = A.today_menu || {};
    const pack = (m, label) => (m.pack || []).filter(p => this._c.who !== "kids" || p.who === "girls").length ? `<div class="pk"><div class="lab">${label}</div>${m.pack.filter(p => this._c.who !== "kids" || p.who === "girls").map(p => `<div class="pr"><b>${p.who === "girls" ? "🎒 Girls' bags" : "👜 Nusrat"}</b> ${p.items.map(esc).join(" + ")}<div class="hint">${esc(p.extra || "")}</div></div>`).join("")}</div>` : "";
    r.innerHTML = `<style>${BASE_CSS}
      .tabs{display:flex;gap:8px}.tabs .chip{flex:1}
      table{width:100%;border-collapse:collapse;table-layout:fixed}th{font-size:12px;font-weight:800;opacity:.7;text-align:left;padding:4px}
      td{padding:3px;vertical-align:top;font-size:12.5px;font-weight:700}td.dy{width:54px;font-weight:900;opacity:.85}td.na{opacity:.35;text-align:center}
      tr.now td{background:${GC.info}14}
      .it{min-height:44px;box-sizing:border-box;padding:6px 8px;border-radius:12px;background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.09);cursor:pointer;line-height:1.25;white-space:normal;overflow-wrap:anywhere}
      .dn{font-size:12px;opacity:.75;padding:0 4px 6px;white-space:normal}
      .pk{margin-top:10px}.pr{padding:8px 10px;border-radius:12px;background:${GC.soon}14;margin-top:6px;font-size:13.5px;font-weight:700;white-space:normal}
      .row2{display:flex;gap:8px;margin-top:10px}.row2 .save{flex:1}.ghost{background:rgba(255,255,255,.1)!important;color:#fff!important}
      </style><div class="wrap">
      ${this._c.who === "both" ? `<div class="tabs"><div class="chip ${tab === "kids" ? "on" : ""}" data-t="kids">👧 Aleenah & Raniyah</div><div class="chip ${tab === "parents" ? "on" : ""}" data-t="parents">💑 Raef & Nusrat</div></div>` : ""}
      ${!A.week_of ? `<div class="intro">No meal plan yet - the ideas arrive on Thursday evening.</div>` : this._c.today_only ? `<div class="lab">🍽️ My food today</div>${[["🥣", td.kids_breakfast], ["🎒", td.lunchbox], ["🍎", td.kids_snack], ["🌙", td.kids_dinner]]
        .filter(x => x[1]).map(x => `<div class="pr" style="background:rgba(255,255,255,.06)">${x[0]} ${esc(x[1])}</div>`).join("") || `<div class="hint">Nothing planned today.</div>`}` : `
      <div class="hint">${ok ? "✓ On the Coles list" : "Ideas - tap any one to swap it, then OK"} · halal · lactose-free · gluten-free${tab === "kids" ? " · nut-free" : " · low carb"}</div>
      <table><tr><th style="width:54px"></th>${SL.map(s => `<th>${s[1]}</th>`).join("")}</tr>
      ${days.map(iso => { const d = din(iso); const k = d && d.kids;
        const dl = tab === "kids" ? (k ? `🍽️ ${esc(k.name)}${d.left === iso && k.nights === 2 ? " (leftovers)" : ""}` : "") : (d ? `🍽️ ${esc(d.name)}${d.left === iso ? " (leftovers)" : ""}` : "");
        return `<tr class="${iso === tIso ? "now" : ""}"><td class="dy">${dm(iso)}</td>${SL.map(s => cell(s[0], iso)).join("")}</tr>${dl ? `<tr><td></td><td colspan="3" class="dn">${dl}</td></tr>` : ""}`; }).join("")}
      </table>
      <div class="row2">${ok ? `<button class="save ghost" id="un">Undo OK</button>` : `<button class="save" id="ok">OK everyday meals</button>`}<button class="save ghost" id="nw">New ${tab === "kids" ? "lunchboxes" : "lunches"}</button></div>`}
      ${tab === "kids" || this._c.who === "both" ? pack(td, "Today") + pack(tm, "Pack tonight for tomorrow") : ""}
    </div>`;
    r.querySelectorAll("[data-t]").forEach(el => el.addEventListener("click", () => { this._tab = el.dataset.t; this._sig = null; this._render(); }));
    r.querySelectorAll(".it").forEach(el => el.addEventListener("click", () => this._op({ op: "mp_dswap", slot: el.dataset.k, id: el.dataset.d }, "Swapped ✓")));
    const okb = r.getElementById("ok"); if (okb) okb.addEventListener("click", () => this._op({ op: "mp_approve", slot: "daily" }, "OK ✓ - on the Coles list"));
    const un = r.getElementById("un"); if (un) un.addEventListener("click", () => this._op({ op: "mp_unapprove", slot: "daily" }, "Undone (list items stay)"));
    const nw = r.getElementById("nw"); if (nw) nw.addEventListener("click", () => this._op({ op: "mp_dswap", slot: tab === "kids" ? "kids.lunchbox" : "parents.lunch", id: "all" }, "New ideas ✓"));
  }
}

/* ---------------------------------------------------------------- <glass-weather-card>  (18/10 Raef: link the forecast to what
 * to do - girls' clothes, aircon / heater, windows, washing). Data: sensor.lifeos_weather (lifeos_plan_weather.py advice()).
 * config: { mode: "full" | "compact" | "kids", nav: "/home-glass/weather" } */
const WX_ICON = { sunny: "☀️", "clear-night": "🌙", partlycloudy: "⛅", cloudy: "☁️", rainy: "🌧️", pouring: "🌧️", "lightning-rainy": "⛈️",
  lightning: "⛈️", fog: "🌫️", windy: "💨", "windy-variant": "💨", snowy: "❄️", hail: "🌨️", exceptional: "⚠️" };
class GlassWeatherCard extends HTMLElement {
  setConfig(c) { this._c = Object.assign({ mode: "compact", nav: "/home-glass/weather" }, c || {}); if (!this.shadowRoot) this.attachShadow({ mode: "open" }); }
  getCardSize() { return this._c.mode === "full" ? 6 : 2; }
  getGridOptions() { return { columns: 12, rows: "auto" }; }
  set hass(h) { this._hass = h; const st = h.states["sensor.lifeos_weather"]; const sig = st && st.last_updated; if (sig !== this._sig) { this._sig = sig; this._render(); } }
  _render() {
    const st = this._hass.states["sensor.lifeos_weather"]; const A = (st && st.attributes) || {}; const N = A.now || {}; const D = A.daily || [];
    const L = A.advice || [], m = this._c.mode, col = c => GC[c] || GC.info;
    const line = x => `<div class="ln"><span class="dot" style="background:${col(x.c)}"></span><ha-icon icon="${esc(x.i)}" style="--mdc-icon-size:20px;color:${col(x.c)}"></ha-icon><span>${esc(x.t)}</span></div>`;
    let body;
    if (!st) body = `<div class="hint">Weather not loaded yet.</div>`;
    else if (m === "kids") {
      const k = L.find(x => x.k === "kids"); body = k ? `<div class="lab">👕 What to wear</div>${line(k)}` : `<div class="hint">No forecast yet.</div>`;
    } else {
      const today = D[0] || {};
      const top = `<div class="top"><span class="big">${WX_ICON[N.cond] || "🌡️"} ${N.temp != null ? Math.round(N.temp) + "°" : "–"}</span>
        <span class="sub">${today.hi != null ? `High ${Math.round(today.hi)}° · low ${Math.round(today.lo)}°` : ""}${today.p != null ? ` · ${today.p}% rain` : ""}${A.inside != null ? ` · inside ${A.inside}°` : ""}</span></div>`;
      const days = m === "full" ? `<div class="strip">${D.map(d => `<div class="day" style="flex-basis:64px;height:auto;padding:8px 0"><span>${esc(d.d)}</span><b style="font-size:20px">${WX_ICON[d.c] || "·"}</b>
        <span style="opacity:1;font-weight:900">${d.hi != null ? Math.round(d.hi) : "–"}°</span><span>${d.lo != null ? Math.round(d.lo) : "–"}°</span><span style="color:${GC.info}">${d.p != null ? d.p + "%" : ""}</span></div>`).join("")}</div>` : "";
      const shown = m === "full" ? L : L.filter(x => x.c !== "ok" || x.k === "kids").slice(0, 3);
      body = top + days + `<div class="ls">${shown.map(line).join("") || `<div class="hint">Nothing to do - a normal day.</div>`}</div>`
        + (m === "full" && A.kids_tomorrow ? `<div class="hint" style="margin-top:8px">Tomorrow for the girls: ${esc(A.kids_tomorrow)}</div>` : "")
        + (m === "full" ? `<div class="hint" style="margin-top:6px">${esc(A.source || "")} forecast · updated ${esc(A.updated || "")} · advice only - there are no window sensors</div>` : "");
    }
    this.shadowRoot.innerHTML = `<style>${BASE_CSS}
      .card{color:#EEF1F6;background:rgba(255,255,255,.045);border:1px solid rgba(255,255,255,.09);border-radius:20px;padding:14px;${m === "compact" ? "cursor:pointer" : ""}}
      .top{display:flex;align-items:baseline;gap:10px;flex-wrap:wrap}.big{font-size:28px;font-weight:900}.sub{font-size:13px;font-weight:700;opacity:.75}
      .ls{display:flex;flex-direction:column;gap:6px;margin-top:10px}.ln{display:flex;gap:8px;align-items:flex-start;font-size:14px;font-weight:700;line-height:1.35;white-space:normal}
      .dot{width:8px;height:8px;border-radius:4px;flex:none;margin-top:7px}.strip{margin-top:10px}.day span{font-size:12px}
      </style><div class="card" id="c">${body}</div>`;
    if (m === "compact") this.shadowRoot.getElementById("c").addEventListener("click", () => {
      history.pushState(null, "", this._c.nav); window.dispatchEvent(new CustomEvent("location-changed", { detail: { replace: false } })); });
  }
}
customElements.get("glass-weather-card") || customElements.define("glass-weather-card", GlassWeatherCard);

customElements.get("glass-family-meals-card") || customElements.define("glass-family-meals-card", GlassFamilyMealsCard);
customElements.get("glass-form-card") || customElements.define("glass-form-card", GlassFormCard);
customElements.get("glass-approve-card") || customElements.define("glass-approve-card", GlassApproveCard);
window.customCards = window.customCards || [];
window.customCards.push({ type: "glass-form-card", name: "Glass form", description: "Home Glass smooth entry" },
                        { type: "glass-approve-card", name: "Glass approvals", description: "Swipe to approve with Undo" });
window.glassParseSay = parseSay;
console.info(`%c glass-kit ${GK_VER} `, "background:#5EE6C8;color:#0d1420;font-weight:700;border-radius:4px");
