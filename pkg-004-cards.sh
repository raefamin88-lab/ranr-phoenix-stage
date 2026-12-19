#!/data/data/com.termux/files/usr/bin/bash
# Package 004 - place the 3 recovered dashboard card files into HA's www/:
#   glass-kit.js, hg-v2.js  ->  www/glass/
#   pc-card-v3.js           ->  www/pc-v3/
# Each file is sha256-verified against the values below before placement.
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
WWW="$ROOTFS/opt/haconfig/www"
WORK="$HOME/puller/work/cards"
. "$HOME/puller/report.sh"
mkdir -p "$WWW/glass" "$WWW/pc-v3" "$WORK"
FAIL=""
place() {
  f="$1"; dest="$2"; sha="$3"
  if ! curl -fsSL "$BASE/cards/$f" -o "$WORK/$f"; then FAIL="$FAIL $f-download"; return; fi
  GOT=$(sha256sum "$WORK/$f" | cut -d' ' -f1)
  if [ "$GOT" != "$sha" ]; then FAIL="$FAIL $f-sha"; return; fi
  cp "$WORK/$f" "$WWW/$dest" && chmod 644 "$WWW/$dest" || FAIL="$FAIL $f-copy"
}
place glass-kit.js  glass/glass-kit.js  2cfb46d540d3597440416d47f2f11a6bc66aef21f4bfaf60b7ec23e4563158c3
place pc-card-v3.js pc-v3/pc-card-v3.js 8ae5e15aec7ac9a47758a85ee41afb283a613faf3ef9c4f70e6dd15adc648072
# hg-v2.js is 1.1 MB - it travels in parts and is reassembled here;
# the whole-file sha256 check below is what makes that safe.
HGOK=1
: > "$WORK/hg-v2.js"
for p in 00 01 02 03 04 05 06 07 08 09 10 11 12 13; do
  curl -fsSL "$BASE/cards/hg-v2.js.part$p" -o "$WORK/hg-v2.js.part$p" || HGOK=0
  cat "$WORK/hg-v2.js.part$p" >> "$WORK/hg-v2.js" || HGOK=0
done
HGGOT=$(sha256sum "$WORK/hg-v2.js" | cut -d' ' -f1)
if [ "$HGOK" = "1" ] && [ "$HGGOT" = "cbde224662326ffe094b663207e74212d4be78c37d074917db0d67fa3896b34b" ]; then
  cp "$WORK/hg-v2.js" "$WWW/glass/hg-v2.js" && chmod 644 "$WWW/glass/hg-v2.js" || FAIL="$FAIL hg-v2-copy"
else
  FAIL="$FAIL hg-v2-sha"
fi
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-004-cards.sh" 2>/dev/null | cut -d' ' -f1)
if [ -z "$FAIL" ]; then
  puller_report "004-cards" "3 card files placed in www (glass x2, pc-v3 x1), sha-verified." "${SELF_SHA:-self}"
else
  puller_report "004-cards" "FAILED:$FAIL" "${SELF_SHA:-self}"
fi
echo "package 004 done fail=[$FAIL]"
