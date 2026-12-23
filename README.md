# ranr-phoenix-stage
Phoenix phone puller staging - non-sensitive payloads only, no credentials

## pkg-027-s0abatt
Fix for pkg-024: the battery status feed. Replaces one Home Assistant template file (backed up first). Changes
nothing in Zigbee2MQTT and restarts nothing; after its report run the action
`homeassistant.reload_custom_templates`. Undo, inside the Debian guest:
`/opt/havenv312/bin/python /opt/stage-s0afix/install.py --config /opt/haconfig --rollback`
