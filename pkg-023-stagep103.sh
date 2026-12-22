#!/data/data/com.termux/files/usr/bin/bash
# Package 023 - Stage P package P-1.0.3 install (thin puller wrapper).
# Payload promoted into this repo at stage-p103/ from RANR PR #1364
# (branch fusion/stage-p-package-p103, outbox 0020); all six payload
# hashes verified vs PACKAGE.json at promotion. Chain: manifest pins
# this script; this script pins SHA256SUMS; SHA256SUMS pins the rest;
# apply.sh self-verifies again. NO HA restart in this package (main
# chat restarts after the report, per the 019/020 lesson: never report
# into a mid-restart HA - the webhook is accepted and dropped).
. "$HOME/puller/report.sh"
RAW="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main/stage-p103"
SUMS_SHA="1596df3487240ac9de22e88796c3b1c00b3871704d3b96e3f8320d9ea1abb352"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
STAGE="$HOME/puller/work/stage-p103"
GUEST_STAGE="/opt/stage-p103"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-023-stagep103.sh" 2>/dev/null | cut -d' ' -f1)
FILES="PACKAGE.json SHA256SUMS apply.sh verify-cards.sh selftest.sh
payload/config/blueprints/automation/ranr/freshness_stamp.yaml
payload/config/custom_templates/ranr_fresh.jinja
payload/config/dashboards/ranr_stage.yaml
payload/config/packages/ranr_stage_p1.yaml
payload/config/www/ranr/cards.json
payload/config/www/ranr/ranr-stage-cards.js"

rm -rf "$STAGE"; mkdir -p "$STAGE"
fail=0
for f in $FILES; do
  mkdir -p "$STAGE/$(dirname "$f")"
  curl -fsSL "$RAW/$f?t=$(date +%s)" -o "$STAGE/$f" 2>/dev/null || fail=1
done
if [ $fail -ne 0 ]; then
  puller_report "023-stagep103" "ABORT: a download failed; nothing installed" "$SELF_SHA"; exit 1
fi
GOT=$(sha256sum "$STAGE/SHA256SUMS" | cut -d' ' -f1)
if [ "$GOT" != "$SUMS_SHA" ]; then
  puller_report "023-stagep103" "ABORT: SHA256SUMS hash mismatch; nothing installed" "$SELF_SHA"; exit 1
fi
if ! (cd "$STAGE" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  puller_report "023-stagep103" "ABORT: file hash mismatch vs SHA256SUMS; nothing installed" "$SELF_SHA"; exit 1
fi

rm -rf "$ROOTFS$GUEST_STAGE"; mkdir -p "$ROOTFS$GUEST_STAGE"
cp -a "$STAGE/." "$ROOTFS$GUEST_STAGE/"

run_apply() { proot-distro login debian -- bash "$GUEST_STAGE/apply.sh" "$@" --config /opt/haconfig 2>&1; }
CHECK=$(run_apply --check | tail -1)
case "$CHECK" in *"SKIPPED(no hass here)"*)
  CHECK=$(proot-distro login debian -- bash "$GUEST_STAGE/apply.sh" --check --config /opt/haconfig --hass /opt/havenv312/bin/hass 2>&1 | tail -1);;
esac
case "$CHECK" in
  *"RESULT: CHECK OK"*) ;;
  *) puller_report "023-stagep103" "CHECK not OK, install skipped: $CHECK" "$SELF_SHA"; exit 1;;
esac

OUT=$(run_apply | tail -1)
CARDS=$(proot-distro login debian -- bash "$GUEST_STAGE/verify-cards.sh" --config /opt/haconfig 2>&1 | tail -1)
puller_report "023-stagep103" "$OUT | $CARDS" "$SELF_SHA"
echo "package 021 done"
