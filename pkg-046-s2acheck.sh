#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 046-s2acheck: runs package 042's own after-restart check, once, through the puller.
# Changes nothing in Home Assistant. No restart. The check reports itself, as 042-s2afix.
# Publish only AFTER 042 is installed and Home Assistant has been restarted.
# Source and notes: RANR repo, muse/workers/code/outbox/0048-s2a-check.md.
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-046-s2acheck.sh" 2>/dev/null | cut -d' ' -f1)
PKG="$HOME/puller/work/pkg-042-s2afix.sh"
WANT=70356a9b5d09268a3428e02dc7afdbceb6f2e342d98a5045ea75093ec3c2c9d5
GOT=$(sha256sum "$PKG" 2>/dev/null | cut -d' ' -f1)
if [ "$GOT" != "$WANT" ]; then
  puller_report "046-s2acheck" "S2A CHECK STOP: package 042's file on the phone is missing or changed; nothing run" "$SELF_SHA"
  exit 1
fi
bash "$PKG" check
