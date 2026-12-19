#!/data/data/com.termux/files/usr/bin/bash
# Package 003 - local-only end-state proof. Places nothing.
# Reports via the shared module after the webhook trigger was flipped
# back to local-only: if this report lands in the helper, phone-local
# reporting works in the final configuration.
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-003-localonly.sh" 2>/dev/null | cut -d' ' -f1)
puller_report "003-localonly-proof" "Phone reporting locally under the local-only trigger." "${SELF_SHA:-self}"
echo "package 003 done"
