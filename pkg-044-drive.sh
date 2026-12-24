#!/data/data/com.termux/files/usr/bin/bash
# Package 044 - connect the nightly backup's Drive copy, and make its file check honest.
# Why 036/039 failed: the rclone on this phone is a Debian binary. Run from Termux it cannot find its
# loader ("No such file or directory" though the file is there). Here it only ever runs inside proot.
# It replaces the drive script package 022 wrote (keeping the old one), adds 022's runner hook if it is
# missing, then asks for ONE "Allow" tap on the phone. The Drive key is written on the phone only:
# nothing secret is in this package or in its reports. Nothing is restarted. Self-contained.
# Source and notes: RANR repo, muse/workers/code/outbox/0041-drive-copy.md.
# In Termux on the phone:  bash ~/puller/work/pkg-044-drive.sh open      (bring the Allow page back)
#                          bash ~/puller/work/pkg-044-drive.sh again     (ask for a new one)
#                          bash ~/puller/work/pkg-044-drive.sh check
#                          bash ~/puller/work/pkg-044-drive.sh rollback  (undo)
exec < /dev/null        # the puller runs packages inside "while read": never eat its list
. "$HOME/puller/report.sh"
ID="044-drive"
SELF="$HOME/puller/work/pkg-044-drive.sh"
SELF_SHA=$(sha256sum "$SELF" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
RB="$ROOTFS/opt/haconfig/ranr_ha_backup"          # the host side of the guest's /config/ranr_ha_backup
GCONF=/opt/haconfig/ranr_ha_backup/rclone.conf    # the same file, as rclone sees it inside proot
RC=/opt/ranr-tools/rclone                         # inside proot
CONF="$RB/rclone.conf"
DRIVE="$RB/ha_backup_drive.sh"
RUNNER="$RB/ha_backup_runner.sh"
LOG="$HOME/rclone-auth.log"
PORT=53682
OLD_DRIVE_SHA="a04dc8a7a854ce047b0765c4503291b209fb7768da7e3c93bd01c84f7ac72fdc"
NEW_DRIVE_SHA="b2f3ed7e2f22b2dc2245dd96ff458e791066e25cdf96acbd7a823eac28f52457"
NOTE_ID="ranr-drive"

say() { puller_report "$ID" "$1" "$SELF_SHA"; }
stop() { say "STOP: $1; nothing changed"; exit 0; }
sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
hooked() { grep -q 'pkg-022 Drive copy hook' "$RUNNER" 2>/dev/null; }
connected() { [ -f "$CONF" ] && timeout 120 proot-distro login debian -- "$RC" lsd gdrive: --config "$GCONF" >/dev/null 2>&1; }

# the file given, with package 022's hook added after its anchor line
with_hook() {
  awk '{ print }
       $0 == "echo OK > $RB/last_verdict" {
         print "# --- pkg-022 Drive copy hook ---"
         print "DRIVE_SH=\"$(dirname \"$0\")/ha_backup_drive.sh\""
         print "[ -x \"$DRIVE_SH\" ] && \"$DRIVE_SH\" \"$D\" \"$nfiles\" >> \"$(dirname \"$0\")/drive.log\" 2>&1 || true"
       }' "$1"
}

# process ids of: "waiter" = our waiting copy of this script; "rclone" = any rclone authorize (ours or left over)
pids_of() {
  local d a is_rclone is_auth is_self is_wait
  for d in /proc/[0-9]*; do
    [ "${d#/proc/}" = "$$" ] && continue
    is_rclone=0 is_auth=0 is_self=0 is_wait=0
    { while IFS= read -r -d '' a; do
        case "$a" in authorize) is_auth=1 ;; wait) is_wait=1 ;; "$SELF") is_self=1 ;; esac
        case "${a##*/}" in rclone|rclone-bin) is_rclone=1 ;; esac
      done < "$d/cmdline"; } 2>/dev/null
    case "$1" in
      waiter) [ "$is_self$is_wait" = 11 ] && echo "${d#/proc/}" ;;
      rclone) [ "$is_rclone$is_auth" = 11 ] && echo "${d#/proc/}" ;;
    esac
  done
}

# the waiter goes first, so that it does not report the rclone we are about to stop
stop_auth() {
  local kind p
  for kind in waiter rclone; do
    p=$(pids_of $kind)
    [ -n "$p" ] || continue
    kill $p 2>/dev/null; sleep 2
    p=$(pids_of $kind)
    [ -n "$p" ] && kill -9 $p 2>/dev/null
  done
}

open_page() {   # $1 = address; sets PAGE_RC and NOTE_RC. A background app may be refused silently: always notify too.
  timeout 20 termux-open-url "$1" >/dev/null 2>&1; PAGE_RC=$?
  timeout 20 termux-notification --id "$NOTE_ID" --priority high --title "RANR: allow Drive backup" \
    --content "Tap, sign in to the house Google account, press Allow." \
    --action "termux-open-url '$1'" >/dev/null 2>&1; NOTE_RC=$?
}

page_url() { grep -ao "http://127.0.0.1:$PORT/auth?[^ ]*" "$LOG" 2>/dev/null | head -1; }

ask() {
  stop_auth
  curl -s -m 3 -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null
  [ $? -eq 7 ] || { say "STOP: something else holds port $PORT on the phone; no consent page started"; exit 0; }
  ( umask 077; : > "$LOG" ) && chmod 600 "$LOG"   # an older log may be open to others
  setsid nohup bash "$SELF" wait >/dev/null 2>&1 < /dev/null &
  local url="" i
  for i in $(seq 1 45); do
    sleep 1
    url=$(page_url)
    [ -n "$url" ] && break
  done
  if [ -z "$url" ]; then
    local why; why=$(tail -c 90 "$LOG" 2>/dev/null | tr '\n' ' ')
    stop_auth
    say "FAILED: rclone gave no consent page: $why"
    exit 0
  fi
  open_page "$url"
  say "TAP NEEDED on the Realme: press Allow for Drive. No page? Tap the RANR notice or run: bash ~/puller/work/pkg-044-drive.sh open (page=$PAGE_RC note=$NOTE_RC)"
}

# the detached part: waits (up to 12 h) for the tap, then writes the key and tests it
wait_for_tap() {
  umask 077
  timeout 43200 proot-distro login debian -- "$RC" authorize "drive" --auth-no-open-browser > "$LOG" 2>&1
  local rc=$? token
  token=$(sed -n '/^Paste the following into your remote machine/,/^<---End paste/p' "$LOG" | sed '1d;$d' | tr -d '\r\n')
  grep -av '_token' "$LOG" > "$LOG.clean"; mv "$LOG.clean" "$LOG"
  timeout 20 termux-notification-remove "$NOTE_ID" >/dev/null 2>&1
  case "$token" in
    "{"*'"refresh_token"'*"}") ;;
    *) say "NOT connected: the Allow step did not finish (rc=$rc). To try again: bash ~/puller/work/pkg-044-drive.sh again"; exit 0 ;;
  esac
  [ -f "$CONF" ] && mv "$CONF" "$CONF.off-$(date +%Y%m%d%H%M%S)"
  if ! printf '[gdrive]\ntype = drive\nscope = drive\ntoken = %s\n' "$token" > "$CONF.new" || ! chmod 600 "$CONF.new" || ! mv "$CONF.new" "$CONF"; then
    say "NOT connected: could not write the Drive key file"; exit 0
  fi
  if connected; then say "DRIVE CONNECTED. The first copy runs after the next 03:35 backup."
  else say "NOT working: the key is saved but Drive did not answer. Later run: bash ~/puller/work/pkg-044-drive.sh check"; fi
}

install_fix() {
  [ -d "$RB" ] || stop "no backup folder in the HA config"
  timeout 120 proot-distro login debian -- "$RC" version >/dev/null 2>&1 || stop "rclone does not run inside proot"
  local have; have=$(sum "$DRIVE")
  case "$have" in "$OLD_DRIVE_SHA"|"$NEW_DRIVE_SHA"|"") ;; *) stop "the drive script is not the one this package knows (${have:0:8})" ;; esac
  [ -f "$RUNNER" ] || stop "no backup runner script"
  hooked || [ "$(grep -cxF 'echo OK > $RB/last_verdict' "$RUNNER")" = 1 ] || stop "the backup runner has no single place for the Drive hook"

  if [ "$have" != "$NEW_DRIVE_SHA" ]; then
    [ -n "$have" ] && cp -p "$DRIVE" "$DRIVE.pre-044"
    cat > "$DRIVE.new" <<'RANR044EOF'
#!/bin/bash
# pkg-044 (replaces the script pkg-022 wrote): upload the night's validated backup folder to Drive and
# add what Drive itself lists to input_text.ha_backup_result. Args: $1=YYYYMMDD. The runner's file
# count ($2) is not used: it counts before it writes BACKUP-STATUS.txt.
# No-ops while the rclone config is absent.
RB=/config/ranr_ha_backup
RC=/opt/ranr-tools/rclone
CONF="$RB/rclone.conf"
D="$1"
[ -x "$RC" ] && [ -f "$CONF" ] || { echo "$(date) not configured - skipping" >> "$RB/drive.log"; exit 0; }
SRC="/opt/ha-backups/$D"
DST="gdrive:PhoenixBackups/$D"
TOK=$(cat "$RB/token" 2>/dev/null)
set_helper() {
  curl -s -m 20 -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
    -d "{\"entity_id\":\"input_text.ha_backup_result\",\"value\":\"$1\"}" \
    http://127.0.0.1:8123/api/services/input_text/set_value >/dev/null 2>&1
}
append_outcome() {
  CUR=$(curl -s -m 15 -H "Authorization: Bearer $TOK" http://127.0.0.1:8123/api/states/input_text.ha_backup_result 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin).get('state',''))" 2>/dev/null)
  case "$CUR" in *"Drive:"*) return 0;; esac
  case "$CUR" in *"OK, "*"validated"*) set_helper "$(echo "$CUR | $1" | cut -c1-250)";; esac
}
# the Drive key (rclone.conf and any kept copy of it) stays on the phone
"$RC" copy "$SRC" "$DST" --exclude '/ranr_ha_backup/rclone.conf*' --config "$CONF" --transfers 4 --checkers 8 --contimeout 30s --timeout 600s --retries 3 >> "$RB/drive.log" 2>&1
RC_RC=$?
WANT=$(mktemp) && HAVE=$(mktemp) || exit 1
(cd "$SRC" && find . -type f ! -path './ranr_ha_backup/rclone.conf*' | sed 's|^\./||' | LC_ALL=C sort) > "$WANT"
"$RC" lsf -R --files-only "$DST" --config "$CONF" 2>/dev/null | LC_ALL=C sort > "$HAVE"
LOCAL_N=$(wc -l < "$WANT")
MISSING=$(LC_ALL=C comm -23 "$WANT" "$HAVE" | wc -l)
rm -f "$WANT" "$HAVE"
if [ "$RC_RC" -eq 0 ] && [ "$LOCAL_N" -gt 0 ] && [ "$MISSING" -eq 0 ]; then
  echo "$(date) Drive OK $D files=$LOCAL_N" >> "$RB/drive.log"
  echo "OK $D $LOCAL_N" > "$RB/drive-status.txt"
  append_outcome "Drive: OK $LOCAL_N files listed"
else
  echo "$(date) Drive FAILED $D rc=$RC_RC local=$LOCAL_N missing=$MISSING" >> "$RB/drive.log"
  echo "FAIL $D rc=$RC_RC local=$LOCAL_N missing=$MISSING" > "$RB/drive-status.txt"
  append_outcome "Drive: FAILED rc=$RC_RC local=$LOCAL_N missing=$MISSING"
fi
RANR044EOF
    [ "$(sum "$DRIVE.new")" = "$NEW_DRIVE_SHA" ] || stop "the new drive script did not unpack right"
    chmod 755 "$DRIVE.new" && mv "$DRIVE.new" "$DRIVE" || { say "FAILED: could not place the drive script"; exit 1; }
  fi
  if ! hooked; then
    cp -p "$RUNNER" "$RUNNER.bak-044"
    with_hook "$RUNNER.bak-044" > "$RUNNER.new" && sh -n "$RUNNER.new" && chmod 755 "$RUNNER.new" && mv "$RUNNER.new" "$RUNNER" \
      || { say "FAILED: could not add the Drive hook; the runner is as it was"; exit 1; }
  fi
}

check() {
  local c=no h=no f=no last
  connected && c=yes
  hooked && h=yes
  [ "$(sum "$DRIVE")" = "$NEW_DRIVE_SHA" ] && f=yes
  last=$(head -1 "$RB/drive-status.txt" 2>/dev/null | cut -c1-60)
  say "CHECK connected=$c hook=$h count-fix=$f waiting=$([ -n "$(pids_of waiter)" ] && echo yes || echo no) last=[${last:-none yet}]"
}

rollback() {
  stop_auth
  timeout 20 termux-notification-remove "$NOTE_ID" >/dev/null 2>&1
  [ -f "$CONF" ] && mv "$CONF" "$CONF.off-$(date +%Y%m%d%H%M%S)"
  [ -f "$DRIVE.pre-044" ] && [ "$(sum "$DRIVE")" = "$NEW_DRIVE_SHA" ] && cp -p "$DRIVE.pre-044" "$DRIVE"
  if [ -f "$RUNNER.bak-044" ] && with_hook "$RUNNER.bak-044" | cmp -s - "$RUNNER"; then cp -p "$RUNNER.bak-044" "$RUNNER"; fi
  say "ROLLED BACK: old drive script back, key moved aside (not deleted), Drive copy off"
}

case "$1" in
  wait) wait_for_tap ;;
  check) check ;;
  rollback) rollback ;;
  open)
    URL=$(page_url)
    if [ -n "$URL" ] && [ -n "$(pids_of waiter)" ]; then open_page "$URL"; echo "opened (page=$PAGE_RC note=$NOTE_RC)"
    else say "Nothing is waiting for a tap. Run: bash ~/puller/work/pkg-044-drive.sh again"; fi ;;
  again) install_fix; ask ;;
  "")
    install_fix
    if connected; then say "OK Drive already connected; count check fixed, hook in"; else ask; fi ;;
  *) echo "modes: open | again | check | rollback" ;;
esac
echo "package 044 done"
