#!/usr/bin/env bash
# RANR Home - Stage P - P-1 - check the landed third-party card files against their pins.
#   bash verify-cards.sh [--config DIR]        (default /config)
# Reads <config>/www/ranr/cards.json. For each card: pinned release set? file present? sha256 equal?
# Exit 0 only when ALL three cards are pinned, present and matching. Prints one line per card and
# a last line `RESULT: ...` (<= 255 chars). Changes nothing.
set -u
CONFIG="/config"
[ "${1:-}" = "--config" ] && CONFIG="${2:-/config}"
J="$CONFIG/www/ranr/cards.json"
[ -f "$J" ] || { echo "RESULT: CARDS NOT CHECKED no $J (is package P-1 installed?)"; exit 1; }
PY3=""
for c in python3 /opt/havenv312/bin/python3 /opt/havenv312/bin/python; do
  if command -v "$c" >/dev/null 2>&1; then PY3="$c"; break; fi
done
[ -n "$PY3" ] || { echo "RESULT: CARDS NOT CHECKED no python3 here"; exit 1; }
"$PY3" - "$CONFIG" "$J" <<'PY'
import hashlib, json, os, sys
cfg, j = sys.argv[1:3]
cards = json.load(open(j)).get("cards", [])
bad = 0
for c in cards:
    f = os.path.join(cfg, c["file"])
    if not c.get("release"):
        state = "UNPINNED (release empty; the loader will not load it)"; bad += 1
    elif not os.path.isfile(f):
        state = "MISSING (%s)" % c["file"]; bad += 1
    elif not c.get("sha256"):
        state = "NO HASH (file present, sha256 not recorded)"; bad += 1
    else:
        got = hashlib.sha256(open(f, "rb").read()).hexdigest()
        if got != c["sha256"]:
            state = "MISMATCH (file %s... pin %s...)" % (got[:12], c["sha256"][:12]); bad += 1
        else:
            state = "OK release %s sha %s..." % (c["release"], got[:12])
    print("%-14s %s" % (c["id"], state))
print(("RESULT: CARDS OK %d of %d pinned, present and matching" % (len(cards), len(cards))) if not bad
      else ("RESULT: CARDS NOT READY %d of %d need work (see lines above)" % (bad, len(cards)))[:255])
sys.exit(1 if bad else 0)
PY
