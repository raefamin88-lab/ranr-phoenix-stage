#!/data/data/com.termux/files/usr/bin/bash
# Package 019 - Stage P package P-1.0.1 install (thin puller wrapper).
# Payload promoted into this repo at stage-p101/ from RANR PR #1348
# (head 96ad6741); payload hashes verified vs PACKAGE.json at promotion.
# Chain of trust: manifest pins this script; this script pins
# SHA256SUMS (below); SHA256SUMS pins every other file; apply.sh
# self-verifies again before installing. apply.sh never restarts HA -
# this package does the restart (per the install spec) and confirms
# the API is back before reporting.
export SVDIR=$PREFIX/var/service
export LOGDIR=$PREFIX/var/log
. "$HOME/puller/report.sh"
RAW="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main/stage-p101"
SUMS_SHA="3280820fbdea2fced0f53c0de13a5a8f71da929649d244d657e6c934cf297675"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
STAGE="$HOME/puller/work/stage-p101"
GUEST_STAGE="/opt/stage-p101"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-019-stagep101.sh" 2>/dev/null | cut -d' ' -f1)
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
  puller_report "019-stagep101" "ABORT: a download failed; nothing installed" "$SELF_SHA"; exit 1
fi
GOT=$(sha256sum "$STAGE/SHA256SUMS" | cut -d' ' -f1)
if [ "$GOT" != "$SUMS_SHA" ]; then
  puller_report "019-stagep101" "ABORT: SHA256SUMS hash mismatch ($GOT); nothing installed" "$SELF_SHA"; exit 1
fi
if ! (cd "$STAGE" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  puller_report "019-stagep101" "ABORT: file hash mismatch vs SHA256SUMS; nothing installed" "$SELF_SHA"; exit 1
fi

# stage into the proot at /opt/stage-p101
rm -rf "$ROOTFS$GUEST_STAGE"; mkdir -p "$ROOTFS$GUEST_STAGE"
cp -a "$STAGE/." "$ROOTFS$GUEST_STAGE/"

run_apply() { proot-distro login debian -- bash "$GUEST_STAGE/apply.sh" "$@" --config /opt/haconfig 2>&1; }
CHECK=$(run_apply --check | tail -1)
case "$CHECK" in *"SKIPPED(no hass here)"*)
  CHECK=$(proot-distro login debian -- bash "$GUEST_STAGE/apply.sh" --check --config /opt/haconfig --hass /opt/havenv312/bin/hass 2>&1 | tail -1);;
esac
case "$CHECK" in
  *"RESULT: CHECK OK"*) ;;
  *) puller_report "019-stagep101" "CHECK not OK, install skipped: $CHECK" "$SELF_SHA"; exit 1;;
esac

OUT=$(run_apply | tail -1)
CARDS=$(proot-distro login debian -- bash "$GUEST_STAGE/verify-cards.sh" --config /opt/haconfig 2>&1 | tail -1)
RESTART="not-needed"
case "$OUT" in
  *"restart=REQUIRED"*)
    sv restart ha 2>/dev/null
    RESTART="api-down-after-240s"
    for i in $(seq 1 24); do
      c=$(curl -s -o /dev/null -w '%{http_code}' -m 8 "http://127.0.0.1:8123/" 2>/dev/null)
      if [ "$c" = "200" ] || [ "$c" = "401" ] || [ "$c" = "302" ]; then RESTART="api-up($c) after $((i * 10))s"; break; fi
      sleep 10
    done;;
esac
MSG="$OUT | $CARDS | ha-restart: $RESTART"
puller_report "019-stagep101" "$MSG" "$SELF_SHA"
echo "package 019 done"
