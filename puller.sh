#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix puller - runs every 15 min via termux-job-scheduler (job 9104).
# Fetches the package manifest from the public staging repo, verifies each
# package's sha256, applies each package exactly once, logs everything.
# It only ever downloads from that one repo. Packages are reviewed before
# they are staged. Undo: cancel job 9104 and delete ~/puller.
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main"
DIR="$HOME/puller"
mkdir -p "$DIR/applied" "$DIR/work"
LOG="$DIR/puller.log"
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 500 ]; then
  tail -n 200 "$LOG" > "$LOG.t" && mv "$LOG.t" "$LOG"
fi
exec >>"$LOG" 2>&1
echo "--- puller run $(date)"
MAN="$DIR/work/manifest.txt"
if ! curl -fsSL "$BASE/manifest.txt?t=$(date +%s)" -o "$MAN"; then
  echo "manifest fetch failed"
  exit 0
fi
while read -r tag id file sha; do
  [ "$tag" = "PKG" ] || continue
  [ -f "$DIR/applied/$id" ] && continue
  echo "new package: $id ($file)"
  if ! curl -fsSL "$BASE/$file" -o "$DIR/work/$file"; then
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
        ( cd "$DIR/work/x-$id" && PULLER_DIR="$DIR" PKG_ID="$id" bash apply.sh > "$DIR/work/$id.out" 2>&1 )
        echo "applied $id rc=$? - output in work/$id.out"
      else
        echo "extract or apply.sh missing for $id"
      fi
      ;;
    *.sh)
      PULLER_DIR="$DIR" PKG_ID="$id" bash "$DIR/work/$file" > "$DIR/work/$id.out" 2>&1
      echo "applied $id rc=$? - output in work/$id.out"
      ;;
    *)
      echo "unknown package type for $id - skipped"
      continue
      ;;
  esac
  touch "$DIR/applied/$id"
done < "$MAN"
echo "puller run done"
