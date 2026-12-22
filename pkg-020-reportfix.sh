#!/data/data/com.termux/files/usr/bin/bash
# Package 020 - fix the puller report path (23 Dec, pkg-019's lesson).
# What actually happened with 019 (status.txt: posted=yes,
# verified=readback-mismatch; helper kept 018's text): the webhook
# write never landed. report.sh's read-back (a contains-check on the
# package id) also raced the automation - no settle delay - so it
# could false-mismatch even on a slow-but-good write.
# Fix carried in the repo's report.sh (VERIFY-FIX marker): settle +
# retry the read-back, requiring package id AND sha in the helper.
# This package also reads the report automation's own state +
# last_triggered with the (now existing) local token, so the
# non-landing gets a named cause, and its own report is the live test.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
CFG="$ROOTFS/opt/haconfig"
TOK=$(cat "$CFG/ranr_ha_backup/token" 2>/dev/null)
API="http://127.0.0.1:8123"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-020-reportfix.sh" 2>/dev/null | cut -d' ' -f1)

# ---- diag: automation state + 019's puller.log excerpt ----
AUTO="unknown"
if [ -n "$TOK" ]; then
  AUTO=$(curl -fsS -m 15 "$API/api/states/automation.ranr_puller_report" -H "Authorization: Bearer $TOK" 2>/dev/null \
    | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('state'), 'last_triggered=', d.get('attributes',{}).get('last_triggered'))" 2>/dev/null)
  [ -z "$AUTO" ] && AUTO="api-read-failed"
fi
LOGX=$(grep -a -A2 '019-stagep101' "$HOME/puller/puller.log" 2>/dev/null | tail -3 | tr '\n' ' ' | cut -c1-80)

# ---- install the fixed report.sh (fetched from the repo) ----
curl -fsSL "https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main/report.sh?t=$(date +%s)" -o "$HOME/puller/work/report.sh.new" 2>/dev/null
INST="fetch-failed"
if [ -f "$HOME/puller/work/report.sh.new" ] && grep -q 'VERIFY-FIX' "$HOME/puller/work/report.sh.new"; then
  cp "$HOME/puller/report.sh" "$HOME/puller/report.sh.pre-020" 2>/dev/null
  cp "$HOME/puller/work/report.sh.new" "$HOME/puller/report.sh"
  INST="installed"
fi

# ---- live test of the fixed path (uses the NEW report.sh) ----
. "$HOME/puller/report.sh"
puller_report "020-reportfix" "verify-fix $INST; automation=[$AUTO]; 019-log=[$LOGX]; this report is the live test" "$SELF_SHA"
echo "package 020 done"
