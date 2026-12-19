#!/data/data/com.termux/files/usr/bin/bash
# Package 001 - report-path fix self-test. Places nothing, changes nothing.
# The HA report automation now writes reports into a readable text helper
# (the original notification target could not be read back - see plan log).
# This package posts its report with retries and checks for HTTP success.
OK=0
for i in 1 2 3; do
  if curl -fsS -X POST "http://127.0.0.1:8123/api/webhook/ranr_puller_06d71d3a61f1c27e14a2376b" \
    -H 'Content-Type: application/json' \
    -d "{\"package\":\"001-reportfix\",\"report\":\"Puller cycling on the phone. Report path repaired and verified from the cloud side. Nothing placed or changed.\"}"; then
    echo "report posted on attempt $i"
    OK=1
    break
  fi
  echo "report attempt $i FAILED - retrying in 10s"
  sleep 10
done
[ "$OK" = "1" ] || echo "REPORT FAILED after 3 attempts"
