#!/usr/bin/env bash
# RANR Home - Stage P - package P-1 (P-1.0.1) - offline self-test. Needs bash, python3 (+ PyYAML), node. No Home Assistant.
#   bash selftest.sh                      the fast checks (about 30 seconds)
#   BUBBLE_JS=/path/to/bubble-card.js bash selftest.sh
#                                         also proves the pop-up format with Bubble Card's own migration code
#                                         (the file is read, never copied; without it that step says SKIPPED)
#   bash selftest.sh --ha /path/to/venv/bin/python
#                                         also runs the real-Home-Assistant behavioural test (about 8 minutes;
#                                         the venv needs `pip install homeassistant`)
# Exit 0 only if everything that ran passed.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE" || exit 1
FAILS=0
step() { printf '\n== %s\n' "$1"; }
run()  { "$@"; local rc=$?; [ $rc -eq 0 ] || { FAILS=$((FAILS+1)); echo "   -> FAILED (exit $rc)"; }; }

step "shell syntax"
run bash -n apply.sh; run bash -n verify-cards.sh; run bash -n tests/apply_test.sh; run bash -n selftest.sh
if command -v shellcheck >/dev/null 2>&1; then step "shellcheck"; run shellcheck -S warning apply.sh verify-cards.sh; fi

step "manifest is current (PACKAGE.json, SHA256SUMS)"
cp PACKAGE.json /tmp/ranr-p1-pkg.$$ && cp SHA256SUMS /tmp/ranr-p1-sum.$$
python3 tools/make_manifest.py >/dev/null
if cmp -s PACKAGE.json /tmp/ranr-p1-pkg.$$ && cmp -s SHA256SUMS /tmp/ranr-p1-sum.$$; then echo "ok"; else echo "OUT OF DATE: regenerated just now (run git diff); commit the new files"; FAILS=$((FAILS+1)); fi
rm -f /tmp/ranr-p1-pkg.$$ /tmp/ranr-p1-sum.$$

step "static lint"
run python3 tests/package_lint.py
step "JavaScript syntax + unit tests"
cp payload/config/www/ranr/ranr-stage-cards.js /tmp/ranr-p1-check.$$.mjs && run node --check /tmp/ranr-p1-check.$$.mjs; rm -f /tmp/ranr-p1-check.$$.mjs
run node tests/js_unit_test.mjs
step "apply.sh scenarios"
run bash tests/apply_test.sh
step "pop-up format against Bubble Card's own migration code (needs BUBBLE_JS)"
run python3 tests/popup_migration_test.py

if [ "${1:-}" = "--ha" ]; then
  step "real Home Assistant behavioural test (slow)"
  run "${2:?path to a python with homeassistant installed}" tests/ha_mechanism_test.py
fi

printf '\n'
if [ $FAILS -eq 0 ]; then echo "SELFTEST PASS"; exit 0; else echo "SELFTEST FAILED: $FAILS step(s)"; exit 1; fi
