#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 078-pullerlock: the puller runs one at a time (Duet's W6 on pkg-077).
# Replaces ~/puller/puller.sh only, and only if it is the copy this package knows. The old one is kept beside it.
# Install proves flock and the time limit work on this phone before it touches anything. Restarts nothing.
# Rollback needs only the kept copy and sha256sum: not flock, not timeout, not the report helper. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0086-puller-lock-r2.md.
# In Termux on the phone:  bash ~/puller/work/pkg-078-pullerlock.sh [check|rollback]
{
[ -f "$HOME/puller/report.sh" ] && . "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-078-pullerlock.sh" 2>/dev/null | cut -d' ' -f1)
CUR="$HOME/puller/puller.sh"
KEEP="$HOME/puller/puller.sh.pre-078"
TMP="$CUR.078.$$"
LOG="$HOME/puller/puller.log"
SINCE="$HOME/puller/puller.lock.since"          # "<start> dd/mm HH:MM" of the last run that had the lock
MARK="$HOME/puller/puller.lock.installed"       # when this package put the new puller in
OLD_SHA="2f9423de3c9b33d2f5b8786134394b08366d6ce626d2f544a71ab0f6595056d6"
NEW_SHA="d529ebe044acbe6104ad9efc3e80253e9585393abe4a374073400e8cd0bf9aa1"
sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
say() {
  if type -t puller_report >/dev/null; then puller_report "078-pullerlock" "$1" "$SELF_SHA"
  else echo "report: no report helper here: 078-pullerlock $1"; fi
}
aside() { [ -f "$SINCE" ] && mv -f "$SINCE" "$SINCE.old"; }
stop() { say "$1"; exit "${2:-0}"; }
# the copy is made beside the target and renamed over it: a puller that is running keeps reading its old file
put() { cp -p "$1" "$TMP" && chmod u+x "$TMP" && mv "$TMP" "$2"; }
case "$1" in ""|check|rollback) ;; *) echo "unknown word: $1"; exit 2 ;; esac
# Rollback comes first and takes no lock: it is what you reach for when flock or timeout is the thing that broke.
if [ "$1" = "rollback" ]; then
  if [ "$(sum "$CUR")" = "$OLD_SHA" ]; then aside; stop "ROLLED BACK already: puller.sh is the old one; nothing changed"; fi
  [ "$(sum "$KEEP")" = "$OLD_SHA" ] || stop "STOP: no kept copy to put back; nothing changed" 1
  put "$KEEP" "$CUR" && [ "$(sum "$CUR")" = "$OLD_SHA" ] || stop "FAILED: could not put the old puller.sh back" 1
  aside
  stop "ROLLED BACK: the old puller.sh is back"
fi

# the puller that brings this package has no lock yet, so this package may be started twice: one at a time
ONE="$HOME/puller/work/078-pullerlock.lock"
exec 8>>"$ONE"
flock -w 120 8
GOT=$?
# proof that flock holds here: while we hold the lock, a second open of the same file must be refused (1)
flock_holds() {
  [ "$GOT" = 0 ] || return 1
  ( exec 6>>"$ONE" && flock -n 6 )
  [ $? = 1 ]
}

if [ "$1" = "check" ]; then
  HAVE=$(sum "$CUR")
  if [ -x "$CUR" ]; then X=yes; else X=NO; fi
  if flock_holds; then F=holds; else F=BROKEN; fi
  if [ "$(sum "$KEEP")" = "$OLD_SHA" ]; then K=original; else K=none; fi
  AT=$(cat "$MARK" 2>/dev/null)
  case "$AT" in *[!0-9]*) AT= ;; esac
  # a line counts only if the run that wrote it started after this install
  since_install() {
    local stamp
    [ -n "$AT" ] || return 1
    for stamp in $(grep -E "$1[0-9]+\$" "$LOG" 2>/dev/null | grep -oE '[0-9]+$'); do
      [ "$stamp" -ge "$AT" ] && return 0
    done
    return 1
  }
  STAMP= WHEN=
  read -r STAMP WHEN 2>/dev/null < "$SINCE"
  case "$STAMP" in *[!0-9]*) STAMP= ;; esac
  if [ -n "$AT" ] && [ -n "$STAMP" ] && [ "$STAMP" -ge "$AT" ]; then NEWLOCK=yes; else NEWLOCK=no WHEN=; fi
  REST="exec=$X flock=$F kept=$K last-locked-run=${WHEN:-none-yet}"
  case "$HAVE" in
    "$NEW_SHA")
      [ "$X" = yes ] || stop "CHECK BAD puller=locked $REST" 1
      [ -n "$AT" ] || stop "CHECK BAD puller=locked install-time=missing $REST" 1
      if since_install '^WARNING: flock failed .* run=' && since_install '^puller run done unlocked='; then
        stop "CHECK UNLOCKED delivery=working lock=none puller=locked $REST" 1
      fi
      [ "$F" = holds ] || stop "CHECK BAD puller=locked $REST" 1
      if [ "$NEWLOCK" = yes ] && since_install '^puller run done locked='; then stop "CHECK OK puller=locked $REST"; fi
      stop "CHECK WAITING puller=locked $REST" ;;
    "$OLD_SHA") stop "CHECK NOT-INSTALLED puller=original $REST" ;;
    *) stop "CHECK DRIFT puller=${HAVE:0:8} $REST" 1 ;;
  esac
fi

command -v flock >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || stop "STOP: no flock or no timeout here; nothing changed" 1
flock_holds || stop "STOP: flock does not hold on this phone (or another run of this package is stuck); nothing changed"
# the puller runs every package under this limit: if the command is broken, packages would be marked done unrun
timeout -k 30 2400 true
RUNS=$?
timeout -k 30 1 sleep 5
CUTS=$?
[ "$RUNS" = 0 ] && [ "$CUTS" = 124 ] || stop "STOP: timeout does not work here (run=$RUNS cut=$CUTS); nothing changed" 1

HAVE=$(sum "$CUR")
[ "$HAVE" = "$NEW_SHA" ] && stop "OK already in; nothing changed"
[ "$HAVE" = "$OLD_SHA" ] || stop "STOP: puller.sh here is not the one this package knows (${HAVE:0:8}); nothing changed"
[ "$(sum "$KEEP")" = "$OLD_SHA" ] || put "$CUR" "$KEEP"
[ "$(sum "$KEEP")" = "$OLD_SHA" ] || stop "STOP: could not keep a copy of the old puller.sh; nothing changed" 1
# a lock stamp from an earlier install must not count, and check needs to know when this one happened
aside
date +%s > "$MARK" || stop "STOP: could not note the install time; nothing changed" 1
# cp first so the new file has the old one's mode, then fill it
cp -p "$CUR" "$TMP" && cat > "$TMP" <<'RANR_EOF'
#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix puller - runs every 15 min via termux-job-scheduler (job 9104).
# Fetches the package manifest from the public staging repo, verifies each
# package's sha256, applies each package exactly once, logs everything.
# It only ever downloads from that one repo. Packages are reviewed before
# they are staged. Undo: cancel job 9104 and delete ~/puller.
# ONE RUN AT A TIME (pkg-078): a second run leaves at once. Only this script holds the lock. Every package is
# started with it closed (9>&-), so nothing a package leaves running can keep it. A hung run is bounded:
# 5 minutes a download, 40 minutes a package. The kernel drops the lock when this script ends, however it ends.
# Each run is stamped with its start time, on the lock and on its "done" line, so the pkg-078 check can tell
# that THIS install's puller ran and finished, and whether it had the lock.
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main"
DIR="$HOME/puller"
mkdir -p "$DIR/applied" "$DIR/work"
RUN=$(date +%s)
LOG="$DIR/puller.log"
exec 9>>"$DIR/puller.lock"
flock -n 9
LOCK=$?
if [ "$LOCK" = 1 ]; then
  echo "--- puller run $(date) skipped: another run has been going since $(cut -d' ' -f2- "$DIR/puller.lock.since" 2>/dev/null)" >> "$LOG"
  exit 0
fi
# any other failure means flock itself is broken: run anyway, or nothing could ever be delivered to fix it
[ "$LOCK" = 0 ] && echo "$RUN $(date '+%d/%m %H:%M')" > "$DIR/puller.lock.since"
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 500 ]; then
  tail -n 200 "$LOG" > "$LOG.t" && mv "$LOG.t" "$LOG"
fi
exec >>"$LOG" 2>&1
echo "--- puller run $(date)"
[ "$LOCK" = 0 ] || echo "WARNING: flock failed (rc=$LOCK) - this run has no lock run=$RUN"
GET="curl -fsSL --connect-timeout 30 --max-time 300"
CAP="timeout -k 30 2400"
finished() {  # finished <id> <rc>
  echo "applied $1 rc=$2 - output in work/$1.out"
  case "$2" in 124|137) echo "TIMEOUT $1 (rc=$2) - it was cut off and may be half done" ;; esac
}
MAN="$DIR/work/manifest.txt"
if ! $GET "$BASE/manifest.txt?t=$(date +%s)" -o "$MAN"; then
  echo "manifest fetch failed"
  exit 0
fi
while read -r tag id file sha; do
  [ "$tag" = "PKG" ] || continue
  [ -f "$DIR/applied/$id" ] && continue
  echo "new package: $id ($file)"
  if ! $GET "$BASE/$file" -o "$DIR/work/$file"; then
    echo "download failed for $id"
    continue
  fi
  GOT=$(sha256sum "$DIR/work/$file" | cut -d' ' -f1)
  if [ "$GOT" != "$sha" ]; then
    echo "SHA MISMATCH $id got=$GOT want=$sha - skipped"
    continue
  fi
  case "$file" in
    *.tar.gz)
      rm -rf "$DIR/work/x-$id"
      mkdir -p "$DIR/work/x-$id"
      if tar -xzf "$DIR/work/$file" -C "$DIR/work/x-$id" && [ -f "$DIR/work/x-$id/apply.sh" ]; then
        ( cd "$DIR/work/x-$id" && PULLER_DIR="$DIR" PKG_ID="$id" $CAP bash apply.sh > "$DIR/work/$id.out" 2>&1 9>&- )
        finished "$id" $?
      else
        echo "extract or apply.sh missing for $id"
      fi
      ;;
    *.sh)
      PULLER_DIR="$DIR" PKG_ID="$id" $CAP bash "$DIR/work/$file" > "$DIR/work/$id.out" 2>&1 9>&-
      finished "$id" $?
      ;;
    *)
      echo "unknown package type for $id - skipped"
      continue
      ;;
  esac
  touch "$DIR/applied/$id"
done < "$MAN"
if [ "$LOCK" = 0 ]; then HOW=locked; else HOW=unlocked; fi
echo "puller run done $HOW=$RUN"
RANR_EOF
[ "$(sum "$TMP")" = "$NEW_SHA" ] && bash -n "$TMP" && chmod u+x "$TMP" || stop "STOP: the new puller.sh did not unpack right; nothing changed" 1
if ! mv "$TMP" "$CUR" || [ "$(sum "$CUR")" != "$NEW_SHA" ] || [ ! -x "$CUR" ]; then
  put "$KEEP" "$CUR"
  stop "FAILED: could not place the new puller.sh; old one kept" 1
fi
say "OK puller lock in; old copy kept; it works from the next puller run"
echo "package 078-pullerlock done"
exit 0
}
