#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 080-sshkeys: one key per host (Duet, 26/12, P2, P3, N5). The new private keys live in
# /opt/ranr-ssh inside the guest, OUTSIDE /config, so the nightly copy to Drive does not carry them.
# No private key is ever printed. Nothing is deleted: what is taken out is kept beside the original.
# Source and notes: RANR repo, muse/workers/code/outbox/0085-ssh-fix.md.
# In Termux on the phone:  bash ~/puller/work/pkg-080-sshkeys.sh                 look only (publishing runs this)
#                          make | show | revoke SHA256:... | archive /config/... | check
{
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-080-sshkeys.sh" 2>/dev/null | cut -d' ' -f1)
SSHD_PORT=8022
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
CONFIG="$ROOTFS/opt/haconfig"
KEYS="$ROOTFS/opt/ranr-ssh"                  # inside the guest: /opt/ranr-ssh
AUTH="$HOME/.ssh/authorized_keys"
say() { puller_report "080-sshkeys" "$1" "$SELF_SHA"; }
stop() { say "$1"; exit "${2:-1}"; }
print_of() { ssh-keygen -lf - 2>/dev/null <<<"$1" | cut -d' ' -f2; }
lines() { [ -f "$AUTH" ] && grep -cvE '^[[:space:]]*(#|$)' "$AUTH" || echo 0; }
login() {  # login <host>: 0 if the new phone key gets in
  ssh -F /dev/null -i "$KEYS/phone_ed25519" -p "$SSHD_PORT" -o BatchMode=yes -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "$1" true >/dev/null 2>&1
}
own_address() {
  "$PREFIX/bin/python3" -c 'import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.connect(("192.0.2.1", 9))
print(s.getsockname()[0])' 2>/dev/null
}
keys_under() { [ -d "$1" ] && grep -rlI -e 'PRIVATE KEY-----' "$1" --exclude-dir=deps --exclude-dir=__pycache__ --exclude='*.db*' --exclude='*.log*' 2>/dev/null; }

case "$1" in ""|make|show|revoke|archive|check) ;; *) echo "unknown word: $1"; exit 2 ;; esac
[ -d "$CONFIG" ] || stop "STOP: no Home Assistant config folder here; nothing changed"

if [ "$1" = show ]; then
  while IFS= read -r l || [ -n "$l" ]; do
    case "$l" in ""|\#*) continue ;; esac
    case "$l" in from=*) o=from-limited ;; ssh-*|ecdsa-*) o=NO-LIMIT ;; *) o=has-options ;; esac
    echo "$(print_of "$l") $o ${l##* }"
    echo "  public line: $l"                       # public halves only; the laptop step wants the old one
  done < "$AUTH"
  stop "OK shown: $(lines) authorized lines (fingerprints in the output)" 0
fi

if [ "$1" = make ]; then
  mkdir -p "$KEYS" "$HOME/.ssh" && chmod 700 "$KEYS" "$HOME/.ssh" || stop "STOP: cannot make the key folder"
  for h in phone laptop; do
    [ -f "$KEYS/${h}_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -C "ranr-ha-$h" -f "$KEYS/${h}_ed25519" \
      || stop "STOP: could not make the $h key"
    chmod 600 "$KEYS/${h}_ed25519"
  done
  PUB=$(cat "$KEYS/phone_ed25519.pub")
  touch "$AUTH" && chmod 600 "$AUTH"
  [ -f "$AUTH.pre-080" ] || cp -p "$AUTH" "$AUTH.pre-080"
  if ! grep -qxF "from=\"127.0.0.1\" $PUB" "$AUTH"; then
    [ -s "$AUTH" ] && [ -n "$(tail -c1 "$AUTH")" ] && echo >> "$AUTH"
    printf 'from="127.0.0.1" %s\n' "$PUB" >> "$AUTH"
  fi
  if login 127.0.0.1; then LOCAL=yes; else LOCAL=NO; fi
  OWN=$(own_address)
  case "$OWN" in ""|127.*) LAN=not-tested ;; *) if login "$OWN"; then LAN=ACCEPTED; else LAN=refused; fi ;; esac
  echo "laptop public key (give this to the laptop step):"
  cat "$KEYS/laptop_ed25519.pub"
  echo "phone key: $(print_of "$PUB")"
  M="keys made outside /config: phone login via 127.0.0.1=$LOCAL via LAN=$LAN; laptop public key in output"
  [ "$LOCAL" = yes ] && [ "$LAN" != ACCEPTED ] && stop "OK $M" 0
  stop "BAD $M"
fi

if [ "$1" = revoke ]; then
  WANT=$2
  [ -n "$WANT" ] || stop "STOP: say: revoke SHA256:... (run show for the list); nothing changed"
  [ -f "$KEYS/phone_ed25519.pub" ] && [ "$(print_of "$(cat "$KEYS/phone_ed25519.pub")")" = "$WANT" ] \
    && stop "STOP: that is the new phone key; nothing changed"
  TMP="$AUTH.080.$$"
  cp -p "$AUTH" "$TMP" || stop "STOP: cannot work on authorized_keys; nothing changed"
  N=0
  while IFS= read -r l || [ -n "$l" ]; do
    if [ -n "$l" ] && [ "$(print_of "$l")" = "$WANT" ]; then N=$((N+1)); else printf '%s\n' "$l"; fi
  done < "$AUTH" > "$TMP"
  if [ "$N" = 0 ]; then mv "$TMP" "$AUTH.unused-080"; stop "STOP: no line has that fingerprint; nothing changed"; fi
  KEPT="$AUTH.before-revoke-$(date +%s)"
  cp -p "$AUTH" "$KEPT" && mv "$TMP" "$AUTH" || stop "FAILED: authorized_keys not changed"
  stop "OK revoked $N line(s); the file as it was is kept as ${KEPT##*/}" 0
fi

if [ "$1" = archive ]; then
  case "$2" in /config/*) ;; *) stop "STOP: give a path that starts /config/; nothing moved" ;; esac
  case "$2" in */../*|*/..) stop "STOP: no .. in the path; nothing moved" ;; esac
  F="$CONFIG/${2#/config/}"
  [ -f "$F" ] && grep -q 'PRIVATE KEY-----' "$F" || stop "STOP: $2 is not a private key file; nothing moved"
  mkdir -p "$KEYS/old" && chmod 700 "$KEYS" "$KEYS/old"
  TO="$KEYS/old/${F##*/}"
  [ -e "$TO" ] && TO="$TO.$(date +%s)"
  mv "$F" "$TO" && chmod 600 "$TO" || stop "FAILED: not moved"
  stop "OK moved out of /config to /opt/ranr-ssh/old; not deleted" 0
fi

if [ "$1" = check ]; then
  LAST=$(ls -1d "$ROOTFS"/opt/ha-backups/2* 2>/dev/null | tail -1)
  INC=$(keys_under "$CONFIG"); INB=
  [ -n "$LAST" ] && INB=$(keys_under "$LAST")
  for f in $INC $INB; do echo "private key in: ${f#"$ROOTFS"}"; done       # names only
  NC=$(printf '%s' "$INC" | grep -c .) NB=$(printf '%s' "$INB" | grep -c .)
  ARCH=$(find "$CONFIG/backups" "${LAST:-$CONFIG/backups}" -maxdepth 1 -type f -name '*.tar*' 2>/dev/null | sort -u | wc -l)
  if grep -qE '^type *= *crypt' "$CONFIG/ranr_ha_backup/rclone.conf" 2>/dev/null; then D=crypt-remote-present; else D=plain; fi
  if [ "$NC" = 0 ] && [ "$NB" = 0 ]; then stop "CHECK backups=keyless in-config=0 in-latest-copy=0 drive=$D archives-not-read=$ARCH" 0; fi
  stop "CHECK backups=HAS-KEYS in-config=$NC in-latest-copy=$NB drive=$D archives-not-read=$ARCH"
fi

# no word: look only
NEW=none
[ -f "$KEYS/phone_ed25519" ] && NEW=made
stop "OK read only: new keys=$NEW authorized=$(lines) unrestricted=$(grep -cE '^(ssh-|ecdsa-)' "$AUTH" 2>/dev/null). Next: make" 0
}
