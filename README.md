# ranr-phoenix-stage
Phoenix phone puller staging - non-sensitive payloads only, no credentials

## pkg-027-s0abatt
Fix for pkg-024: the battery status feed. Replaces one Home Assistant template file (backed up first). Changes
nothing in Zigbee2MQTT and restarts nothing; after its report run the action
`homeassistant.reload_custom_templates`. Undo, inside the Debian guest:
`/opt/havenv312/bin/python /opt/stage-s0afix/install.py --config /opt/haconfig --rollback`

## pkg-028-stages1
RANR Home S1: places the Phase 1 pieces that are missing (two dashboard card files, two template macro files,
one python_script, one fire danger integration) and reports. Changes one line of the S0a freshness file.
Restarts nothing; Home Assistant is restarted afterwards by hand. Third-party files and their licences are
listed at the top of the script. Undo, inside the Debian guest:
`/opt/havenv312/bin/python /opt/stage-s1/install.py --config /opt/haconfig --rollback`

## pkg-032-stages1b
Replaces pkg-028-stages1, which refused itself and changed nothing.
RANR Home S1: places the Phase 1 pieces that are missing (two dashboard card files, two template macro files,
one python_script, one fire danger integration) and reports. Changes one line of the S0a freshness file.
Restarts nothing; Home Assistant is restarted afterwards by hand. Third-party files and their licences are
listed at the top of the script. Undo, inside the Debian guest:
`/opt/havenv312/bin/python /opt/stage-s1/install.py --config /opt/haconfig --rollback`

## pkg-033-s1finish
Finishes RANR Home S1 through Home Assistant's local API on the phone: one NSW Fire Danger setup try, two
dashboard card resources, and read-only checks. Restarts nothing and edits no configuration file. A fire
setup that gives no values is deleted again. Undo, in Termux:
`bash ~/puller/work/pkg-033-s1finish.sh rollback`

## pkg-040-s0b
RANR Home S0b: registers Fire and Bins. Places one Home Assistant package and one template file, reloads them
(no restart), checks each readout against its source and takes itself out again if one does not match.
Undo, in Termux: `bash ~/puller/work/pkg-040-s0b.sh rollback`

## pkg-052r3-hideblank
052, third try, for dashboards set up in YAML files. Opening page = family-home (HA's own setting); hg-live and
ranr-v3 get show_in_sidebar: false in their own YAML entry; Home Assistant restarts once, by day. If family-home is
not there it changes nothing and reports what is there. Undo, in Termux:
`bash ~/puller/work/pkg-052r3-hideblank.sh rollback`

## 055-s2b (25/12, not yet reviewed by Duet)
RANR Home House tab, and rooms filed from the accepted name draft. Needs S2a landed. No restart by itself: restart by day, then run check. Screen tests: layout passed in a test copy; taps not proven (see the package header).

## 056-s2c (25/12, not yet reviewed by Duet)
RANR Home Today tab. No restart by itself: restart by day, then run check. Screen tests: layout passed in a test copy; taps and Stop all not proven in a browser (see the package header).

## 054-rainfence (25/12, not yet reviewed by Duet)
Keeps HA's Cast off the three night-sound speakers with an allow list of the other devices. Day only. No restart by itself: restart by day with night sounds off, then run check. Accepted effect: HA's bedtime and wake-up scripts stop reaching those speakers.

## 058-s3 (25/12, not yet reviewed by Duet)
Installs six behaviour add-ons idle, at the releases written inside: browser_mod, scheduler, adaptive lighting, retry, chime TTS, magic areas. Nothing is configured. Three others are left out (they need AppDaemon or are design only). Restart by day, then run check.

## 059-s4 (25/12, not yet reviewed by Duet)
Installs one energy add-on idle: utility_meter_evolved. Five others are left out (present, unused or waiting on a feed).

## 060-s5 (25/12, not yet reviewed by Duet)
Installs NOTHING and reports STOP: tuya-local is not in this house's Marketplace list so no release is written; the other three are present or unused. S5 is therefore not finished.

## 061-s6 (25/12, not yet reviewed by Duet)
Installs nothing and reports OK nothing to install: all five are present, unverified or unused.

## 052r4-hideblank (25/12, not yet reviewed by Duet)
Opens on ranr-home, keeps ranr-stage out of the sidebar, and restarts Home Assistant once by day (the restart the earlier packages owe; the puller does not restart by itself). Expected line: HIDE OK LOGERR=0 default=ranr-home stage=hidden others=same. Undo: run it with the word rollback.

## 057-s2d (25/12, not yet reviewed by Duet)
GATED on package 048. RANR Home Money and Me tabs. While the three money feeds are missing it reports STOP and changes nothing. The puller runs an id once, so after 048 lands it must be run by hand or published under a new id.

## 060r2-s5 (25/12, not yet reviewed by Duet)
S5 rev 2. Adds make-all/tuya-local as a custom Marketplace source and installs, idle, the release the Marketplace then reports (written in the result line). localtuya and smartthinq are already installed; mini-climate card has no screen. Tested against a stand-in Marketplace only.

## 052r4b-hideblank (25/12, not yet reviewed by Duet)
Re-check of 052 rev 4 with NO restart: sets ranr-home as the opening page if needed and reads it back. Published because rev 4's result line did not arrive around the 15:33 restart.
