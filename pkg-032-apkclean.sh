#!/data/data/com.termux/files/usr/bin/bash
# Package 032 - remove the wrong release-signed Termux:API APK from
# the phone's download folders so it can never be installed by
# accident (main chat owed item O12). Touches ONLY files whose name
# matches Termux:API APK patterns. Reports each copy found and what
# was done; reports NONE FOUND loudly if there are none.
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-032-apkclean.sh" 2>/dev/null | cut -d' ' -f1)
FOUND=""
for DIR in "$HOME/downloads" "$HOME/Downloads" "/sdcard/Download" "/sdcard/Downloads"; do
  [ -d "$DIR" ] || continue
  for F in "$DIR"/*[Tt]ermux*[Aa]pi*.apk "$DIR"/*[Tt]ermux-[Aa]pi*.apk; do
    [ -f "$F" ] || continue
    SZ=$(stat -c %s "$F" 2>/dev/null)
    rm -f "$F"
    if [ -f "$F" ]; then ACT="DELETE-FAILED"; else ACT="deleted"; fi
    FOUND="${FOUND}[$DIR/$(basename "$F") ${SZ}B $ACT] "
  done
done
if [ -z "$FOUND" ]; then
  puller_report "032-apkclean" "NONE FOUND: no Termux:API APK in ~/downloads or /sdcard/Download" "$SELF_SHA"
else
  puller_report "032-apkclean" "removed wrong-signed Termux:API apk: $FOUND" "$SELF_SHA"
fi
echo "package 032 done"
