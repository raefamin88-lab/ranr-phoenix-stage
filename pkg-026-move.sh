#!/data/data/com.termux/files/usr/bin/bash
# Package 026 - MOVE ONLY (Raef's tap, 23 Dec 20:21): take pkg-025's
# report out of HA's public www folder (served at /local/ with no
# login, including over the remote address). Content kept intact.
# No config changes, no restarts, no re-run of 025.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
SRC="$ROOTFS/opt/haconfig/www/ranr-diag-z2mgaps.txt"
DST="$HOME/puller/ranr-diag-z2mgaps.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-026-move.sh" 2>/dev/null | cut -d' ' -f1)
TOK=$(cat "$ROOTFS/opt/haconfig/ranr_ha_backup/token" 2>/dev/null)

if [ ! -f "$SRC" ]; then
  puller_report "026-move" "source already absent from www (nothing to move); dst exists: $([ -f "$DST" ] && echo yes || echo no)" "$SELF_SHA"; exit 0
fi
SHA_BEFORE=$(sha256sum "$SRC" | cut -d' ' -f1)
mv "$SRC" "$DST"
SHA_AFTER=$(sha256sum "$DST" 2>/dev/null | cut -d' ' -f1)
INTACT="sha-match" ; [ "$SHA_BEFORE" = "$SHA_AFTER" ] || INTACT="SHA-MISMATCH"
CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "http://127.0.0.1:8123/local/ranr-diag-z2mgaps.txt" ${TOK:+-H "Authorization: Bearer $TOK"} 2>/dev/null)
puller_report "026-move" "025 report moved out of public www -> Termux home puller/ at $(date '+%H:%M'); content $INTACT; /local now HTTP $CODE" "$SELF_SHA"
echo "package 026 done"
