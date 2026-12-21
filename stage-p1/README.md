# 0007 — Stage P, package P-1 (Claude Code)

One puller package for the Stage P proof: the hidden staging dashboard, the card module with its version
footer, the stored-timestamp freshness mechanism on one stand-in feed, and the glass spike view.
**Nothing here touches the live dashboards.** No credentials, no names, no address, no real house entity
(the staging dashboard reads only `sun.sun` and `ranr_*` helpers; `tests/package_lint.py` enforces that).
Planning source: `house-ops/dashboard-project-plan-20261221/PLAN-JOINT.md` (v3 FINAL, amendments 1–2).

> **Read this first — four things I found while building that change the plan's wording**
> 1. **Home Assistant refuses an automation that listens to `state_reported`** (`Can't listen to state_reported
>    in event trigger`, proved on HA 2026.2.3). The same-value re-report cannot be caught by an event. The
>    mechanism instead **polls each source's own `last_reported` once a minute** and guards the poll with a
>    **stored boot stamp** so a restored entity at start-up is never counted as a report. Details in the
>    blueprint header. This is the A2 write path.
> 2. **An `input_datetime` helper starts at "today, 00:00", not at "never".** A stamp that had never been written
>    therefore looked like a real report from last midnight and the status read *Stale* instead of *No feed*
>    (the real-HA test caught it; my first diagnosis, "it starts in 1970", was wrong, and the debug read showed
>    the truth). The stamp is now an **`input_number` holding epoch seconds**: its default is 0, which means
>    "never reported", and epoch seconds also remove any time-zone or daylight-saving question.
> 3. **A dashboard cannot be both admin-only and visible to the plan's non-admin test login.** Plan points 10
>    and 11 ask for both. P-1 resolves it by making staging **hidden from the sidebar, not admin-gated**, and
>    by holding **zero real house data** (lint-enforced). Decision for Muse in section 6 (D-P1-1).
> 4. **I could not fetch Bubble Card, Button Card or Stack In Card** (this session's GitHub access is scoped to
>    this repo). The package ships a **fail-closed loader manifest**: a card loads only when Muse has landed the
>    file and written its release; `verify-cards.sh` checks the files against pinned hashes. I invented no hash,
>    no tag.

## 1. What is in the folder

| Path | What it is | Ships to the phone? |
|---|---|---|
| `apply.sh` | the installer: `--check`, install, `--rollback`. Backs up, refuses to overwrite what it does not own, **never restarts HA, never deletes** (rollback archives) | yes (runs there) |
| `verify-cards.sh` | after Muse lands the three card files: pinned? present? hash equal? | yes |
| `PACKAGE.json`, `SHA256SUMS` | manifest and hashes (apply.sh refuses if they do not verify) | yes |
| `payload/config/packages/ranr_stage_p1.yaml` | dashboard + module registration, recorder exclusion, stand-in feed, stamp helpers, status sensor, scripts | → `/config/packages/` |
| `payload/config/blueprints/automation/ranr/freshness_stamp.yaml` | the reusable stamp automation (S0a instantiates it once per unit) | → `/config/blueprints/…` |
| `payload/config/custom_templates/ranr_fresh.jinja` | the shared status macros (Live / Stale / No feed / Error); a unit's status sensor is a few lines that call them | → `/config/custom_templates/` |
| `payload/config/dashboards/ranr_stage.yaml` | the staging dashboard: view `proof`, view `spike` | → `/config/dashboards/` |
| `payload/config/www/ranr/ranr-stage-cards.js` | own code, no dependencies: card loader, version footer, viewport probe, 0.8 s hold probe | → `/config/www/ranr/` |
| `payload/config/www/ranr/cards.json` | pins for the three third-party cards (**unpinned = not loaded**); operator-owned after first install | → `/config/www/ranr/` |
| `GLASS-TOKENS.md`, `SPIKE-CHECKLIST.md` | the locked tokens and the pass criteria for exit item 8 | docs |
| `selftest.sh`, `tests/`, `tools/make_manifest.py` | the proof that it works (section 5) | repo only |

**Package format — an assumption to confirm.** The puller's own wrapper is not in this repository (the phone
side lives in `ranr-phoenix-stage`). I built to the properties the record states: fetch, hash-verify, back up,
apply, report ≤255 characters into `input_text.claude_last_answer`. `apply.sh` is the unit the puller runs; its
last line is always `RESULT: …` (≤255 chars, tested). If the puller expects a different folder layout or a
numeric prefix (`NNN-name`), Muse renames or wraps; nothing inside needs to change.

## 2. How it works

**Dashboard and module (exit items 1–2).** The package registers `ranr-stage` as a YAML-mode dashboard
(`lovelace: dashboards:`) and one module (`frontend: extra_module_url:`). Both are read at start-up, so **P's
restart window is needed**. The module is `ranr-stage-cards.js?v=P-1.0.0`. The dashboard passes
`expect_version: P-1.0.0` to the version footer; if the page loaded an older cached JS the footer turns red with
**CACHED OLD JS**. That is the "no cached-old-JS doubt" proof, automatic. The module also loads the three
third-party cards through `cards.json` with `?v=<pinned release>`, so landing or bumping a card later needs a
file change and a page reload, **not** a restart.

**Freshness mechanism (exit item 3, Amendment 1).** One unit = a source entity + an `input_number` stamp + a
status sensor. The stamp holds the time of the last real report **as a value**, restored across a restart.

| Path | Trigger | Writes the stamp | Catches |
|---|---|---|---|
| state | the source changes state or any attribute | now (capped at one write per `min_gap_s`) | changes, immediately |
| poll | every minute | the source's own `last_reported`, only if newer than the stamp **and** newer than the boot stamp | **same-value re-reports** (a steady value that keeps reporting) |

The **boot stamp** (`input_number.ranr_stamp_boot`, written at the start event) is what makes the poll
restart-proof: at start-up Home Assistant re-creates every restored entity with `last_reported` = start-up
time, which would make a dead feed look freshly reported. A `last_reported` at or before the boot stamp is a
restore, not a report. With no readable boot stamp the poll writes nothing and the status reads **Error**
(fail closed). A restored stamp can only be **older** than the truth, so the failure direction is Stale, never
Live. Never a number: the four states are **Live / Stale / No feed / Error** (a source unavailable, or never
reported, reads **No feed**; a stamp more than five minutes in the **future**, i.e. a wrong phone clock, reads **Error**, never Live). **A3:** the stamp helpers are excluded from the recorder, and writes are
rate-capped (poll: once a minute by construction; state path: `min_gap_s`).

**Glass spike (exit item 8).** View `spike`: Button Card glass tiles, a Bubble Card pop-up wrapped in a Stack In
Card (flat inside), flat core cards as neighbours, the viewport probe and the hold probe. Pass criteria:
`SPIKE-CHECKLIST.md`. Tokens: `GLASS-TOKENS.md`.

## 3. What Muse verifies live, step by step (I have no live HA access; every row is Muse's)

| # | When | Muse does | Expected | Exit item |
|---|---|---|---|---|
| 0 | before landing | confirm the broker hand-back is done; take the pre-restart baseline (unavailable-entity count, Z2M bridge, broker, supervisor) | baseline recorded | gate for the window |
| 1 | landed, not yet installed | `bash apply.sh --check --config <HA config>` on the phone (inside the proot guest) | `RESULT: CHECK OK … config-check=OK(no new errors)`. `SKIPPED` means no `hass` binary there: use step 2b | — |
| 2 | | `bash apply.sh --config <HA config>` | `RESULT: INSTALLED P-1.0.0 new=6 … restart=REQUIRED`; `/config/ranr_backup/P-1.installed` has 6 lines | — |
| 2b | if step 1 was SKIPPED | `POST /api/config/core/check_config` | `valid` | — |
| 3 | P's restart window (after the hand-back) | restart HA; run the plan's post-restart bridge/broker/supervisor check against the step-0 baseline | same or better than baseline | window gate |
| 4 | after the restart | open `/ranr-stage/proof` as admin (headless render is fine) | page renders: server time, `Sun is …`, the entities cards, the freshness card; **footer says "Version matches the dashboard"** | **1, 2** |
| 5 | | fetch `/local/ranr/ranr-stage-cards.js?v=P-1.0.0` | HTTP 200 | 2 |
| 6 | | sign in as the non-admin test login; open `/ranr-stage`; confirm the sidebar does **not** list it | opens by URL; not in the sidebar | 1 (see D-P1-1) |
| 7 | | read `sensor.ranr_fresh_standin_status` attribute `last_reported_present` | `yes` | **3** (part 1) |
| 8 | | `script.ranr_standin_available_on` | status **No feed** (never reported) | 3 |
| 9 | | `script.ranr_standin_report` (same value again) | within ~70 s: status **Live**; attribute `last_report_exact` equals `source_last_reported`; `source_last_changed` is **older** than `source_last_reported` — the same-value proof | **3 (Amendment 1)** |
| 10 | | `script.ranr_standin_change` | stamp moves within seconds; a second change within 5 s does not rewrite it | 3 |
| 11 | | `script.ranr_standin_available_off`, then `_on` | **No feed**, then **Live** | 3 |
| 12 | | **kill**: do nothing for longer than the limit (default 10 min; helper `input_number.ranr_fresh_standin_limit_min` can be set to 1) | status **Stale**, `stale_since` = DD/MM HH:MM; no number shown | 3 |
| 13 | **second restart window** (or the same window, if step 12 is done before it) | with the stand-in killed and Stale, restart HA | after start: stamp **unchanged**, `last_ha_start` advanced, status **still Stale** straight away **and two minutes later**; then `script.ranr_standin_report` → **Live** within ~70 s | **3 (restart immunity)** |
| 14 | any time ≥10 min after step 9 | HA history for `input_number.ranr_stamp_*` | **no rows** (recorder exclusion) | 3 (A3) |
| 15 | cards landed | Muse fetches the three cards from upstream, places them at `www/community/<id>/<asset>`, writes `release` and `sha256` into `/config/www/ranr/cards.json`, runs `bash verify-cards.sh --config <HA config>` | `RESULT: CARDS OK 3 of 3`; reload the spike view: footer lists three cards `loaded <release>` | 8 (precondition) |
| 16 | | the spike on the Pixel 6 per `SPIKE-CHECKLIST.md` | S1–S10 recorded as text | **8** |
| 17 | later, once | rollback drill on staging: `bash apply.sh --rollback` | `ROLLED BACK … archived=6`; files are in `ranr_backup/P-1-rolledback-*`; **live dashboards untouched** (they were never referenced) | plan point 10 |

Exit items 4–7 and 9 are Muse's own (entity map, inventory, Google status, viewport number — the viewport probe
gives the number for item 7 — and the measuring job); this package does not touch them.

**Order that needs one restart window only:** do steps 1–2 before the window; in the window do step 3;
then 4–11 (≈10 minutes of waiting); leave the stand-in killed (step 12); take the second restart (step 13) as
part of the **S1 window** that the plan already schedules, with S0a not yet built. If Muse prefers a single
window, step 13 can run in P's window after a short kill: set the limit to 1 minute, kill, wait 2 minutes,
restart. Either way the plan's own wording (P's window carries the proof; S1's window records real sources) holds.

## 4. Rollback and what it leaves behind

`bash apply.sh --rollback` moves the six files to `ranr_backup/P-1-rolledback-<UTC stamp>/` and restores any
original it had replaced (none on a first install). It deletes nothing (repo rule: originals are archived).
It does not restart HA; the dashboard and entities disappear at the next restart. The pre-install backup is in
`ranr_backup/P-1-<UTC stamp>/orig/` (empty on a first install: every file is new).

## 5. How I tested it (re-run any time)

```bash
bash selftest.sh                                  # ~20 s: lint (140 checks), JS (32), apply.sh + verify-cards (46)
bash selftest.sh --ha /path/to/venv/bin/python    # + real Home Assistant, ~8 min
```

| Layer | What it proves | Result |
|---|---|---|
| `tests/package_lint.py` (140 checks) | manifest/hashes current; UTF-8, LF, no control bytes; YAML parses; no credential-, token-, IP-, e-mail-, money- or SAMPLE-shaped text; the dashboard reads only `sun.sun` + `ranr_*`; glass values are the locked tokens; versions agree in five places; no `state_reported` event trigger; boot guard present; hidden from the sidebar; cards ship unpinned | pass |
| `tests/js_unit_test.mjs` | loader plan: unpinned/foreign-URL/duplicate/injection cases; hold tracker: tap, hold, drag-cancel, scroll-cancel, wobble-inside-tolerance, overlapping presses | pass |
| `tests/apply_test.sh` | install, byte-for-byte placement, idempotence, operator-edited pins survive, rollback archives (never deletes), refusal of foreign files / name clashes / missing packages / tampered payload, undo on a **new** config error, a **pre-existing** config error not blamed, `--no-hass`, update path, ≤255-char RESULT with a very long path; `verify-cards.sh`: unpinned / matching / changed / missing | pass |
| mutants of `apply.sh` | removing the hash check, the foreign-file refusal, the undo, or making rollback delete each makes the matching scenario fail | all 4 caught |
| `tests/ha_mechanism_test.py` | **real Home Assistant core, real restarts (separate processes):** T1 boot stamp; T2 No feed; **T3 same-value re-report stamps the helper** (value and `last_changed` untouched); T4 state path + write cap; T5 unavailable/back; T6 Stale + DD/MM; T6b a stamp from the future reads Error; **T7 restart: stamp restored, not refreshed, still Stale after two polls**; T8 back to Live; T9 dashboard registered and its YAML loads in HA's loader; T10 the package merges into a Phoenix-shaped configuration (frontend module registered, recorder excludes added, existing excludes kept) | see section 7 |
| mutant of the blueprint | the same restart test **without the boot guard fails** (stamp wrongly refreshed by the restored entity) — so the test can fail | caught |

**Version caveat.** The real-HA test ran on **Home Assistant 2026.2.3** (the newest the package index offers
here). Phoenix runs **2026.12.2**. P exit item 3 must be proven again on Phoenix's own version (steps 7–13 above
are exactly that). Everything in the package uses long-standing features (blueprints, template sensors,
`input_number.set_value`, `triggers:`/`actions:` syntax from 2024.10).

## 6. Decisions and notes for Muse / Duet

* **D-P1-1 Staging visibility.** P-1 ships `show_in_sidebar: false, require_admin: false` (hidden, not
  admin-gated) because the non-admin test login must open it and a dashboard cannot be both. Safe **only while
  it holds no real data**, which `package_lint.py` enforces. **When S2a brings real entities in, flip to
  `require_admin: true`** and test the non-admin view on the live-but-not-default dashboard instead. My
  recommendation: accept for P.
* **S0a generalisation (what changes per unit).** One `input_number` stamp helper (`ranr_stamp_<unit>`) + one
  `use_blueprint` automation (three inputs) + one status sensor whose `state:` is a single call into the shared
  macros (`status('sensor.source', 'input_number.ranr_stamp_<unit>', <limit minutes>)`). The macros, the boot
  helper and the boot automation are shared. Locks and doors will use availability only (no stamp, no limit).
  Next step for S0a is to generate the per-unit block from one list (a small script) so 25–30 units are not
  hand-typed. The blueprint's `min_gap_s` default (60 s) applies to production units; the stand-in uses 5 s
  only so the proof is quick.
* **Retained-message caveat (for the S1 restart recording).** The boot guard stops *restored* entities counting
  as reports. A source that **re-publishes a retained value after start-up** (MQTT retained messages) counts as
  a report, even if the device behind it is dead. That is exactly what the plan's S1 recording (report time vs
  the source's own `last_seen`, before and after) will show per feed. For Zigbee devices the sturdier signal
  is Z2M availability — already the plan's mechanism for locks and doors.
* **Locks and doors, Amendment 2.** Not in P-1 (they register in S0a). The status template here is
  age-based on purpose (stand-in); locks/doors use availability only.
* **Bills 35-day backstop, Amendment 2.** Not in P-1 (it is part of F). The `limit_min` field accepts up to
  1440; the statement backstop will need a day-based limit — noted for F.
* **`hass --script check_config` on a phone** can take minutes; if the puller's timeout is shorter, run
  `--no-hass` and let Muse check through the API (step 2b).

## 7. Results of the last full run (21/12/2026, on the exact files in this folder)

| Run | Result |
|---|---|
| `bash selftest.sh` | **SELFTEST PASS**: lint 140/140, JS 32/32, apply.sh + verify-cards 46/46, shell syntax, manifest current |
| `tests/ha_mechanism_test.py` on **Home Assistant 2026.2.3**, real restarts | **ALL PASS: 28 checks, 0 failed**, including the mutant (the restart test fails when the boot guard is removed) |
| `apply.sh` mutants | 4 of 4 caught |

`SHA256SUMS` starts `85103e5ad33c8df4…` (hash of the file itself, to tie this paragraph to the files it was run on).

**Defects the tests found in my own first design, all fixed before this run:** an event trigger HA refuses
(`state_reported`); a never-reported stamp reading Stale (the `input_datetime` default); config-check errors
that were already on the phone being blamed on the package; the `--check` overlay touching live state files; a
status template copied per unit instead of shared. I also added the wrong-clock guard (a stamp in the future).

## 8. What I did not or could not verify

* Anything on Phoenix itself: the puller's real folder layout; that `hass` exists on the phone and where; the
  proot guest's config path; HA 2026.12.2 behaviour; the companion-app webview (blur, hold, scroll, `extra_module_url`
  load order).
* **The third-party cards.** Their pinned release, their file names (`bubble-card.js`, `button-card.js`,
  `stack-in-card.js` are the names I expect, not confirmed), and whether the Bubble Card `styles:` selectors and
  `bg_opacity`/`bg_blur` options exist in the release Muse pins. The spike is built to find out; the YAML is
  best-effort for those three cards only.
* That `custom:` cards load early enough on a cold start: the loader imports the card files after page load,
  and Home Assistant waits a short while for an undefined `custom:` element before showing its red box. If the
  spike shows red boxes on first open, the fallback is to register the three files as static
  `extra_module_url` entries (needs a restart) — the footer's load times will say.
* Nothing was run against Raef's phone or any real house entity.
