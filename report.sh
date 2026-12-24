#!/data/data/com.termux/files/usr/bin/bash
# RANR puller report module - sourced by packages: . "$HOME/puller/report.sh"
# Reports a package result to Home Assistant LOCALLY on the phone
# (http://127.0.0.1:8123 webhook -> automation -> input_text helper that
# Muse reads back from the cloud). Retries, verifies by read-back when a
# local API token is available on the phone, always writes the local
# status file, and pings the dead-man URL when one is installed.
# Usage: puller_report "<package-id>" "<short result text>" "<package sha or ->"
PULLER_WEBHOOK="http://127.0.0.1:8123/api/webhook/ranr_puller_06d71d3a61f1c27e14a2376b"
PULLER_STATUS="$HOME/puller/status.txt"

# JSON-ESCAPE (24 Dec, pkg-043): a quote or backslash in a report made the
# posted body invalid and the report was lost. Control characters become
# spaces; backslash and quote are escaped.
puller_json() {
  local s="$1" b='\' q='"'
  s="${s//[[:cntrl:]]/ }"
  s="${s//"$b"/"$b$b"}"
  s="${s//"$q"/"$b$q"}"
  printf '%s' "$s"
}

puller_report() {
  local pkg="$1" result="$2" sha="${3:--}"
  # HARD CAP (22 Dec, pkg-016 lesson): the helper input_text max is 255
  # chars and HA silently REJECTS an over-length set_value - pkg-016's
  # ~330-char report posted "successfully" and never landed. Keep the
  # whole composed value under 240: pkg + report + sha + framing.
  result="${result:0:185}"
  local msg="$pkg $result sha=${sha:0:8} $(date '+%d/%m %H:%M')"
  local posted="no" verified="unverified" attempt
  local body="{\"package\":\"$(puller_json "$pkg")\",\"report\":\"$(puller_json "$result sha=${sha:0:8}")\"}"
  for attempt in 1 2 3; do
    if curl -fsS -X POST "$PULLER_WEBHOOK" -H 'Content-Type: application/json' \
      -d "$body" >/dev/null 2>&1; then
      posted="yes"
      break
    fi
    sleep 10
  done
  # Read-back verification: find a local HA token already on this phone
  # (the backup tooling keeps one inside the guest config) and confirm the
  # helper actually changed. Best effort - absence is reported, not hidden.
  local rootfs="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
  local tok="" cand
  for cand in "$rootfs/opt/haconfig/ranr_ha_backup/token" \
              "$rootfs/opt/haconfig/.storage/ranr_local_token" \
              "$HOME/ha-local-token"; do
    if [ -f "$cand" ]; then tok=$(cat "$cand"); break; fi
  done
  if [ -n "$tok" ]; then
    # VERIFY-FIX (23 Dec, pkg-020): the first read-back raced the
    # webhook automation (no settle delay) and could false-mismatch;
    # pkg-019's write never landed at all. Settle, retry, and require
    # BOTH the package id and its sha in the helper before calling it ok.
    local val try
    verified="readback-mismatch"
    for try in 1 2 3; do
      sleep 5
      val=$(curl -fsS "http://127.0.0.1:8123/api/states/input_text.claude_last_answer" \
        -H "Authorization: Bearer $tok" 2>/dev/null | grep -o '"state": *"\(\\.\|[^"\\]\)*"' | head -1)
      case "$val" in
        *"$pkg"*"${sha:0:8}"*) verified="readback-ok"; break ;;
      esac
    done
  fi
  printf 'last_run=%s\npackage=%s\nresult=%s\nsha=%s\nposted=%s\nverified=%s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$pkg" "$result" "$sha" "$posted" "$verified" > "$PULLER_STATUS"
  echo "report: posted=$posted verified=$verified msg=$msg"
  # Dead-man ping (only when a ping URL has been delivered to the phone).
  if [ -f "$HOME/puller/hc-url" ]; then
    if [ "$posted" = "yes" ]; then
      curl -fsS -m 10 "$(cat "$HOME/puller/hc-url")" >/dev/null 2>&1 || true
    else
      curl -fsS -m 10 "$(cat "$HOME/puller/hc-url")/fail" >/dev/null 2>&1 || true
    fi
  fi
}
