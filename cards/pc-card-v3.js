/**
 * POWER COMMANDER — Gemini pixel-exact dashboard
 * 5 views: Overview, Living Area, Kitchen, Bedroom, Deck
 * Self-contained: inline CSS, inline SVG, base64 font.
 */
const PC_BASE = "/local/pc-v3";

/* Font */
const FONT_CSS_ID = "pc-font-css";
function ensureFont() {
  if (document.getElementById(FONT_CSS_ID)) return;
  const st = document.createElement("style");
  st.id = FONT_CSS_ID;
  st.textContent = `@font-face{font-family:'Press Start 2P';src:url('${PC_BASE}/press-start-2p.woff2') format('woff2');font-display:swap;}`;
  document.head.appendChild(st);
}

/* Helpers */
function h(tag, attrs = {}, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === "style") el.style.cssText = v;
    else if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
    else if (v !== null && v !== undefined) el.setAttribute(k, v);
  }
  for (const kid of kids.flat()) {
    if (kid == null) continue;
    el.append(kid.nodeType ? kid : document.createTextNode(kid));
  }
  return el;
}
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

/* View registry */
const VIEWS = ["overview", "living", "kitchen", "bedroom", "deck"];
const VIEW_TITLES = {
  overview: "OVERVIEW",
  living: "LIVING AREA",
  kitchen: "MECHANICAL LAVA WORKS",
  bedroom: "CLOCK TOWER CHAMBER",
  deck: "GARGOYLEN DECK"
};

/* ---------- CSS ---------- */
const CSS = `
:host{display:block;--pcw:420px}
.pc-root{
  width:var(--pcw);max-width:100%;margin:0 auto;
  font-family:'Press Start 2P',monospace;image-rendering:pixelated;
  background:#241018;border:4px solid #4a2c34;border-radius:22px;padding:12px 10px 16px;
  box-shadow:0 10px 34px rgba(0,0,0,.55);user-select:none;
}
.pc-head{display:grid;grid-template-columns:136px 1fr 52px;gap:8px;padding:8px 8px 2px;align-items:stretch}
.pc-hudl{background:#0f1822;border:2px solid #0a1016;border-radius:5px;padding:0 6px 5px}
.pc-hudcap{background:#26374a;border:1px solid #0a1016;border-radius:3px;color:#d8e8f4;font-size:7px;text-align:center;padding:2px 0;margin:3px -2px 4px}
.pc-xp{display:flex;align-items:center;gap:4px}
.pc-xpbadge{color:#7fd8f0;font-size:7px}
.pc-xptrack{flex:1;height:8px;background:#151a20;border:1px solid #0d1014;border-radius:2px;overflow:hidden}
.pc-xpfill{height:100%;background:repeating-linear-gradient(90deg,#8be04e 0 3px,#5cb832 3px 6px)}
.pc-xpnum{color:#fff;font-size:7px}
.pc-huddate{color:#c9d4e0;font-size:6.5px;margin-top:3px}
.pc-hudclock{color:#fff;font-size:11px;margin-top:2px}
.pc-hudtz{color:#8a9aac;font-size:6.5px;margin-left:5px}
.pc-hudmid{display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;min-width:0}
.pc-title{color:#3ec6e0;font-size:12px;text-shadow:2px 2px 0 #062a34;letter-spacing:1px}
.pc-ver{color:#e88a4a;font-size:7px;text-align:right;margin-right:8px}
.pc-sub{color:#f2e8d8;font-size:9px;text-shadow:1.5px 1.5px 0 #1a1410}
.pc-knight{width:42px;height:42px;background:#22374a;border:2px solid #0a1016;border-radius:6px;padding:2px}
.pc-summ{text-align:right;font-size:7px;color:#c9d4e0;line-height:1.6}
.pc-summ b{color:#e8b84a}
.pc-icons{display:flex;gap:4px;margin-top:7px;padding:0 10px 7px}
.pc-ic{width:21px;height:21px;background:#101a26;border:2px solid #0a1016;border-radius:4px;padding:2px;box-shadow:inset 0 1px 0 rgba(255,255,255,.12)}
.pc-viewnav{display:flex;justify-content:space-between;align-items:center;padding:6px 8px}
.pc-viewnav button{font-family:inherit;font-size:8px;background:#3a4450;border:2px solid #10151c;color:#fff;padding:4px 10px;border-radius:4px;cursor:pointer}
.pc-viewtitle{font-size:10px;color:#e8b84a;text-shadow:1px 1px 0 #000}
.pc-panels{display:flex;flex-direction:column;gap:8px;padding:0 8px}
.pc-panel{background:#3a4450;border:2px solid #10151c;border-radius:7px;overflow:hidden;box-shadow:inset 0 1px 0 rgba(255,255,255,.09)}
.pc-ptitle{display:flex;align-items:center;justify-content:space-between;background:linear-gradient(180deg,#4e5a6c,#353e4c);padding:5px 8px;font-size:9px;color:#eef2f8;text-shadow:1px 1px 0 #10151c;letter-spacing:1px}
.pc-ptitle .dots{display:flex;gap:4px}
.pc-dot{width:9px;height:9px;border-radius:2px;border:1px solid #10151c}
.pc-dot.g{background:#3fae4e}.pc-dot.r{background:#c93a3a}
.pc-panelbody{padding:8px}
.pc-sensor{background:#2a333e;border:1px solid #10151c;border-radius:4px;padding:6px}
.pc-sensorlbl{font-size:7px;color:#8a9aac}
.pc-sensorval{font-size:11px;color:#fff;margin-top:2px}
.pc-sensorval.warn{color:#e8a13a}.pc-sensorval.good{color:#3fae4e}
.pc-sliderrow{display:flex;align-items:center;gap:8px;margin:6px 0}
.pc-sliderlbl{font-size:7px;color:#c9d4e0;min-width:60px}
.pc-slider{-webkit-appearance:none;flex:1;height:6px;background:#151a20;border:1px solid #0d1014;border-radius:3px}
.pc-slider::-webkit-slider-thumb{-webkit-appearance:none;width:14px;height:14px;background:#3fae4e;border:2px solid #1d5a26;border-radius:2px;cursor:pointer}
.pc-sliderval{font-size:8px;color:#e8b84a;min-width:32px;text-align:right}
.pc-colorwheel{position:relative;width:80px;height:80px;margin:0 auto}
.pc-colorwheel canvas{width:100%;height:100%;border-radius:50%;image-rendering:pixelated}
.pc-toggles{display:flex;flex-wrap:wrap;gap:4px;margin-top:6px}
.pc-toggle{font-family:inherit;font-size:7px;background:#2a333e;border:1.5px solid #10151c;color:#c9d4e0;padding:3px 8px;border-radius:3px;cursor:pointer}
.pc-toggle.on{background:#3fae4e;color:#fff;border-color:#1d5a26}
.pc-graph{background:#10151c;border:1px solid #0a1016;border-radius:4px;padding:4px;margin-top:6px}
.pc-graph canvas{width:100%;height:40px;display:block}
.pc-canvas{display:block;width:100%;height:auto}
.pc-overlay{position:absolute;inset:0;display:flex;flex-direction:column;justify-content:space-between;padding:4px 6px;pointer-events:none}
.pc-orow{display:flex;justify-content:space-between;align-items:center}
.pc-lbl{color:#14345e;font-size:9px;text-shadow:1px 1px 0 rgba(255,255,255,.4)}
.pc-gh-col{display:flex;flex-direction:column;align-items:center;gap:2px}
.pc-footer{padding:8px 8px 0}
.pc-quickacts{display:grid;grid-template-columns:1fr 1fr;gap:6px;margin-bottom:8px}
.pc-quick{font-family:inherit;font-size:8px;background:#2a333e;border:2px solid #10151c;color:#fff;padding:8px 4px;border-radius:5px;cursor:pointer;text-align:center}
.pc-stealth{width:100%;font-family:inherit;font-size:10px;background:linear-gradient(180deg,#9a5ec2,#5a3575);border:2px solid #10151c;color:#fff;padding:10px;border-radius:6px;cursor:pointer;display:flex;align-items:center;justify-content:center;gap:8px;text-shadow:1px 1px 0 rgba(0,0,0,.5);box-shadow:inset 0 2px 0 rgba(255,255,255,.3),inset 0 -3px 0 rgba(0,0,0,.3)}
.pc-stealth svg{width:18px;height:18px}
.pc-savepoint{width:100%;font-family:inherit;font-size:10px;background:linear-gradient(180deg,#4a94de,#2a5c8f);border:2px solid #10151c;color:#fff;padding:10px;border-radius:6px;cursor:pointer;display:flex;align-items:center;justify-content:center;gap:8px;text-shadow:1px 1px 0 rgba(0,0,0,.5);box-shadow:inset 0 2px 0 rgba(255,255,255,.3),inset 0 -3px 0 rgba(0,0,0,.3)}
.pc-savepoint svg{width:18px;height:18px}
.pc-rest{width:100%;font-family:inherit;font-size:10px;background:linear-gradient(180deg,#3fae4e,#2a7d35);border:2px solid #10151c;color:#fff;padding:10px;border-radius:6px;cursor:pointer;display:flex;align-items:center;justify-content:center;gap:8px;text-shadow:1px 1px 0 rgba(0,0,0,.5);box-shadow:inset 0 2px 0 rgba(255,255,255,.3),inset 0 -3px 0 rgba(0,0,0,.3)}
.pc-rest svg{width:18px;height:18px}
.pc-cnet{text-align:center;font-size:8px;color:#6a5a60;margin-top:8px;letter-spacing:2px}
.pc-savepoint{width:100%;font-family:inherit;font-size:10px;background:linear-gradient(180deg,#4a94de,#2a5c8f);border:2px solid #10151c;color:#fff;padding:10px;border-radius:6px;cursor:pointer;display:flex;align-items:center;justify-content:center;gap:8px;text-shadow:1px 1px 0 rgba(0,0,0,.5);box-shadow:inset 0 2px 0 rgba(255,255,255,.3),inset 0 -3px 0 rgba(0,0,0,.3)}
.pc-savepoint svg{width:18px;height:18px}
.pc-room-grid{display:grid;grid-template-columns:1fr 1fr;gap:8px}
.pc-room-card{background:#2a333e;border:2px solid #10151c;border-radius:6px;padding:8px}
.pc-room-title{font-size:9px;color:#e8b84a;margin-bottom:4px}
.pc-room-temp{font-size:13px;color:#fff}
.pc-room-status{font-size:8px;color:#8a9aac;margin-top:2px}
.pc-room-overlay{position:absolute;top:4px;right:6px;text-align:right}
.pc-log{background:#100d12;border:2px solid #10151c;border-radius:4px;padding:7px 9px;min-height:60px}
.pc-log-line{font-size:8px;color:#e8b84a;line-height:1.7;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.pc-maint-grid{display:grid;grid-template-columns:1fr 1fr 1fr;gap:6px}
.pc-maint-cell{background:#2a333e;border:1px solid #10151c;border-radius:4px;padding:6px;text-align:center}
.pc-maint-name{font-size:6px;color:#8a9aac;margin-bottom:2px}
.pc-maint-pct{font-size:11px;color:#fff}
@keyframes pcpulse{50%{filter:brightness(1.55)}}
`;

/* ---------- sprites ---------- */
const SPR = {
  knight: `<svg viewBox="0 0 16 16" style="width:100%;height:100%;image-rendering:pixelated"><rect x="3" y="1" width="10" height="4" fill="#9aa6b5"/><rect x="3" y="0" width="10" height="1.5" fill="#6a7686"/><rect x="4" y="5" width="8" height="5" fill="#c9a37a"/><rect x="5" y="6" width="1.6" height="1.6" fill="#20242c"/><rect x="9.4" y="6" width="1.6" height="1.6" fill="#20242c"/><rect x="3" y="10" width="10" height="5" fill="#5a6675"/><rect x="6" y="10" width="4" height="2" fill="#7a4a2e"/><rect x="1" y="2" width="2" height="4" fill="#e05545" transform="rotate(-20 2 4)"/><rect x="13" y="1" width="2" height="6" fill="#8a95a5"/></svg>`,
  gem: (c) => `<svg viewBox="0 0 8 8" style="width:100%;height:100%"><polygon points="4,0 8,3 4,8 0,3" fill="${c}" stroke="#101820" stroke-width="0.6"/></svg>`,
  heart: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><path d="M8 14 L2 8 V4 L5 2 H8 L10 4 H11 L14 4 V8 Z" fill="#e05545" stroke="#4a0f0f" stroke-width="0.8"/></svg>`,
  book: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><rect x="2" y="3" width="12" height="10" rx="1" fill="#3a7fbf"/><rect x="4" y="5" width="8" height="1.6" fill="#e8e4d8"/></svg>`,
  star: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><polygon points="8,1 10,6 15,6 11,9.5 12.5,14.5 8,11.5 3.5,14.5 5,9.5 1,6 6,6" fill="#f0c040" stroke="#7a5a10" stroke-width="0.7"/></svg>`,
  power: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><rect x="7" y="1" width="2" height="7" fill="#e8e4d8"/><path d="M4 4a5.5 5.5 0 1 0 8 0" fill="none" stroke="#e8e4d8" stroke-width="2"/></svg>`,
  gear: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><circle cx="8" cy="8" r="4" fill="#c9c5b8"/><circle cx="8" cy="8" r="1.8" fill="#39424e"/><g fill="#a8a499"><rect x="7" y="1" width="2" height="2.5"/><rect x="7" y="12.5" width="2" height="2.5"/><rect x="1" y="7" width="2.5" height="2"/><rect x="12.5" y="7" width="2.5" height="2"/></g></svg>`,
  wrench: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><path d="M3 13 L10 6 a3 3 0 1 1 3 -3 l-2.5 1 -1 2.5 z" fill="#a8a499" stroke="#5a5e52" stroke-width="0.8"/></svg>`,
  ghost: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><path d="M8 1a5 5 0 0 1 5 5v7l-2-1.6L9 13l-1-1.4L7 13l-2-1.6L3 13V6a5 5 0 0 1 5-5z" fill="#c9a0e0"/><circle cx="6" cy="6.5" r="1" fill="#2a1a3a"/><circle cx="10" cy="6.5" r="1" fill="#2a1a3a"/></svg>`,
  mushroom: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><rect x="3" y="2" width="10" height="12" rx="2" fill="#e8e4d8"/><rect x="5" y="4" width="6" height="3" fill="#c93a3a"/><circle cx="8" cy="9" r="2" fill="#f0c040"/></svg>`,
  boombox: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><rect x="1" y="5" width="14" height="8" rx="1" fill="#8a5a2e"/><rect x="2" y="6" width="12" height="3" fill="#f0c040"/><circle cx="4.5" cy="11" r="1.6" fill="#2a1a10"/><circle cx="11.5" cy="11" r="1.6" fill="#2a1a10"/><rect x="6.5" y="1" width="3" height="4" fill="#6a4422"/></svg>`,
  building: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><rect x="3" y="2" width="10" height="12" fill="#8fb8e0"/><g fill="#2a5c8f"><rect x="5" y="4" width="2" height="2"/><rect x="9" y="4" width="2" height="2"/><rect x="5" y="8" width="2" height="2"/><rect x="9" y="8" width="2" height="2"/></g><rect x="7" y="11" width="2" height="3" fill="#2a5c8f"/></svg>`,
  moon: `<svg viewBox="0 0 16 16" style="width:100%;height:100%"><path d="M11 2a6.5 6.5 0 1 0 3 9 5.5 5.5 0 0 1-3-9z" fill="#e8e4d8"/><polygon points="4,3 5,5 7,5 5.5,6.2 6,8 4,6.8 2,8 2.5,6.2 1,5 3,5" fill="#f0c040"/></svg>`,
  // Room scenes
  sceneLivingRoom: `<svg viewBox="0 0 200 64" preserveAspectRatio="none"><rect width="200" height="64" fill="#3a3038"/><rect x="2" y="2" width="60" height="40" fill="#7fc0ea"/><g fill="#fff"><rect x="6" y="6" width="16" height="4" rx="2"/><rect x="30" y="10" width="20" height="4" rx="2"/></g><g><rect x="20" y="14" width="20" height="24" fill="#c9c5b8"/><rect x="16" y="10" width="4" height="28" fill="#8a95a5"/><rect x="40" y="10" width="4" height="28" fill="#8a95a5"/><rect x="24" y="20" width="12" height="8" fill="#3a7aae"/><rect x="28" y="30" width="4" height="8" fill="#5a3a22"/></g><rect x="0" y="42" width="200" height="22" fill="#5a3a22"/><rect x="0" y="40" width="200" height="3" fill="#3a2414"/><g><rect x="70" y="28" width="50" height="12" rx="2" fill="#e87f2e"/><rect x="70" y="22" width="50" height="8" rx="2" fill="#f09a4a"/><rect x="66" y="24" width="6" height="16" rx="2" fill="#b35c1e"/><rect x="120" y="24" width="6" height="16" rx="2" fill="#b35c1e"/><rect x="74" y="30" width="20" height="4" rx="1" fill="#e8e4d8"/><rect x="96" y="30" width="20" height="4" rx="1" fill="#dcdcd4"/></g><rect x="126" y="30" width="16" height="10" fill="#5a3a22"/><rect x="124" y="28" width="20" height="3" fill="#6a4a2e"/><rect x="128" y="22" width="10" height="6" fill="#4a5563"/><rect x="130" y="23" width="6" height="3" fill="#3ec6e0"/><g><rect x="150" y="10" width="36" height="26" rx="2" fill="#20242c"/><rect x="153" y="13" width="30" height="20" fill="#3a3038"/><polygon points="168,16 163,24 173,24" fill="#f0c040"/><polygon points="163,24 158,32 168,32" fill="#f0c040"/><polygon points="173,24 168,32 178,32" fill="#f0c040"/></g><circle cx="68" cy="14" r="6" fill="#e8e4d8" stroke="#20242c" stroke-width="1.5"/><line x1="68" y1="14" x2="68" y2="10" stroke="#20242c" stroke-width="1.5"/><line x1="68" y1="14" x2="72" y2="14" stroke="#20242c" stroke-width="1"/><rect x="74" y="34" width="42" height="6" fill="#7a4a9e"/></svg>`,
  sceneKitchen: `<svg viewBox="0 0 200 64" preserveAspectRatio="none"><rect width="200" height="64" fill="#4a2a18"/><g fill="#5a3a22"><rect x="0" y="0" width="200" height="12"/><rect x="0" y="52" width="200" height="12"/></g><g fill="#3a2414"><rect x="14" y="12" width="8" height="40"/><rect x="178" y="12" width="8" height="40"/></g><text x="104" y="20" text-anchor="middle" font-family="'Press Start 2P',monospace" font-size="8" fill="#e8a13a" stroke="#3a1c08" stroke-width="0.4">MECHANICAL LAVA WORKS</text><g><rect x="18" y="24" width="44" height="32" rx="2" fill="#6a4028" stroke="#241206" stroke-width="2"/><rect x="28" y="32" width="24" height="18" rx="9" fill="#180c06"/><polygon points="40,47 35,38 40,30 45,38" fill="#e8642e"/><polygon points="40,46 37,40 40,34 43,40" fill="#f0a03a"/><polygon points="40,45 39,42 40,38 41,42" fill="#f8d878"/><rect x="14" y="20" width="52" height="5" fill="#7a4a2e"/></g><g><rect x="120" y="28" width="18" height="24" fill="#4a5563"/><rect x="122" y="30" width="14" height="7" fill="#20242c"/><rect x="124" y="40" width="10" height="3" fill="#8a95a5"/></g><g><rect x="146" y="30" width="20" height="22" fill="#4a5563"/><rect x="148" y="32" width="16" height="9" fill="#20242c"/><rect x="151" y="26" width="10" height="5" fill="#6a7482"/><rect x="153" y="22" width="6" height="4" fill="#8a95a5"/></g></svg>`,
  sceneBedroom: `<svg viewBox="0 0 200 64" preserveAspectRatio="none"><rect width="200" height="64" fill="#16323e"/><rect width="200" height="10" fill="#0f2833"/><g><path d="M12 54 q-4 -9 2 -15 M19 54 q3 -11 -2 -17 M26 54 q-5 -9 -1 -15" stroke="#e86a5a" stroke-width="3.5" fill="none" stroke-linecap="round"/></g><g><circle cx="48" cy="40" r="13" fill="#3a6a7e" stroke="#0f2833" stroke-width="2"/><rect x="43" y="22" width="10" height="10" fill="#5a8a9e"/><circle cx="48" cy="40" r="5" fill="#8fd8e8" opacity=".65"/></g><g><rect x="66" y="16" width="28" height="36" fill="#5a4a2e" stroke="#2a1c10" stroke-width="2"/><line x1="80" y1="16" x2="80" y2="52" stroke="#2a1c10" stroke-width="2"/><circle cx="75" cy="34" r="1.6" fill="#f0c040"/><circle cx="85" cy="34" r="1.6" fill="#f0c040"/></g><g><rect x="102" y="38" width="46" height="12" rx="2" fill="#2a5a7e"/><rect x="102" y="31" width="15" height="9" rx="2" fill="#e8e4d8"/><rect x="117" y="29" width="31" height="10" rx="2" fill="#3a7aae"/><rect x="100" y="50" width="6" height="6" fill="#20242c"/><rect x="144" y="50" width="6" height="6" fill="#20242c"/></g><g><circle cx="166" cy="34" r="12" fill="#39424e" stroke="#10151c" stroke-width="2"/><g fill="#8a95a5"><ellipse cx="166" cy="26" rx="3" ry="6"/><ellipse cx="166" cy="42" rx="3" ry="6"/><ellipse cx="158" cy="34" rx="6" ry="3"/><ellipse cx="174" cy="34" rx="6" ry="3"/></g><circle cx="166" cy="34" r="3" fill="#f0c040"/></g><g fill="#8fd8e8" opacity=".5"><circle cx="60" cy="12" r="3"/><circle cx="96" cy="9" r="2"/><circle cx="132" cy="11" r="2.5"/><circle cx="152" cy="7" r="2"/><circle cx="112" cy="14" r="1.6"/></g></svg>`,
  sceneDeck: `<svg viewBox="0 0 200 64" preserveAspectRatio="none"><rect width="200" height="64" fill="#152418"/><rect y="42" width="200" height="22" fill="#1e3a24"/><path d="M2 12 Q 36 22 70 13 T 134 13 T 198 16" stroke="#3a2a18" stroke-width="2" fill="none"/><g><circle cx="16" cy="17" r="2.6" fill="#f0c040"/><circle cx="34" cy="19" r="2.6" fill="#e8642e"/><circle cx="52" cy="17" r="2.6" fill="#8be04e"/><circle cx="70" cy="19" r="2.6" fill="#f0c040"/><circle cx="88" cy="17" r="2.6" fill="#e8642e"/><circle cx="106" cy="19" r="2.6" fill="#8be04e"/><circle cx="124" cy="17" r="2.6" fill="#f0c040"/><circle cx="142" cy="19" r="2.6" fill="#e8642e"/><circle cx="160" cy="17" r="2.6" fill="#8be04e"/><circle cx="182" cy="18" r="2.6" fill="#f0c040"/></g><text x="66" y="30" text-anchor="middle" font-family="'Press Start 2P',monospace" font-size="10" fill="#8be04e" stroke="#0f2412" stroke-width="0.5">MYSTICAL JUNGLE</text><g><rect x="8" y="32" width="8" height="12" fill="#5a3a22"/><ellipse cx="12" cy="27" rx="10" ry="8" fill="#2d5a38"/><ellipse cx="5" cy="32" rx="6" ry="4.5" fill="#3a7a48"/><rect x="26" y="34" width="7" height="10" fill="#5a3a22"/><ellipse cx="29" cy="29" rx="8" ry="6.5" fill="#2d5a38"/></g><g><rect x="42" y="36" width="7" height="9" fill="#5a3a22"/><ellipse cx="45" cy="31" rx="7" ry="6" fill="#3a7a48"/></g><g><rect x="150" y="34" width="28" height="11" fill="#6a7482"/><rect x="154" y="28" width="20" height="6" fill="#8a95a5"/><path d="M168 28 q-4 -9 -9 -7 M168 28 q4 -9 9 -7" stroke="#8fd8e8" stroke-width="2.2" fill="none"/><circle cx="168" cy="19" r="2.2" fill="#8fd8e8"/></g></svg>`,
  sceneForceField: `<svg viewBox="0 0 96 52" preserveAspectRatio="none"><rect width="96" height="52" fill="#20262e"/><g stroke="#2d3844" stroke-width="1.4"><line x1="9" y1="4" x2="9" y2="48"/><line x1="21" y1="4" x2="21" y2="48"/><line x1="33" y1="4" x2="33" y2="48"/><line x1="45" y1="4" x2="45" y2="48"/></g><path d="M62 5 L85 12 V26 Q85 40 68 47 Q51 40 51 26 V12 Z" fill="#122a3e" stroke="#2ec2e8" stroke-width="2"/><circle cx="68" cy="24" r="7.5" fill="none" stroke="#2ec2e8" stroke-width="1.6"/><circle cx="68" cy="24" r="2.6" fill="#2ec2e8"/><path d="M68 11 v6 M68 31 v6 M55 24 h7 M74 24 h7" stroke="#2ec2e8" stroke-width="1.6"/><text x="68" y="49" text-anchor="middle" font-family="'Press Start 2P',monospace" font-size="6" fill="#3fae4e">SECURE</text></svg>`,
};

class PowerCommanderCard extends HTMLElement {
  constructor() { super(); this.attachShadow({ mode: "open" }); this._view = 0; this._timer = null; }
  setConfig() {}
  set hass(hass) { this._hass = hass; if (!this._built) this._build(); this._render(); }
  connectedCallback() { if (!this._timer) this._timer = setInterval(() => this._clock(), 1000); }
  disconnectedCallback() { if (this._timer) { clearInterval(this._timer); this._timer = null; } }
  getCardSize() { return 14; }
  static getStubConfig() { return {}; }
  _st(id, d = "unknown") { const e = this._hass && this._hass.states[id]; return e ? e.state : d; }
  _attr(id, key, d = null) { const e = this._hass && this._hass.states[id]; return e && e.attributes ? e.attributes[key] : d; }
  _call(domain, service, payload) { if (this._hass) this._hass.callService(domain, service, payload); }
  _nextView() { this._view = (this._view + 1) % VIEWS.length; this._render(); }
  _prevView() { this._view = (this._view - 1 + VIEWS.length) % VIEWS.length; this._render(); }

  _panel(title, on) {
    const p = h("div", { class: "pc-panel" });
    p.append(h("div", { class: "pc-ptitle" }, h("span", {}, title),
      h("span", { class: "dots" }, h("span", { class: "pc-dot g" }), h("span", { class: "pc-dot " + (on ? "g" : "r") }))));
    return p;
  }
  _sensor(label, value, cls = "") {
    const d = h("div", { class: "pc-sensor" });
    d.append(h("div", { class: "pc-sensorlbl" }, label), h("div", { class: "pc-sensorval " + cls }, value));
    return d;
  }
  _brightnessSlider(entity, label) {
    const row = h("div", { class: "pc-sliderrow" });
    const slider = h("input", { type: "range", min: "0", max: "100", value: Math.round((this._attr(entity, "brightness", 0) || 0) / 2.55), class: "pc-slider" });
    slider.oninput = (e) => this._call("light", "turn_on", { entity_id: entity, brightness: Math.round(parseInt(e.target.value) * 2.55) });
    const val = h("span", { class: "pc-sliderval" }, Math.round((this._attr(entity, "brightness", 0) || 0) / 2.55) + "%");
    row.append(h("span", { class: "pc-sliderlbl" }, label), slider, val);
    return row;
  }
  _colorTempSlider(entity, label) {
    const row = h("div", { class: "pc-sliderrow" });
    const slider = h("input", { type: "range", min: "0", max: "100", value: this._attr(entity, "color_temp", 0) || 0, class: "pc-slider" });
    slider.oninput = (e) => this._call("light", "turn_on", { entity_id: entity, color_temp: parseInt(e.target.value) });
    const val = h("span", { class: "pc-sliderval" }, (this._attr(entity, "color_temp", "--") || "--") + "K");
    row.append(h("span", { class: "pc-sliderlbl" }, label), slider, val);
    return row;
  }
  _effectsToggles(entity, effects) {
    const wrap = h("div", { class: "pc-toggles" });
    effects.forEach(eff => {
      const btn = h("button", { class: "pc-toggle", onclick: () => this._call("light", "turn_on", { entity_id: entity, effect: eff.toLowerCase().replace(/ /g, "_") }) }, eff);
      wrap.appendChild(btn);
    });
    return wrap;
  }
  _colorWheel(entity) {
    const wrap = h("div", { class: "pc-colorwheel" });
    const canvas = h("canvas", { width: "80", height: "80" });
    const ctx = canvas.getContext("2d");
    for (let angle = 0; angle < 360; angle += 2) {
      const startAngle = (angle - 1) * Math.PI / 180;
      const endAngle = (angle + 1) * Math.PI / 180;
      ctx.beginPath();
      ctx.moveTo(40, 40);
      ctx.arc(40, 40, 36, startAngle, endAngle);
      ctx.closePath();
      ctx.fillStyle = `hsl(${angle}, 100%, 50%)`;
      ctx.fill();
    }
    ctx.beginPath();
    ctx.arc(40, 40, 14, 0, Math.PI * 2);
    ctx.fillStyle = "#2a333e";
    ctx.fill();
    wrap.appendChild(canvas);
    return wrap;
  }
  _drawGraph(canvas, data, color) {
    if (!canvas || !data.length) return;
    const ctx = canvas.getContext("2d");
    const w = canvas.width, h = canvas.height;
    ctx.clearRect(0, 0, w, h);
    ctx.strokeStyle = color; ctx.lineWidth = 2; ctx.beginPath();
    const max = Math.max(...data), min = Math.min(...data);
    const range = max - min || 1;
    data.forEach((v, i) => {
      const x = (i / (data.length - 1)) * w;
      const y = h - ((v - min) / range) * (h - 4) - 2;
      i === 0 ? ctx.moveTo(x, y) : ctx.lineTo(x, y);
    });
    ctx.stroke();
  }

  _build() {
    this._built = true;
    ensureFont();
    const st = document.createElement("style");
    st.textContent = CSS;
    const root = h("div", { class: "pc-root" });

    /* ---- HEADER ---- */
    const header = h("div", { class: "pc-head" });
    const hl = h("div", { class: "pc-hudl" });
    hl.append(
      h("div", { class: "pc-hudcap" }, "SCORE / ENERGY"),
      (() => { const r = h("div", { class: "pc-xp" });
        r.append(h("span", { class: "pc-xpbadge" }, "*P"));
        const tr = h("div", { class: "pc-xptrack" });
        const fl = h("div", { class: "pc-xpfill", id: "pc-xp-fill" }); tr.append(fl);
        r.append(tr, h("span", { class: "pc-xpnum", id: "pc-xp-num" }, "--/100")); return r; })(),
      h("div", { class: "pc-huddate", id: "pc-date" }, "--"),
      (() => { const r = h("div"); r.append(h("span", { class: "pc-hudclock", id: "pc-clock" }, "--:--"), h("span", { class: "pc-hudtz" }, "AEST")); return r; })());
    const hm = h("div", { class: "pc-hudmid" });
    hm.append(h("div", { class: "pc-title" }, "HOME CONTROLLER"), h("div", { class: "pc-ver" }, "v2.1"), h("div", { class: "pc-sub" }, "POWER COMMANDER"));
    const ha = h("div", { class: "pc-knight", style: "padding:3px" }); ha.innerHTML = SPR.knight;
    header.append(hl, hm, ha);
    this._summ = h("div", { class: "pc-summ" });
    header.appendChild(this._summ);
    root.appendChild(header);

    /* ---- ICON STRIP ---- */
    const iconRow = h("div", { class: "pc-icons" });
    for (const k of ["gem","book","heart","star","power","gear","wrench"]) {
      const s = h("span", { class: "pc-ic" });
      s.innerHTML = k === "gem" ? SPR.gem("#3fae4e") : SPR[k];
      if (k === "power") s.id = "pc-ic-power";
      iconRow.appendChild(s);
    }
    root.appendChild(iconRow);

    /* ---- VIEW NAV ---- */
    const viewNav = h("div", { class: "pc-viewnav" });
    const prevBtn = h("button", { onclick: () => this._prevView() }, "◀ PREV");
    this._viewTitle = h("span", { class: "pc-viewtitle" }, VIEW_TITLES[VIEWS[0]]);
    const nextBtn = h("button", { onclick: () => this._nextView() }, "NEXT ▶");
    viewNav.append(prevBtn, this._viewTitle, nextBtn);
    root.appendChild(viewNav);

    /* ---- FOOTER ---- */
    const footer = h("div", { class: "pc-footer" });
    this._quickActs = h("div", { class: "pc-quickacts" });
    const stealth = h("button", { class: "pc-stealth", onclick: () => this._stealth() });
    stealth.innerHTML = SPR.ghost + '<span>STEALTH PROTOCOL</span>';
    const savepoint = h("button", { class: "pc-savepoint", onclick: () => this._savepoint() });
    savepoint.innerHTML = SPR.mushroom + '<span>SAVE POINT</span>';
    const rest = h("button", { class: "pc-rest", onclick: () => this._savepoint() });
    rest.innerHTML = SPR.moon + '<span>REST</span>';
    const cnet = h("div", { class: "pc-cnet" }, "C-Net");
    footer.append(this._quickActs, stealth, savepoint, rest, cnet);
    root.appendChild(footer);

    this.shadowRoot.append(st, root);
    this._clock();
  }

  _clock() {
    if (!this.shadowRoot) return;
    const el = this.shadowRoot.getElementById("pc-clock"); if (!el) return;
    const now = new Date();
    el.textContent = now.toLocaleTimeString("en-AU", { hour: "numeric", minute: "2-digit", hour12: true, timeZone: "Australia/Sydney" }).toUpperCase();
    const d = this.shadowRoot.getElementById("pc-date");
    if (d) d.textContent = now.toLocaleDateString("en-AU", { day: "2-digit", month: "short", year: "numeric", timeZone: "Australia/Sydney" }).toUpperCase();
  }

  _render() {
    if (!this.shadowRoot || !this._hass) return;
    if (this._viewContent) this._viewContent.remove();
    const renderers = [this._renderOverview, this._renderLiving, this._renderKitchen, this._renderBedroom, this._renderDeck];
    this._viewContent = renderers[this._view].call(this);
    this.shadowRoot.querySelector(".pc-footer").before(this._viewContent);
    this._renderHeader();
    this._renderQuickActions();
    this._renderGraphs();
  }

  _renderHeader() {
    let watts = 0;
    for (const id in this._hass.states) if (id.startsWith("sensor.") && id.endsWith("_power")) { const v = parseFloat(this._hass.states[id].state); if (!isNaN(v)) watts += v; }
    const score = Math.max(0, Math.min(99, Math.round(watts / 15)));
    this.shadowRoot.getElementById("pc-xp-fill").style.width = score + "%";
    this.shadowRoot.getElementById("pc-xp-num").textContent = score + "/100";
    const lightsOn = Object.keys(this._hass.states).filter(i => i.startsWith("light.") && this._hass.states[i].state === "on").length;
    const temps = Object.values(this._hass.states).filter(s => s.entity_id.startsWith("sensor.") && s.entity_id.endsWith("_temperature") && !isNaN(parseFloat(s.state))).map(s => parseFloat(s.state));
    const minT = temps.length ? Math.min(...temps).toFixed(1) : "--";
    const maxT = temps.length ? Math.max(...temps).toFixed(1) : "--";
    const w = this._hass.states["weather.forecast_home"];
    const wTemp = w && w.attributes && w.attributes.temperature != null ? w.attributes.temperature : "--";
    const wCond = w ? w.state : "--";
    this._summ.innerHTML = `<b>LIGHTS:</b> (${lightsOn} un)<br><b>CLIMATE:</b> (${minT}–${maxT}°C)<br><b>WEATHER:</b> (${wTemp}°C, ${wCond})`;
    const pwr = this.shadowRoot.getElementById("pc-ic-power");
    if (pwr) pwr.style.animation = this._st("binary_sensor.zigbee2mqtt_bridge_connection_state") === "on" ? "" : "pcpulse 1s steps(2) infinite";
    this._viewTitle.textContent = VIEW_TITLES[VIEWS[this._view]];
  }

  _renderQuickActions() {
    const QUICK_ACTIONS = {
      overview: ["All Lights Off", "Activate Party Mode", "Set Misting Schedule", "Return to Overview"],
      living: ["All Lights Off", "Chill Mode", "Gaming Preset", "Return to Overview"],
      kitchen: ["All Lights Off", "Night Mode", "Coffee Start", "Return to Overview"],
      bedroom: ["All Lights Off", "Sleep Mode", "Fan Speed", "Return to Overview"],
      deck: ["Deck Lights Off", "Party Mode", "Misting Schedule", "Return to Overview"],
    };
    const view = VIEWS[this._view];
    this._quickActs.innerHTML = "";
    QUICK_ACTIONS[view].forEach((label) => {
      const btn = h("button", { class: "pc-quick" }, label);
      btn.onclick = () => {
        if (label === "All Lights Off") { const L = Object.keys(this._hass.states).filter(i => i.startsWith("light.")); this._call("light", "turn_off", { entity_id: L }); }
        else if (label === "Deck Lights Off") this._call("switch", "turn_off", { entity_id: "switch.fairy_lights_plug" });
        else if (label === "Misting Schedule") this._call("switch", "turn_on", { entity_id: "switch.bathroom_heater_plug" });
        else if (label === "Return to Overview") { this._view = 0; this._render(); }
      };
      this._quickActs.appendChild(btn);
    });
  }

  _stealth() {
    const L = Object.keys(this._hass.states).filter(i => i.startsWith("light."));
    const S = Object.keys(this._hass.states).filter(i => i.startsWith("media_player."));
    this._call("light", "turn_off", { entity_id: L });
    S.forEach(spk => this._call("media_player", "media_pause", { entity_id: spk }));
  }

  _savepoint() {
    const ALL = Object.keys(this._hass.states).filter(i => i.startsWith("light."));
    this._call("light", "turn_off", { entity_id: ALL });
    this._call("media_player", "media_pause", { entity_id: "media_player.kids_room_speaker" });
  }

  async _renderGraphs() {
    const view = VIEWS[this._view];
    if (view === "deck" || view === "living") {
      const entity = "sensor.living_area_ir_blaster_temperature";
      const humEntity = "sensor.living_area_ir_blaster_humidity";
      const tempCanvas = this.shadowRoot.querySelector('canvas[data-entity="' + entity + '"]');
      const humCanvas = this.shadowRoot.querySelector('canvas[data-entity="' + humEntity + '"]');
      try {
        const history = await this._fetchHistory(entity, 24);
        const humHistory = await this._fetchHistory(humEntity, 24);
        if (tempCanvas && history.length) this._drawGraph(tempCanvas, history.map(h => parseFloat(h.s)), "#e8b84a");
        if (humCanvas && humHistory.length) this._drawGraph(humCanvas, humHistory.map(h => parseFloat(h.s)), "#3a7fbf");
      } catch (e) {}
    }
  }

  async _fetchHistory(entityId, hours) {
    const end = new Date();
    const start = new Date(end - hours * 3600 * 1000);
    try {
      const resp = await this._hass.callApi("GET", `history/period/${start.toISOString()}?filter_entity_id=${entityId}&end_time=${end.toISOString()}`);
      return resp[0] || [];
    } catch (e) { return []; }
  }

  /* ---------- VIEW 0: OVERVIEW ---------- */
  _roomCard(title, temp, status, svg) {
    const card = h("div", { class: "pc-room-card" });
    card.append(h("div", { class: "pc-room-title" }, title));
    card.append(h("div", { class: "pc-room-temp" }, temp + "°C"));
    const wrap = h("div", { style: "position:relative" });
    wrap.innerHTML = svg;
    const overlay = h("div", { class: "pc-room-overlay" });
    overlay.append(h("span", { class: "pc-room-status" }, status));
    wrap.appendChild(overlay);
    card.append(wrap);
    return card;
  }

  _renderSystemLog() {
    const logPanel = h("div", { class: "pc-panel" });
    logPanel.append(h("div", { class: "pc-ptitle" }, h("span", {}, "SYSTEM LOG CHRONICLES")));
    const logBody = h("div", { class: "pc-log" });
    const VERBS = { on: "Calibrated", off: "Powered Down", playing: "Resonating", paused: "Held", alarm: "Distress Flare", home: "Docked", not_home: "Ventured Out", idle: "Waiting", heat: "Furnace Cycle Start", cool: "Cooling Engaged" };
    const entries = Object.values(this._hass.states)
      .filter(s => s.last_changed && s.state !== "unavailable" && s.state !== "unknown")
      .sort((a, b) => new Date(b.last_changed) - new Date(a.last_changed)).slice(0, 5);
    entries.forEach(s => {
      const t = new Date(s.last_changed).toLocaleTimeString("en-AU", { hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "Australia/Sydney" });
      const name = (s.attributes && s.attributes.friendly_name) || s.entity_id;
      const verb = VERBS[s.state.toLowerCase()] || s.state;
      logBody.append(h("div", { class: "pc-log-line" }, `${t} - ${name} ${verb}`));
    });
    logPanel.append(logBody);
    return logPanel;
  }

  _renderMaintenanceGrid() {
    const grid = h("div", { class: "pc-panel" });
    grid.append(h("div", { class: "pc-ptitle" }, h("span", {}, "MAINTENANCE GRID")));
    const gridBody = h("div", { class: "pc-maint-grid" });
    const devices = [
      { name: "Nusrat's Watch", entity: "sensor.nusrat_s_pixel_6_battery_level" },
      { name: "Raef's Pixel 6", entity: "sensor.raef_s_pixel_6_battery_level" },
      { name: "Bathroom btn", entity: "sensor.bathroom_button_battery" },
      { name: "Living sensor", entity: "sensor.living_area_ir_blaster_battery" },
      { name: "Bedroom sensor", entity: "sensor.aleenah_ir_blaster_battery" },
      { name: "Pixel Watch", entity: "sensor.google_pixel_watch_battery" },
    ];
    devices.forEach(d => {
      const pct = this._st(d.entity, "--");
      const cell = h("div", { class: "pc-maint-cell" });
      cell.append(h("div", { class: "pc-maint-name" }, d.name));
      cell.append(h("div", { class: "pc-maint-pct" }, pct + "%"));
      gridBody.appendChild(cell);
    });
    grid.append(gridBody);
    return grid;
  }

  _renderOverview() {
    const wrap = h("div", { class: "pc-panels" });
    const roomGrid = h("div", { class: "pc-room-grid" });
    roomGrid.appendChild(this._roomCard("Living Area", this._st("sensor.living_area_ir_blaster_temperature", "--"), this._st("light.living_area_light_1") === "on" ? "Light ON" : "Light OFF", SPR.sceneLivingRoom));
    roomGrid.appendChild(this._roomCard("Kitchen", this._st("sensor.living_area_ir_blaster_temperature", "--"), this._st("light.kitchen_light_1") === "on" ? "Light ON" : "Light OFF", SPR.sceneKitchen));
    roomGrid.appendChild(this._roomCard("Bedroom", this._st("sensor.aleenah_ir_blaster_temperature", "--"), this._st("light.aleenah_light") === "on" ? "Light ON" : "Light OFF", SPR.sceneBedroom));
    roomGrid.appendChild(this._roomCard("Deck", this._st("sensor.living_area_ir_blaster_temperature", "--"), this._st("switch.fairy_lights_plug") === "on" ? "Lights ON" : "Lights OFF", SPR.sceneDeck));
    wrap.appendChild(roomGrid);
    const securityRow = h("div", { class: "pc-two" });
    const sec = h("div", { class: "pc-panel" });
    sec.append(h("div", { class: "pc-ptitle" }, h("span", {}, "PERIMETER SECURITY")));
    const secWrap = h("div", { style: "position:relative" });
    secWrap.innerHTML = SPR.sceneForceField;
    this._chipPer = h("span", { class: "pc-chip on", style: "position:absolute;top:6px;right:5px;font-size:7px" }, "FORTIFIED ARMED");
    secWrap.append(this._chipPer);
    sec.append(secWrap);
    securityRow.append(sec);
    securityRow.append(this._renderSystemLog());
    wrap.appendChild(securityRow);
    wrap.appendChild(this._renderMaintenanceGrid());
    return wrap;
  }

  /* ---------- VIEW 1: LIVING AREA ---------- */
  _renderLiving() {
    const P = this._panel.bind(this), S = this._sensor.bind(this);
    const wrap = h("div", { class: "pc-panels" });
    const scene = h("div", { class: "pc-panel" });
    scene.append(h("div", { class: "pc-ptitle" }, h("span", {}, "LIVING AREA")));
    const sceneWrap = h("div", { style: "position:relative" });
    sceneWrap.innerHTML = SPR.sceneLivingRoom;
    const overlay = h("div", { style: "position:absolute;top:4px;right:8px;text-align:center" });
    overlay.append(h("div", { style: "font-size:13px;color:#fff;text-shadow:1.5px 1.5px 0 #000" }, "TV: " + (this._st("media_player.living_room_tv") === "playing" ? "Active" : "Off")));
    overlay.append(h("div", { style: "font-size:7px;color:#c9d4e0" }, "TEMP: " + this._st("sensor.living_area_ir_blaster_temperature", "--") + "°C (Optimal)"));
    sceneWrap.appendChild(overlay);
    scene.append(sceneWrap);
    wrap.appendChild(scene);
    const light1 = P("LIVING AREA LIGHT 1", this._st("light.living_area_light_1") === "on");
    const l1Body = h("div", { class: "pc-panelbody" });
    l1Body.append(this._brightnessSlider("light.living_area_light_1", "Dimming"));
    l1Body.append(this._colorTempSlider("light.living_area_light_1", "Color Temperature"));
    l1Body.append(this._effectsToggles("light.living_area_light_1", ["Cycle Colors", "Worry Cycle", "Ripple Toggle"]));
    l1Body.append(S("Last ON", this._attr("light.living_area_light_1", "last_on", "--")));
    l1Body.append(S("Mode", "Task"));
    l1Body.append(S("Power", this._st("sensor.living_area_light_1_power", "--") + "W"));
    light1.append(l1Body); wrap.appendChild(light1);
    const amb = P("SLZB-ULTIMA3 AMBILIGHT", this._st("light.slzb_ultima3_ambilight") === "on");
    const ambBody = h("div", { class: "pc-panelbody" });
    ambBody.append(this._colorWheel("light.slzb_ultima3_ambilight"));
    const presets = h("div", { class: "pc-toggles" });
    [["Gaming", "#3fae4e"], ["Movie", "#c93a3a"], ["Chill", "#3a7fbf"]].forEach(([name, color]) => {
      const btn = h("button", { class: "pc-toggle", style: `border-color:${color}`, onclick: () => this._call("light", "turn_on", { entity_id: "light.slzb_ultima3_ambilight", rgb_color: name === "Gaming" ? [63,174,78] : name === "Movie" ? [201,58,58] : [58,127,191] }) }, name);
      presets.appendChild(btn);
    });
    ambBody.append(presets);
    const syncRow = h("div", { class: "pc-toggles" });
    ["Audio Sync", "Screen Sync (to Main TV state)"].forEach(label => {
      const btn = h("button", { class: "pc-toggle", onclick: () => {}}, label);
      syncRow.appendChild(btn);
    });
    ambBody.append(syncRow);
    ambBody.append(this._effectsToggles("light.slzb_ultima3_ambilight", ["Breathing", "Color Fade", "Flash", "Rainbow Wave"]));
    ambBody.append(this._brightnessSlider("light.slzb_ultima3_ambilight", "Speed"));
    ambBody.append(S("Last ON", this._attr("light.slzb_ultima3_ambilight", "last_on", "--")));
    amb.append(ambBody); wrap.appendChild(amb);
    return wrap;
  }

  /* ---------- VIEW 2: KITCHEN ---------- */
  _renderKitchen() {
    const P = this._panel.bind(this), S = this._sensor.bind(this);
    const wrap = h("div", { class: "pc-panels" });
    const scene = h("div", { class: "pc-panel" });
    scene.append(h("div", { class: "pc-ptitle" }, h("span", {}, "MECHANICAL LAVA WORKS COMMISSARY")));
    const sceneWrap = h("div", { style: "position:relative" });
    sceneWrap.innerHTML = SPR.sceneKitchen;
    const overlay = h("div", { style: "position:absolute;top:4px;right:8px;text-align:center" });
    overlay.append(h("div", { style: "font-size:13px;color:#fff;text-shadow:1.5px 1.5px 0 #000" }, "CAULDRON PRESS: OPTIMAL"));
    sceneWrap.appendChild(overlay);
    scene.append(sceneWrap);
    wrap.appendChild(scene);
    const light1 = P("KITCHEN LIGHT 1", this._st("light.kitchen_light_1") === "on");
    const l1Body = h("div", { class: "pc-panelbody" });
    l1Body.append(this._brightnessSlider("light.kitchen_light_1", "Dimming"));
    l1Body.append(this._colorTempSlider("light.kitchen_light_1", "Color"));
    l1Body.append(this._effectsToggles("light.kitchen_light_1", ["Ripple Toggle", "Mood Pulse", "Flash"]));
    l1Body.append(S("Last ON", this._attr("light.kitchen_light_1", "last_on", "--")));
    l1Body.append(S("Power", this._st("sensor.kitchen_light_1_power", "--") + "W"));
    light1.append(l1Body); wrap.appendChild(light1);
    const coffee = P("COFFEE MAKER", this._st("switch.smart_plug") === "on");
    const cBody = h("div", { class: "pc-panelbody" });
    cBody.append(h("button", { class: "pc-toggle " + (this._st("switch.smart_plug") === "on" ? "on" : ""), onclick: () => this._call("switch", this._st("switch.smart_plug") === "on" ? "turn_off" : "turn_on", { entity_id: "switch.smart_plug" }) }, this._st("switch.smart_plug") === "on" ? "ON" : "OFF"));
    coffee.append(cBody); wrap.appendChild(coffee);
    const worry = P("WORRY TEMP", true);
    const wBody = h("div", { class: "pc-panelbody" });
    wBody.append(S("SLZB Core", this._st("sensor.slzb_ultima3_core_chip_temp", "--") + "°C"));
    worry.append(wBody); wrap.appendChild(worry);
    return wrap;
  }

  /* ---------- VIEW 3: BEDROOM ---------- */
  _renderBedroom() {
    const P = this._panel.bind(this), S = this._sensor.bind(this);
    const wrap = h("div", { class: "pc-panels" });
    const scene = h("div", { class: "pc-panel" });
    scene.append(h("div", { class: "pc-ptitle" }, h("span", {}, "CLOCK TOWER CHAMBER")));
    const sceneWrap = h("div", { style: "position:relative" });
    sceneWrap.innerHTML = SPR.sceneBedroom;
    const overlay = h("div", { style: "position:absolute;top:4px;right:8px;text-align:center" });
    overlay.append(h("div", { style: "font-size:13px;color:#fff;text-shadow:1.5px 1.5px 0 #000" }, "Now Playing: Zelda Theme"));
    sceneWrap.appendChild(overlay);
    scene.append(sceneWrap);
    wrap.appendChild(scene);
    const spk = P("BEDROOM SPEAKER", this._st("media_player.bedroom_speaker") === "playing");
    const spkBody = h("div", { class: "pc-panelbody" });
    spkBody.append(h("button", { class: "pc-toggle " + (this._st("media_player.bedroom_speaker") === "playing" ? "on" : ""), onclick: () => this._call("media_player", this._st("media_player.bedroom_speaker") === "playing" ? "media_pause" : "media_play", { entity_id: "media_player.bedroom_speaker" }) }, this._st("media_player.bedroom_speaker") === "playing" ? "Active" : "Off"));
    const fanToggles = h("div", { class: "pc-toggles" });
    ["Low", "Med", "High"].forEach(speed => {
      const btn = h("button", { class: "pc-toggle", onclick: () => this._call("media_player", "volume_set", { entity_id: "media_player.bedroom_speaker", volume_level: speed === "Low" ? 0.3 : speed === "Med" ? 0.6 : 0.9 }) }, speed);
      fanToggles.appendChild(btn);
    });
    spkBody.append(fanToggles);
    spk.append(spkBody); wrap.appendChild(spk);
    const ir = P("BEDROOM IR BLASTER", this._st("switch.bedroom_ir_blaster_switch1") === "on");
    const irBody = h("div", { class: "pc-panelbody" });
    irBody.append(h("button", { class: "pc-toggle " + (this._st("switch.bedroom_ir_blaster_switch1") === "on" ? "on" : ""), onclick: () => this._call("switch", this._st("switch.bedroom_ir_blaster_switch1") === "on" ? "turn_off" : "turn_on", { entity_id: "switch.bedroom_ir_blaster_switch1" }) }, this._st("switch.bedroom_ir_blaster_switch1") === "on" ? "ON" : "OFF"));
    ir.append(irBody); wrap.appendChild(ir);
    return wrap;
  }

  /* ---------- VIEW 4: DECK ---------- */
  _renderDeck() {
    const P = this._panel.bind(this), S = this._sensor.bind(this);
    const wrap = h("div", { class: "pc-panels" });
    const scene = h("div", { class: "pc-panel" });
    scene.append(h("div", { class: "pc-ptitle" }, h("span", {}, "GARGOYLEN DECK")));
    const sceneWrap = h("div", { style: "position:relative" });
    sceneWrap.innerHTML = SPR.sceneDeck;
    const overlay = h("div", { style: "position:absolute;top:4px;right:8px;text-align:center" });
    overlay.append(h("div", { style: "font-size:13px;color:#fff;text-shadow:1.5px 1.5px 0 #000" }, "Kalanchoe: " + this._st("sensor.kalanchoe_soil_moisture", "--") + "% (Active)"));
    sceneWrap.appendChild(overlay);
    scene.append(sceneWrap);
    wrap.appendChild(scene);
    const fest = P("FESTOON LIGHTS", this._st("switch.fairy_lights_plug") === "on");
    const festBody = h("div", { class: "pc-panelbody" });
    festBody.append(this._brightnessSlider("light.living_area_light_1", "Dimming"));
    festBody.append(this._colorWheel("light.living_area_light_1"));
    festBody.append(this._effectsToggles("light.living_area_light_1", ["Ripple Toggle", "Mood Pulse", "Flash"]));
    festBody.append(S("Last ON", this._attr("switch.fairy_lights_plug", "last_on", "--")));
    festBody.append(S("Power", this._st("sensor.fairy_lights_plug_power", "--") + "W"));
    festBody.append(S("Mode", "Ambience"));
    fest.append(festBody); wrap.appendChild(fest);
    const mist = P("OASIS MISTING SYSTEM", this._st("switch.bathroom_heater_plug") === "on");
    const mistBody = h("div", { class: "pc-panelbody" });
    const mistBtns = h("div", { class: "pc-toggles" });
    ["START/STOP", "Continuous", "Intermittent", "Scheduled"].forEach(label => {
      const btn = h("button", { class: "pc-toggle", onclick: () => { if (label === "START/STOP") this._call("switch", this._st("switch.bathroom_heater_plug") === "on" ? "turn_off" : "turn_on", { entity_id: "switch.bathroom_heater_plug" }); }}, label);
      mistBtns.appendChild(btn);
    });
    mistBody.append(mistBtns);
    mistBody.append(S("Cycle Pump", this._st("switch.bathroom_heater_plug") === "on" ? "RUNNING" : "IDLE", this._st("switch.bathroom_heater_plug") === "on" ? "good" : ""));
    mistBody.append(S("Cycle Timer", "30s ON, 2m OFF"));
    mist.append(mistBody); wrap.appendChild(mist);
    const plants = P("PLANT STATUS", true);
    const pBody = h("div", { class: "pc-panelbody" });
    pBody.append(S("Kalanchoe", this._st("sensor.kalanchoe_soil_moisture", "--") + "%", "good"));
    pBody.append(S("Garvenia", this._st("sensor.garvenia_soil_moisture", "--") + "%", "good"));
    plants.append(pBody); wrap.appendChild(plants);
    return wrap;
  }
}

customElements.define("power-commander-card", PowerCommanderCard);
window.customCards = window.customCards || [];
window.customCards.push({ type: "power-commander-card", name: "Power Commander", description: "Gemini pixel-exact retro HA dashboard" });
