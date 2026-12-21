# Glass spike — pass criteria and how to read the result (Stage P exit item 8)

The spike is view 2 ("Glass spike") of the staging dashboard at `/ranr-stage/spike`. It can only run when the
three card files are landed and pinned (`verify-cards.sh` says `CARDS OK 3 of 3`); until then the footer on that
view shows each card as `skipped: not pinned`. Run it on **Raef's Pixel 6 in the companion app**, portrait.
Muse writes the result as plain text (a `SPIKE-RESULT-DDMM.md`); **no screenshots go into git** (plan point 9).

| # | Criterion (CODE-REVIEW D8) | What to look at | Pass | If it fails, record |
|---|---|---|---|---|
| S1 | Glass on a **Button Card** tile | "Open popup" and "Hold (button-card, confirmation)" tiles: translucent fill, 1 px edge, rounded 20 px, blur visible against the gradient | fill, edge and blur are all visible | which of the three is missing |
| S2 | Glass on a **Bubble Card pop-up** | tap "Open popup": the sheet rises with a translucent fill, edge, 28 px top corners, blur over the tiles behind it | same three | which selector took effect (the YAML tries `bg_opacity`/`bg_blur` and a `.bubble-pop-up-container` rule; both are best-effort for the pinned release) |
| S3 | **Flat inside** the pop-up | content in the Stack In Card sits on a solid `#1c1c1c` surface, no blur, no shadow | no glass-in-glass | what the inner cards inherited |
| S4 | **Full 0.8 s hold** | the "Hold 0.8 s (RANR probe)" tile: quick tap shows "tap … hint only"; a full hold shows "hold 0.8x s · action sent" and the tile flashes green; dragging a finger across it while holding shows "cancelled" and **does nothing** | all three behaviours | the measured hold time; whether Button Card's own hold + `confirmation` tile is the better fallback |
| S5 | **Back and ✕ close** the pop-up | open the pop-up, press the phone's Back; open again, press ✕ | both close it in one step, from the top of the pop-up | what happened |
| S6 | **No nested pop-ups, one tap in** | the pop-up opens from one tile in one tap | yes | |
| S7 | **Usable viewport measured** | the "Viewport probe" card: usable view height after the app's top bar and our tab bar | a number is written down; the caps follow: tab 1.3 × it, pop-up 1.5 × it, Now 1.0 | — (this one cannot fail, it must be recorded) |
| S8 | **Load feel** | the probe's "module evaluated / card attached" and "page DOM ready" times, and how the page feels when opened cold from the app | no visible delay worth a complaint; times written down | the times |
| S9 | **The real mix** (Duet's proof (a)) | glass tiles sit beside the flat core history graph and entities card on one screen | it reads as one design, not half-glass | a one-line verdict (a calendar neighbour joins in S2c; it needs real data) |
| S10 | **Contrast** | the tiles' text on the translucent fill, indoors and, if the chance arises, outdoors | readable | |

**Decision rule (plan point 5).** All of S1–S6 pass → the shell is built as designed, and S7's number sets the
scroll caps. Any of S1–S3 fails after the fallbacks below → Muse takes the evidence to **Raef** for the theme
exception C decision. Nobody decides that between the workers.

**Fallbacks, in this order, each recorded.** (1) adjust the selector (record the one that worked);
(2) use the card's own options (`bg_opacity`, `bg_blur`); (3) a translucent fill with no blur ("glass-lite") —
this one is a visible design change, so it goes to Raef, not to a fix round.
