#!/data/data/com.termux/files/usr/bin/bash
# Package 006 - read-only diagnostics for two open items. Changes nothing.
#  (a) F2 refusal: pkg-005's report carried only the RESULT line; re-run
#      install-f2.py --check and capture the refusal reason.
#  (b) HA backup 20/12 03:36 failure: the helper shows "FAILED:" with an
#      empty reason (the script printed nothing). Inspect the artefact
#      folder the run left behind.
. "$HOME/puller/report.sh"
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
BK="$ROOTFS/opt/ha-backups/20261220"

# (a) F2 refusal reason: lines mentioning refus/error/result, minus RESULT, trimmed
F2=$(python3 "$HOME/puller/work/f1f2/install-f2.py" --check 2>&1 | grep -iE 'refus|error|mismatch|differ|exist' | grep -v '^RESULT' | head -2 | tr '\n' ' ' | cut -c1-95)
[ -n "$F2" ] || F2="no-reason-lines"

# (b) backup folder forensics
if [ -d "$BK" ]; then DIR="Y"; else DIR="N"; fi
FILES=$(find "$BK" -type f 2>/dev/null | wc -l)
if [ -f "$BK/BACKUP-STATUS.txt" ]; then ST=$(head -c 40 "$BK/BACKUP-STATUS.txt" | tr '\n' ' '); else ST="ABSENT"; fi
if grep -q FAIL "$BK/registry-check.txt" 2>/dev/null; then REG="FAIL"; elif [ -f "$BK/registry-check.txt" ]; then REG="OK"; else REG="NONE"; fi
if [ -f "$BK/check_config.log" ]; then CC="Y"; else CC="N"; fi
DF=$(df -k /data | tail -1 | awk '{printf "%.0fG", $4/1048576}')

SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-006-diag.sh" 2>/dev/null | cut -d' ' -f1)
puller_report "006-diag" "F2: $F2 | BK dir=$DIR files=$FILES status=$ST reg=$REG ccfglog=$CC df=$DF" "${SELF_SHA:-self}"
echo "package 006 done"
