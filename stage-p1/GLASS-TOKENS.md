# Glass tokens (locked) — as used by the P-1 spike

**Source.** The numbers are the ones in the frozen spec: mockup branch head `01a89f9`
(`fusion/epic-fermi-vh1ri9`, file `muse/workers/code/outbox/0005-dashboard-mockups-r2/index.html`, the `:root`
block and the `.glass`, `.sheet-back`, `.sheet` and `.sheet .glass` rules). The design-direction record states
the *rule* (glass on Button/Bubble Cards only, everything else flat inside a pop-up) but carries no numbers, so
the mockup CSS is the only place they live. `tests/package_lint.py` fails the build if the staging dashboard
uses a glass value that is not in this table.

| Token | Value | Where it is used in the spike |
|---|---|---|
| fill | `rgba(255,255,255,.08)` | Button Card tiles, the hold probe |
| edge | `rgba(255,255,255,.14)` | 1 px border on tiles and on the pop-up |
| blur | `14px` | tiles (`backdrop-filter`, plus the `-webkit-` form) |
| radius | `20px` | tiles |
| pop-up fill | `rgba(22,28,54,.78)` | the Bubble Card pop-up |
| pop-up blur | `26px` | the Bubble Card pop-up |
| pop-up radius | `28px 28px 0 0` | the Bubble Card pop-up (a bottom sheet) |
| inside the pop-up | solid `#1c1c1c`, radius `12px`, **no** blur, no shadow | content in the Stack In Card — flat, no glass-in-glass |
| text | `#F2F5F9` (dim `#B4BDCC`) | |
| states | red `#FF5C5C`, amber `#FFB020`, green `#3DDC84`, grey `#8A94A6` | not used by the spike itself |
| tap target | at least 48 px | every tile is 64–72 px |
| font | Roboto, system fallback | |

**Spike backdrop (decoration only, not a token).** The spike view sets `background: linear-gradient(160deg,
#05070f 0%, #0f1a3a 48%, #24124a 100%)`. It exists only so that a blur has something to blur; without
content behind it a blur cannot be seen. The real design's page background is plain `#05070f`.

**Not covered here.** The mockup's pop-up backdrop dim (`rgba(4,7,16,.55)` + `blur(5px)` behind the sheet) is
Bubble Card's own overlay; the spike records whether it appears but does not try to restyle it.
