#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 083-zigbee: diagnose the SLZB coordinator path from inside the LAN.
# Checks: ping + TCP 7638/80 to 192.168.86.38, a fast /24 sweep for any host with 7638 open,
# Mosquitto on 1883, the z2m runit service state; restarts z2m once ONLY if the coordinator
# answers on 7638. Reports one compact line. Raef's order 2 Jan 2027 22:13 AEDT (fix overnight).
{
. "$HOME/puller/report.sh"
export HOME=/data/data/com.termux/files/home
export PREFIX=/data/data/com.termux/files/usr
export PATH=$PREFIX/bin:$PATH
SLZB=192.168.86.38
tcp() { timeout 3 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null && echo OK || echo FAIL; }
res=""
if ping -c 2 -W 2 $SLZB >/dev/null 2>&1; then res="ping=OK "; else res="ping=FAIL "; fi
P7638=$(tcp $SLZB 7638); res="${res}7638=$P7638 "
res="${res}80=$(tcp $SLZB 80) "
res="${res}mqtt=$(tcp 127.0.0.1 1883) "
HITS=$(seq 1 254 | xargs -P 32 -I{} sh -c 'timeout 1 bash -c "echo > /dev/tcp/192.168.86.{}/7638" 2>/dev/null && echo .{}' | tr '\n' ',' | cut -c1-40)
res="${res}sweep7638=[$HITS] "
ZSVC=""
for d in $PREFIX/var/service/*; do case "$(basename "$d")" in *z2m*|*zigbee*) ZSVC="$d";; esac; done
if [ -n "$ZSVC" ]; then
  ST=$(sv status "$ZSVC" 2>/dev/null | head -1 | grep -o '^[a-z]*' )
  res="${res}z2m=$ST "
  if [ "$P7638" = "OK" ]; then sv restart "$ZSVC" >/dev/null 2>&1; res="${res}z2m-restarted "; fi
else
  res="${res}z2m-svc=NONE "
fi
ARP=$(ip neigh show $SLZB 2>/dev/null | head -1 | grep -oE '(REACHABLE|STALE|DELAY|FAILED|INCOMPLETE)' | head -1)
res="${res}arp=$ARP"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-083-zigbee.sh" 2>/dev/null | cut -d' ' -f1)
puller_report "083-zigbee" "$res" "$SELF_SHA"
exit 0
}
