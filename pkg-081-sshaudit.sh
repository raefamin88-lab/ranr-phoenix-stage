#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix package 081-sshaudit: every action on an SSH device or entity goes to the logbook (Duet, N8).
# Adds /config/packages/ssh_audit.yaml, checks HA's config, reloads automations only. Never restarts, never
# deletes. Self-contained.  Source and notes: RANR repo, muse/workers/code/outbox/0085-ssh-fix.md.
# In Termux on the phone:  bash ~/puller/work/pkg-081-sshaudit.sh [check | rollback]
{
. "$HOME/puller/report.sh"
SELF_SHA=$(sha256sum "$HOME/puller/work/pkg-081-sshaudit.sh" 2>/dev/null | cut -d' ' -f1)
ROOTFS="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
GUEST="/opt/stage-081-sshaudit"
STAGE="$ROOTFS$GUEST"
say() { puller_report "081-sshaudit" "$1" "$SELF_SHA"; }
case "$1" in "") MODE= ;; check) MODE=--check ;; rollback) MODE=--rollback ;; *) echo "unknown word: $1"; exit 2 ;; esac
mkdir -p "$STAGE" || { say "STOP: cannot make the stage folder; nothing changed"; exit 1; }
cat > "$STAGE/audit_install.py" <<'RANR_EOF'
"""Put ssh_audit.yaml into Home Assistant's packages, check it, reload automations only. Never restarts.

Runs inside the guest with HA's Python. The token comes on stdin and is never printed. Nothing is deleted:
a file that goes out is moved into ranr_backup. The last line is `RESULT: ...`.
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request

ENTITY = "automation.ranr_ssh_action_log"
REL = "packages/ssh_audit.yaml"


class Stop(Exception):
    pass


class HA:
    def __init__(self, url, token):
        self.url, self.token = url.rstrip("/"), token
        self.open = urllib.request.build_opener(urllib.request.ProxyHandler({})).open

    def req(self, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        head = {"Authorization": "Bearer " + self.token, "Content-Type": "application/json"}
        with self.open(urllib.request.Request(self.url + path, data=data, headers=head), timeout=120) as r:
            return json.loads(r.read() or b"null")

    def state(self):
        try:
            return self.req("/api/states/" + ENTITY)["state"]
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return "absent"
            raise

    def valid(self):
        return (self.req("/api/config/core/check_config", {}) or {}).get("result") == "valid"

    def reload_until(self, wanted, seconds=30):
        self.req("/api/services/automation/reload", {})
        end = time.time() + seconds
        while time.time() < end:
            if self.state() in wanted:
                return True
            time.sleep(0.5)
        return False


def move_out(cfg, dest):
    arch = cfg / "ranr_backup" / f"081-{time.strftime('%Y%m%dT%H%M%SZ', time.gmtime())}-{os.getpid()}"
    arch.mkdir(parents=True)
    os.replace(dest, arch / dest.name)
    return arch.name


def run(args, cfg, ha, text):
    dest = cfg / REL
    ours = dest.is_file() and hashlib.sha256(dest.read_bytes()).digest() == hashlib.sha256(text).digest()
    if args.check:
        state = ha.state()
        line = f"CHECK {'OK' if ours and state == 'on' else 'BAD'} file={'ours' if ours else 'missing-or-changed'} automation={state}"
        if line.startswith("CHECK BAD"):
            raise Stop(line)
        return line
    if args.rollback:
        if not dest.is_file():
            return "ROLLED BACK already: the file is not there; nothing changed"
        if not ours:
            raise Stop("STOP: the file has been changed since; left where it is")
        name = move_out(cfg, dest)
        if not ha.reload_until(("absent", "unavailable")):
            raise Stop(f"FAILED: file moved to ranr_backup/{name} but the automation is still loaded")
        return f"ROLLED BACK: file moved to ranr_backup/{name}; automation gone"
    conf = cfg / "configuration.yaml"
    if not re.search(r"^\s*packages:\s*!include_dir_(named|merge_named)\s+packages\s*$",
                     conf.read_text() if conf.is_file() else "", re.M):
        raise Stop("STOP: configuration.yaml does not load packages/; nothing changed")
    if ours and ha.state() == "on":
        return "OK already in; nothing changed"
    if dest.exists() and not ours:
        raise Stop("STOP: another ssh_audit.yaml is there; nothing changed")
    if not ha.valid():
        raise Stop("STOP: HA's config check already fails; nothing changed")
    dest.parent.mkdir(exist_ok=True)
    dest.write_bytes(text)
    try:
        if not ha.valid():
            raise Stop("STOP: HA's config check failed with the file in; taken out again")
        if not ha.reload_until(("on",)):
            raise Stop("FAILED: the automation did not come up; taken out again")
    except Exception:
        move_out(cfg, dest)
        ha.req("/api/services/automation/reload", {})
        raise
    return "OK ssh action log in: automation on; no restart"


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="/opt/haconfig")
    ap.add_argument("--url", default="http://127.0.0.1:8123")
    ap.add_argument("--yaml", default=str(pathlib.Path(__file__).with_name("ssh_audit.yaml")))
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args(argv)
    token = sys.stdin.read().strip()
    code = 0
    try:
        if not token:
            raise Stop("STOP: no local HA token; nothing changed")
        result = run(args, pathlib.Path(args.config), HA(args.url, token), pathlib.Path(args.yaml).read_bytes())
    except Stop as e:
        result, code = str(e), 1
    except Exception as e:  # the type only: a message could quote a config
        result, code = f"FAILED: {type(e).__name__}", 1
    print("RESULT:", result[:185])
    return code


if __name__ == "__main__":
    sys.exit(main())
RANR_EOF
cat > "$STAGE/ssh_audit.yaml" <<'RANR_EOF'
# RANR ssh action log (pkg-081; Duet, 26/12, N8). Every action aimed at an SSH device or entity is written to
# the logbook: who, what, on what, and the command. Words that look like a secret are starred out.
automation:
  - id: ranr_ssh_action_log
    alias: RANR ssh action log
    mode: queued
    max: 50
    triggers:
      - trigger: event
        event_type: call_service
        event_data: {domain: ssh}
      - trigger: event
        event_type: call_service
        event_data: {domain: switch}
      - trigger: event
        event_type: call_service
        event_data: {domain: button}
      - trigger: event
        event_type: call_service
        event_data: {domain: homeassistant}
    variables:
      sd: "{{ trigger.event.data.service_data | default({}, true) }}"
      # every entity the call is aimed at, however it was aimed
      aimed: >-
        {% set ns = namespace(ids=[]) %}
        {% set as_list = [sd.entity_id] if sd.entity_id is string else (sd.entity_id | default([], true)) %}
        {% set ns.ids = ns.ids + (as_list | list) %}
        {% for d in ([sd.device_id] if sd.device_id is string else (sd.device_id | default([], true))) %}
          {% set ns.ids = ns.ids + (device_entities(d) | list) %}
        {% endfor %}
        {% set areas = ([sd.area_id] if sd.area_id is string else (sd.area_id | default([], true))) | list %}
        {% for f in ([sd.floor_id] if sd.floor_id is string else (sd.floor_id | default([], true))) %}
          {% set areas = areas + (floor_areas(f) | list) %}
        {% endfor %}
        {% for a in areas %}{% set ns.ids = ns.ids + (area_entities(a) | list) %}{% endfor %}
        {% for l in ([sd.label_id] if sd.label_id is string else (sd.label_id | default([], true))) %}
          {% set ns.ids = ns.ids + (label_entities(l) | list) %}
          {% for d in label_devices(l) %}{% set ns.ids = ns.ids + (device_entities(d) | list) %}{% endfor %}
          {% for a in label_areas(l) %}{% set ns.ids = ns.ids + (area_entities(a) | list) %}{% endfor %}
        {% endfor %}
        {% if 'all' in ns.ids %}{% set ns.ids = states | map(attribute='entity_id') | list %}{% endif %}
        {% set ssh = namespace(ids=[]) %}
        {# ownership comes from the registry: integration_entities() only sees entities that are loaded #}
        {% for i in ns.ids | unique %}
          {% set c = config_entry_id(i) %}
          {% if c and config_entry_attr(c, 'domain') == 'ssh' %}{% set ssh.ids = ssh.ids + [i] %}{% endif %}
        {% endfor %}
        {{ ssh.ids }}
    conditions:
      - condition: template
        value_template: "{{ trigger.event.data.domain == 'ssh' or aimed | count > 0 }}"
    actions:
      - action: logbook.log
        data:
          name: RANR ssh
          entity_id: automation.ranr_ssh_action_log
          message: >-
            {% set uid = trigger.event.context.user_id %}
            {% set who = states.person | selectattr('attributes.user_id', 'defined')
                 | selectattr('attributes.user_id', 'eq', uid) | map(attribute='name') | list if uid else [] %}
            {% set caller = (who | first) if who else ('user ' ~ uid[:8] if uid else 'no user (automation or system)') %}
            {% set cmd = sd.command | default('', true) | string %}
            {% set cmd = cmd | regex_replace('(?i)(bearer\s+)\S+', '\\1***') %}
            {% set cmd = cmd | regex_replace('(?i)(net\s+user\s+\S+\s+)\S+', '\\1***') %}
            {% set cmd = cmd | regex_replace('(?i)(sshpass\s+-p\s*)\S+', '\\1***') %}
            {% set cmd = cmd | regex_replace('(?i)((?:password|passwd|pwd|token|secret|api[_-]?key)["\']?(?:\s*[=:]\s*|\s+))("[^"]*"|\S+)', '\\1***') %}
            {{ caller }} called {{ trigger.event.data.domain }}.{{ trigger.event.data.service }}
            on {{ aimed | join(', ') if aimed else 'no entity given' }}
            {%- if sd.key is defined %}, action {{ sd.key }}{% endif %}
            {%- if cmd %}: {{ cmd | truncate(200, true) }}{% endif %}
RANR_EOF
TOK=""
for cand in "$ROOTFS/opt/haconfig/ranr_ha_backup/token" \
            "$ROOTFS/opt/haconfig/.storage/ranr_local_token" \
            "$HOME/ha-local-token"; do
  if [ -s "$cand" ]; then TOK=$(cat "$cand"); break; fi
done
OUT=$(printf '%s' "$TOK" | timeout -k 30 900 proot-distro login debian -- /opt/havenv312/bin/python "$GUEST/audit_install.py" $MODE 2>&1)
RC=$?
LAST=$(printf '%s\n' "$OUT" | grep '^RESULT: ' | tail -1)
[ -n "$LAST" ] || LAST="RESULT: FAILED: no result line (rc=$RC)"
say "${LAST#RESULT: }"
exit $RC
}
