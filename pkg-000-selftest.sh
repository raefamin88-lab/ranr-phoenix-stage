#!/data/data/com.termux/files/usr/bin/bash
# Package 000 - puller self-test. Places nothing, changes nothing.
# Posts one report to Home Assistant via the local webhook so Muse can
# confirm from his side that the puller is alive and packages flow.
curl -fsS -X POST "http://127.0.0.1:8123/api/webhook/ranr_puller_06d71d3a61f1c27e14a2376b" \
  -H 'Content-Type: application/json' \
  -d "{\"package\":\"000-selftest\",\"report\":\"Puller alive on the phone. Self-test package applied OK. Nothing was placed or changed by this package.\"}" \
  && echo "report posted to HA" || echo "report post FAILED"
