#!/data/data/com.termux/files/usr/bin/bash
# Package 005 - F1/F2 dry check ONLY (Duet's order: --check, then install,
# then the battery, as separate steps). Downloads the reviewed patchers +
# proof script from the staging repo, sha-verifies them, runs both
# patchers with --check. Writes nothing to any service.
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main"
W="$HOME/puller/work/f1f2"
. "$HOME/puller/report.sh"
mkdir -p "$W"
FAIL=""
dl() {
  curl -fsSL "$BASE/f1f2/$1" -o "$W/$1" || FAIL="$FAIL $1-dl"
  G=$(sha256sum "$W/$1" 2>/dev/null | cut -d' ' -f1)
  [ "$G" = "$2" ] || FAIL="$FAIL $1-sha"
}
dl install-f1.py 557b02d65f88bbaaad9344e437bede6e66f2cf54ecffe833572308bc28b98383
dl install-f2.py ef276ace50673a832d7d3d091be272997205abaecdbe50897791077d3f0cad20
dl f1-proof.sh   07286998a73d16a1b725ad1031d0e18849f4ebaa1e07cb203c492ccb53909a88
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-005-f1f2-check.sh" 2>/dev/null | cut -d' ' -f1)
if [ -n "$FAIL" ]; then
  puller_report "005-f1f2-check" "FAILED:$FAIL" "${SELF_SHA:-self}"
  exit 0
fi
R1=$(python3 "$W/install-f1.py" --check 2>&1 | tail -1)
R2=$(python3 "$W/install-f2.py" --check 2>&1 | tail -1)
puller_report "005-f1f2-check" "F1 $R1 | F2 $R2" "${SELF_SHA:-self}"
echo "package 005 done: F1 $R1 | F2 $R2"
