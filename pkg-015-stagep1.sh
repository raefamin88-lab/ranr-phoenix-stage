#!/data/data/com.termux/files/usr/bin/bash
# Package 015 - thin puller wrapper for Stage P package P-1 (staging
# dashboard). The payload was promoted by the main chat to this repo at
# stage-p1/ on branch MASTER, commit 9f2887bc (main head does not carry
# it - verified by listing both branches). Fetches are pinned to the
# commit sha, so the tree is immutable. The payload self-verifies
# (apply.sh refuses unless SHA256SUMS + PACKAGE.json hashes pass); this
# wrapper verifies again after download, runs --check INSIDE the proot
# (a config-check=SKIPPED result means the context is wrong - retried
# once with an explicit --hass path, never accepted), installs only on
# CHECK OK, and reports apply.sh's RESULT line verbatim. NO HA restart:
# the main chat runs the restart window and live verification.
. "$HOME/puller/report.sh"
REF="9f2887bcc8075ac46d8bc21f3e5bf44dbc8403d9"
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/$REF/stage-p1"
W="$HOME/puller/work/stage-p1"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-015-stagep1.sh" 2>/dev/null | cut -d' ' -f1)
FILES="SHA256SUMS PACKAGE.json apply.sh verify-cards.sh README.md GLASS-TOKENS.md SPIKE-CHECKLIST.md payload/config/blueprints/automation/ranr/freshness_stamp.yaml payload/config/custom_templates/ranr_fresh.jinja payload/config/dashboards/ranr_stage.yaml payload/config/packages/ranr_stage_p1.yaml payload/config/www/ranr/cards.json payload/config/www/ranr/ranr-stage-cards.js"

rm -rf "$W"; mkdir -p "$W"
FAIL=""
for f in $FILES; do
  mkdir -p "$W/$(dirname "$f")"
  curl -fsSL "$BASE/$f?t=$(date +%s)" -o "$W/$f" 2>/dev/null || FAIL="$FAIL $f"
done
if [ -n "$FAIL" ]; then
  puller_report "015-stagep1" "ABORTED: download failed for:$FAIL - nothing installed." "$SELF_SHA"
  exit 0
fi
if ! ( cd "$W" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ); then
  puller_report "015-stagep1" "ABORTED: SHA256SUMS does not verify after download - nothing installed." "$SELF_SHA"
  exit 0
fi

# place the tree inside the proot at guest path /opt/stage-p1
rm -rf "$ROOTFS/opt/stage-p1"
cp -r "$W" "$ROOTFS/opt/stage-p1"
chmod -R a+rX "$ROOTFS/opt/stage-p1" 2>/dev/null

in_proot() { proot-distro login debian -- bash -c "$1" 2>&1; }
CHK=$(in_proot "bash /opt/stage-p1/apply.sh --check --config /opt/haconfig")
CRES=$(printf '%s\n' "$CHK" | grep '^RESULT: ' | tail -1)
case "$CRES" in
  *SKIPPED*)
    CHK=$(in_proot "bash /opt/stage-p1/apply.sh --check --config /opt/haconfig --hass /opt/havenv312/bin/hass")
    CRES=$(printf '%s\n' "$CHK" | grep '^RESULT: ' | tail -1)
    HASSARG="--hass /opt/havenv312/bin/hass"
    ;;
  *) HASSARG="";;
esac
case "$CRES" in
  "RESULT: CHECK OK"*) ;;
  *)
    puller_report "015-stagep1" "STOP (check): ${CRES:-no RESULT line from apply.sh --check}" "$SELF_SHA"
    exit 0
    ;;
esac

APP=$(in_proot "bash /opt/stage-p1/apply.sh --config /opt/haconfig $HASSARG")
ARES=$(printf '%s\n' "$APP" | grep '^RESULT: ' | tail -1)
puller_report "015-stagep1" "${ARES:-apply.sh produced no RESULT line}" "$SELF_SHA"
echo "package 015 done"
