#!/data/data/com.termux/files/usr/bin/bash
# Package 002 - durable reporting. Installs the shared report module
# (~/puller/report.sh), then uses it to report itself. Places nothing else.
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main"
mkdir -p "$HOME/puller"
if curl -fsSL "$BASE/report.sh" -o "$HOME/puller/report.sh"; then
  echo "report module installed"
else
  echo "REPORT MODULE DOWNLOAD FAILED"
  exit 1
fi
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-002-durable.sh" 2>/dev/null | cut -d' ' -f1)
puller_report "002-durable-report" "Report module live; localhost reporting with retries + status file." "${SELF_SHA:-self}"
echo "package 002 done"
