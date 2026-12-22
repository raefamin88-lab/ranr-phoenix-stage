#!/usr/bin/env bash
# RANR Home - Stage P - package P-1 - installer.            Run by the puller (or by Muse) ON the HA host.
#
#   bash apply.sh --check                 every check, changes NOTHING; last line RESULT: CHECK OK | REFUSED
#   bash apply.sh                         verify, back up, place, check HA's config, report
#   bash apply.sh --rollback              archive what this package placed, restore what it replaced
#   options: --config DIR   HA config dir (default /config)
#            --hass BIN     hass binary for check_config (default: hass on PATH, then /opt/havenv312/bin/hass)
#            --no-hass      there is no hass binary here: skip the config check (the report says SKIPPED;
#                           Muse then runs POST /api/config/core/check_config before any restart)
#
# What it never does: restart or reload Home Assistant, touch credentials, touch a file this package does
# not own, overwrite a file it did not place itself (it REFUSES), or delete anything (rollback ARCHIVES).
# One exception to "did not place itself", added in P-1.0.1: PACKAGE.json may list "supersedes": for a file,
# the sha256 of a KNOWN earlier version that someone else edited (the 22/12 13:57 cards.json). A file whose
# sha256 is exactly one of those is replaced, after a backup. Any other unknown content is still REFUSED.
# The HA config check compares errors BEFORE and AFTER, so an error that was already there is not blamed
# on this package; a NEW error undoes the install. (The check can take a few minutes on a phone host.)
# Exit: 0 ok / already installed / check ok;  1 refused or failed;  2 usage.
# The last output line is always `RESULT: ...` and is at most 255 characters (the puller's report limit).
set -u
umask 022

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_NAME="P-1"
PKG_VERSION="P-1.0.1"
PAYLOAD="$PKG_DIR/payload/config"
CONFIG="/config"
MODE="apply"
HASS_BIN=""
NO_HASS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --check|--dry-run) MODE="check" ;;
    --rollback) MODE="rollback" ;;
    --apply) MODE="apply" ;;
    --config) shift; CONFIG="${1:-}" ;;
    --hass) shift; HASS_BIN="${1:-}" ;;
    --no-hass) NO_HASS=1 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; echo "RESULT: REFUSED usage"; exit 2 ;;
  esac
  shift
done

result() { # result <exit> <text...>   (255 char cap)
  local code="$1"; shift
  local t="RESULT: $*"
  printf '%s\n' "${t:0:255}"
  exit "$code"
}
say() { printf '%s\n' "$*"; }
refuse() { say "REFUSED: $*"; result 1 "REFUSED $PKG_VERSION: $*"; }

[ -d "$CONFIG" ] || refuse "config dir not found: $CONFIG"
[ -f "$CONFIG/configuration.yaml" ] || refuse "no configuration.yaml in $CONFIG"
BACKUP_ROOT="$CONFIG/ranr_backup"
INSTALLED="$BACKUP_ROOT/$PKG_NAME.installed"      # lines: <relpath>\t<sha256>\t<created|updated>
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"                # UTC on purpose: the proot `date` is UTC anyway (19/12 lesson)
TMPS=""
cleanup() { for t in $TMPS; do rm -rf "$t" 2>/dev/null; done; }
trap cleanup EXIT

# ---- the file list comes from the shipped manifest, never from a directory walk
MANIFEST="$PKG_DIR/PACKAGE.json"
[ -f "$MANIFEST" ] || refuse "PACKAGE.json missing"
PY3=""
for c in python3 /opt/havenv312/bin/python3 /opt/havenv312/bin/python; do
  if command -v "$c" >/dev/null 2>&1; then PY3="$c"; break; fi
done
[ -n "$PY3" ] || refuse "no python3 found (needed to read PACKAGE.json)"
FILES="$("$PY3" - "$MANIFEST" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
owned = set(m.get("operator_owned", []))
for f in m["files"]:
    print(f["path"] + "\t" + f["sha256"] + "\t" + ("owned" if f["path"] in owned else "ours"))
PY
)" || refuse "PACKAGE.json unreadable"
[ -n "$FILES" ] || refuse "PACKAGE.json lists no files"
SUPERS="$("$PY3" - "$MANIFEST" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
for rel, shas in sorted((m.get("supersedes") or {}).items()):
    for h in shas:
        print(rel + "\t" + h)
PY
)" || refuse "PACKAGE.json unreadable (supersedes)"

rec_field() { # rec_field <rel> <col> : a column of the install record for <rel>, else empty
  [ -f "$INSTALLED" ] || return 0
  awk -F'\t' -v r="$1" -v c="$2" '$1==r {print $c}' "$INSTALLED"
}

# ------------------------------------------------------------------ rollback
if [ "$MODE" = "rollback" ]; then
  [ -f "$INSTALLED" ] || result 0 "NOTHING TO ROLL BACK $PKG_VERSION (no install record)"
  ARCH="$BACKUP_ROOT/$PKG_NAME-rolledback-$STAMP"
  LASTBK=""
  for d in $(ls -1d "$BACKUP_ROOT/$PKG_NAME-"[0-9]* 2>/dev/null | sort); do [ -f "$d/applied.ok" ] && LASTBK="$d"; done   # only apply runs that finished
  mkdir -p "$ARCH" || refuse "cannot create $ARCH"
  n_arch=0; n_rest=0
  # The last apply was an UPDATE (a record existed before it): undo exactly that update. Files it did not touch stay.
  # A repeat rollback then reaches the apply before it, and so on down to the first install, which is a full uninstall.
  if [ -n "$LASTBK" ] && [ -f "$LASTBK/record.before" ]; then
    for rel in $(cat "$LASTBK/created.list" 2>/dev/null); do
      if [ -e "$CONFIG/$rel" ]; then mkdir -p "$ARCH/$(dirname "$rel")" && mv "$CONFIG/$rel" "$ARCH/$rel" && n_arch=$((n_arch+1)); fi
    done
    for rel in $(cat "$LASTBK/updated.list" 2>/dev/null); do
      if [ -e "$CONFIG/$rel" ]; then mkdir -p "$ARCH/$(dirname "$rel")" && mv "$CONFIG/$rel" "$ARCH/$rel" && n_arch=$((n_arch+1)); fi
      if [ -f "$LASTBK/orig/$rel" ]; then mkdir -p "$(dirname "$CONFIG/$rel")" && cp "$LASTBK/orig/$rel" "$CONFIG/$rel" && n_rest=$((n_rest+1)); fi
    done
    mv "$INSTALLED" "$ARCH/$PKG_NAME.installed" && cp "$LASTBK/record.before" "$INSTALLED"
    mv "$LASTBK" "$BACKUP_ROOT/$PKG_NAME-undone-$STAMP"
    say "undid the last update: archived $n_arch file(s) to $ARCH; restored $n_rest earlier version(s); untouched files stayed"
    result 0 "ROLLED BACK $PKG_VERSION last update only: archived=$n_arch restored=$n_rest to=$ARCH restart=REQUIRED"
  fi
  while IFS=$'\t' read -r rel sha how; do
    [ -n "$rel" ] || continue
    dest="$CONFIG/$rel"
    if [ -e "$dest" ]; then
      mkdir -p "$ARCH/$(dirname "$rel")" && mv "$dest" "$ARCH/$rel" && n_arch=$((n_arch+1))
    fi
    if [ "$how" = "updated" ] && [ -n "$LASTBK" ] && [ -f "$LASTBK/orig/$rel" ]; then
      cp "$LASTBK/orig/$rel" "$dest" && n_rest=$((n_rest+1))
    fi
  done < "$INSTALLED"
  mv "$INSTALLED" "$ARCH/$PKG_NAME.installed"
  say "archived $n_arch file(s) to $ARCH; restored $n_rest original(s)"
  result 0 "ROLLED BACK $PKG_VERSION archived=$n_arch restored=$n_rest to=$ARCH restart=REQUIRED"
fi

# ------------------------------------------------------------------ preflight
say "== preflight: $PKG_NAME ($PKG_VERSION) into $CONFIG, mode=$MODE"

# 1. the shipped files are exactly what the manifest says
( cd "$PKG_DIR" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ) || refuse "SHA256SUMS does not verify (tampered or damaged package)"
while IFS=$'\t' read -r rel sha how; do
  [ -n "$rel" ] || continue
  got="$(sha256sum "$PAYLOAD/$rel" 2>/dev/null | cut -d' ' -f1)"
  [ "$got" = "$sha" ] || refuse "payload file differs from PACKAGE.json: $rel"
done <<< "$FILES"
say "ok: package files verify"

# 2. packages are enabled and live in packages/
grep -Eq '^[[:space:]]*packages:[[:space:]]*!include_dir_(named|merge_named)' "$CONFIG/configuration.yaml" \
  || refuse "configuration.yaml has no 'packages: !include_dir_named ...' line"
PKGDIR_NAME="$(grep -E '^[[:space:]]*packages:[[:space:]]*!include_dir_(named|merge_named)' "$CONFIG/configuration.yaml" | head -1 | awk '{print $NF}')"
[ "$PKGDIR_NAME" = "packages" ] || refuse "packages dir is '$PKGDIR_NAME', this package ships to packages/"
say "ok: packages are enabled"

# 3. what each file would do; a file that is not ours and differs is never overwritten
PLAN_NEW=0; PLAN_UPD=0; PLAN_SAME=0; PLAN_KEEP=0; PLAN_SUP=0
PLANFILE="$(mktemp)"; TMPS="$TMPS $PLANFILE"
while IFS=$'\t' read -r rel sha how; do
  [ -n "$rel" ] || continue
  dest="$CONFIG/$rel"
  if [ ! -e "$dest" ]; then
    printf '%s\tnew\n' "$rel" >> "$PLANFILE"; PLAN_NEW=$((PLAN_NEW+1))
  else
    have="$(sha256sum "$dest" | cut -d' ' -f1)"
    rec="$(rec_field "$rel" 2)"
    if [ "$have" = "$sha" ]; then
      printf '%s\tsame\n' "$rel" >> "$PLANFILE"; PLAN_SAME=$((PLAN_SAME+1))
    elif [ -n "$SUPERS" ] && printf '%s\n' "$SUPERS" | grep -qxF "$(printf '%s\t%s' "$rel" "$have")"; then
      printf '%s\tupdate\n' "$rel" >> "$PLANFILE"; PLAN_UPD=$((PLAN_UPD+1)); PLAN_SUP=$((PLAN_SUP+1))   # a known earlier version, edited by someone else
    elif [ "$how" = "owned" ] && [ -n "$rec" ]; then
      printf '%s\tkeep\n' "$rel" >> "$PLANFILE"; PLAN_KEEP=$((PLAN_KEEP+1))    # operator edited it after install (card pins)
    elif [ -n "$rec" ] && [ "$have" = "$rec" ]; then
      printf '%s\tupdate\n' "$rel" >> "$PLANFILE"; PLAN_UPD=$((PLAN_UPD+1))    # our own earlier version
    else
      refuse "$rel exists and is not ours (will not overwrite)"
    fi
  fi
done <<< "$FILES"
plan_of() { awk -F'\t' -v r="$1" '$1==r {print $2}' "$PLANFILE"; }

# 4. no name of ours is already defined somewhere else in the config
OURS_RE='(ranr_standin|ranr_fresh_|ranr_stamp_|ranr_spike|ranr-stage|ranr_stage_p1)'
HITS="$(grep -rlE "$OURS_RE" "$CONFIG" --include='*.yaml' --include='*.yml' 2>/dev/null \
        | grep -v "^$BACKUP_ROOT/" \
        | grep -vE "^$CONFIG/(packages/ranr_stage_p1\.yaml|blueprints/automation/ranr/freshness_stamp\.yaml|dashboards/ranr_stage\.yaml)$" || true)"
[ -z "$HITS" ] || refuse "names used by this package already appear in: $(echo "$HITS" | head -3 | tr '\n' ' ')"
say "ok: no name collisions; plan: new=$PLAN_NEW update=$PLAN_UPD (of which known-superseded=$PLAN_SUP) same=$PLAN_SAME keep=$PLAN_KEEP"

if [ "$PLAN_NEW" -eq 0 ] && [ "$PLAN_UPD" -eq 0 ]; then
  [ "$MODE" = "check" ] && result 0 "CHECK OK $PKG_VERSION already installed (nothing to change)"
  result 0 "ALREADY INSTALLED $PKG_VERSION same=$PLAN_SAME kept=$PLAN_KEEP restart=n/a"
fi

# ------------------------------------------------------------------ HA config check (before/after)
find_hass() {
  if [ -n "$HASS_BIN" ]; then echo "$HASS_BIN"; return; fi
  command -v hass 2>/dev/null && return
  [ -x /opt/havenv312/bin/hass ] && echo /opt/havenv312/bin/hass
  return 0
}
# run_check <dir> <outfile>: error lines only. 0 ran, 3 skipped (no hass binary / --no-hass)
run_check() {
  local dir="$1" outf="$2" bin
  : > "$outf"
  [ "$NO_HASS" -eq 1 ] && return 3
  bin="$(find_hass)"; [ -n "$bin" ] || return 3
  "$bin" --script check_config -c "$dir" 2>&1 | grep -E 'ERROR|Failed config|Invalid config|Error|invalid' \
     | sed -E 's#'"$dir"'#<cfg>#g; s/^[0-9: .,-]+//' | sort -u > "$outf"
  return 0
}
new_errors() { # new_errors <before> <after> : lines in <after> that were not in <before>
  comm -13 "$1" "$2"
}

# ------------------------------------------------------------------ --check: overlay copy, nothing in $CONFIG changes
if [ "$MODE" = "check" ]; then
  OV="$(mktemp -d)" || refuse "cannot make a scratch dir"; TMPS="$TMPS $OV"
  "$PY3" - "$CONFIG" "$OV" "$PAYLOAD" "$MANIFEST" <<'PY' || refuse "could not build the check overlay"
import json, os, sys
cfg, ov, payload, manifest = sys.argv[1:5]
files = [f["path"] for f in json.load(open(manifest))["files"]]
SKIP = {"ranr_backup", ".storage", "backups", ".cloud", "home-assistant.log", "home-assistant.log.1", "home-assistant.log.fault"}
for name in os.listdir(cfg):
    if name in SKIP or name.startswith("home-assistant_v2.db"):
        continue
    os.symlink(os.path.join(cfg, name), os.path.join(ov, name))
def realdir(parts):
    d = os.path.join(ov, *parts)
    if os.path.islink(d):
        tgt = os.readlink(d); os.unlink(d); os.makedirs(d)
        for n in os.listdir(tgt):
            os.symlink(os.path.join(tgt, n), os.path.join(d, n))
    else:
        os.makedirs(d, exist_ok=True)
for rel in files:
    parts = rel.split("/")
    for i in range(1, len(parts)):
        realdir(parts[:i])
    out = os.path.join(ov, rel)
    if os.path.lexists(out):
        os.unlink(out)
    with open(os.path.join(payload, rel), "rb") as a, open(out, "wb") as b:
        b.write(a.read())
PY
  B="$(mktemp)"; A="$(mktemp)"; TMPS="$TMPS $B $A"
  run_check "$CONFIG" "$B"; r1=$?
  if [ $r1 -eq 3 ]; then
    result 0 "CHECK OK $PKG_VERSION new=$PLAN_NEW update=$PLAN_UPD kept=$PLAN_KEEP config-check=SKIPPED(no hass here) restart=REQUIRED"
  fi
  run_check "$OV" "$A"
  NE="$(new_errors "$B" "$A")"
  if [ -n "$NE" ]; then say "$NE" | head -8; refuse "HA config check shows new errors with this package"; fi
  result 0 "CHECK OK $PKG_VERSION new=$PLAN_NEW update=$PLAN_UPD kept=$PLAN_KEEP config-check=OK(no new errors) restart=REQUIRED"
fi

# ------------------------------------------------------------------ apply
BASE="$(mktemp)"; AFTER="$(mktemp)"; TMPS="$TMPS $BASE $AFTER"
run_check "$CONFIG" "$BASE"; r1=$?                       # baseline BEFORE placing anything

BK="$BACKUP_ROOT/$PKG_NAME-$STAMP"
mkdir -p "$BK/orig" || refuse "cannot create the backup dir $BK"
[ -f "$INSTALLED" ] && cp "$INSTALLED" "$BK/record.before"      # rollback of an update puts this record back
NEWREC="$(mktemp)"; TMPS="$TMPS $NEWREC"
placed_new=""; placed_upd=""; ROLL=0
while IFS=$'\t' read -r rel sha how; do
  [ -n "$rel" ] || continue
  dest="$CONFIG/$rel"
  state="$(plan_of "$rel")"
  case "$state" in
    same) printf '%s\t%s\t%s\n' "$rel" "$sha" "$(rec_field "$rel" 3 | grep . || echo created)" >> "$NEWREC"; continue ;;
    keep) printf '%s\t%s\t%s\n' "$rel" "$(rec_field "$rel" 2)" "$(rec_field "$rel" 3 | grep . || echo created)" >> "$NEWREC"; continue ;;
  esac
  mkdir -p "$(dirname "$dest")" || { say "cannot create $(dirname "$dest")"; ROLL=1; break; }
  if [ "$state" = "update" ]; then
    mkdir -p "$BK/orig/$(dirname "$rel")" && cp "$dest" "$BK/orig/$rel"
    how2="updated"
  else
    how2="created"
  fi
  tmp="$dest.ranr-tmp.$$"
  if cp "$PAYLOAD/$rel" "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$dest"; then
    printf '%s\t%s\t%s\n' "$rel" "$sha" "$how2" >> "$NEWREC"
    if [ "$how2" = "created" ]; then placed_new="$placed_new $rel"; else placed_upd="$placed_upd $rel"; fi
  else
    rm -f "$tmp" 2>/dev/null; say "could not place $rel"; ROLL=1; break
  fi
done <<< "$FILES"

undo_placed() {   # archive what THIS run created, restore what it updated. Never rm an original.
  local a="$BACKUP_ROOT/$PKG_NAME-failed-$STAMP" rel; mkdir -p "$a"
  for rel in $placed_new; do [ -e "$CONFIG/$rel" ] && { mkdir -p "$a/$(dirname "$rel")"; mv "$CONFIG/$rel" "$a/$rel"; }; done
  for rel in $placed_upd; do [ -f "$BK/orig/$rel" ] && cp "$BK/orig/$rel" "$CONFIG/$rel"; done
}

if [ "$ROLL" = "1" ]; then
  undo_placed
  refuse "placing a file failed; this run was undone"
fi

CC="SKIPPED(no hass here)"
if [ $r1 -ne 3 ]; then
  run_check "$CONFIG" "$AFTER"
  NE="$(new_errors "$BASE" "$AFTER")"
  if [ -n "$NE" ]; then
    say "$NE" | head -8
    undo_placed
    refuse "HA config check shows new errors after placing; this run was undone"
  fi
  CC="OK(no new errors)"
fi

mkdir -p "$BACKUP_ROOT" && cp "$NEWREC" "$INSTALLED"
for r in $placed_new; do echo "$r"; done > "$BK/created.list"; for r in $placed_upd; do echo "$r"; done > "$BK/updated.list"
: > "$BK/applied.ok"
n_new="$(echo $placed_new | wc -w | tr -d ' ')"; n_upd="$(echo $placed_upd | wc -w | tr -d ' ')"
say "placed: new=$n_new updated=$n_upd; backup dir: $BK"
result 0 "INSTALLED $PKG_VERSION new=$n_new upd=$n_upd kept=$PLAN_KEEP config-check=$CC backup=$BK restart=REQUIRED (not done by this script)"
