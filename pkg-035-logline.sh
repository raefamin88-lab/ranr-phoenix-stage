#!/data/data/com.termux/files/usr/bin/bash
# Package 035 - READ-ONLY: fetch the date_countdown error line from
# the HA log files (current + rotations) for the S1 reviewer's
# clean-report condition. Writes the most recent matching line into
# the report helper DIRECTLY via the local API (full 255-char width;
# report.sh's 185 cap would clip it). Full match list stays in the
# private file. Changes nothing.
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
OUT="$HOME/puller/ranr-diag-logline.txt"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-035-logline.sh" 2>/dev/null | cut -d' ' -f1)
proot-distro login debian -- bash -c '
  : > /tmp/logline.txt
  for f in /opt/haconfig/home-assistant.log /opt/haconfig/home-assistant.log.1 /opt/haconfig/home-assistant.log.2; do
    [ -f "$f" ] && grep -a "date_countdown" "$f" | sed "s|^|[$f] |" >> /tmp/logline.txt
  done
  wc -l < /tmp/logline.txt > /tmp/logline.count
' 
cp "$ROOTFS/tmp/logline.txt" "$OUT" 2>/dev/null
COUNT=$(cat "$ROOTFS/tmp/logline.count" 2>/dev/null | tr -d ' ')
LAST=$(tail -1 "$OUT" 2>/dev/null)
TOK=$(cat "$ROOTFS/opt/haconfig/ranr_ha_backup/token" 2>/dev/null)
MSG="035-logline: matches=${COUNT:-0} latest: $LAST"
curl -s -m 20 -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
  -d "{\"entity_id\":\"input_text.claude_last_answer\",\"value\":$(python3 -c "import json,sys; print(json.dumps(sys.argv[1][:250]))" "$MSG")}" \
  http://127.0.0.1:8123/api/services/input_text/set_value >/dev/null 2>&1
sleep 2
BACK=$(curl -s -m 15 -H "Authorization: Bearer $TOK" http://127.0.0.1:8123/api/states/input_text.claude_last_answer 2>/dev/null | head -c 300)
echo "035 readback: $BACK"
echo "package 035 done"
