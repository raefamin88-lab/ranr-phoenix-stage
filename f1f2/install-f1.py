#!/usr/bin/env python3
"""install-f1.py - Phoenix fix F1: add a kill -9 rung to the Z2M and HA stop paths.

Patches BOTH run files:
    $PREFIX/var/service/z2m/run
    $PREFIX/var/service/ha/run

Hunks per file (same shape for both services):

  1. ORPHAN GUARD  (marker "Orphan guard (check 10 item 1")
     The TERM wait loop now counts F1_GRACE_S/2 laps of 2 s (z2m 30 s, ha 90 s by default; was a
     hard-coded 15 laps). If strays remain after it: log the escalation, kill -9 them, wait up
     to 10 s (5 x 2 s) more. Only if a stray is STILL there does the guard exit 1, as before.
     The port check that follows is untouched.

  2. SIGNAL SHIM   (marker "Signal shim (check 10 item 2")
     The one-line trap becomes a stop_guest() function + a trap whose FIRST step ignores further
     TERM/INT (a second TERM can no longer restart the handler and reset the grace clock):
     TERM the guest, poll F1_GRACE_S for it to go, kill -9 if it is still there, poll up to 10 s
     more, then wait for the tracer and exit 0 as before. Worst case F1_GRACE_S + 10 s.

  3. HA ONLY - PROCESS MATCH
     The single `pgrep -f "havenv312/bin/hass"` inside strays() is wrapped so a `hass --script ...`
     helper (e.g. check_config) is never counted as the guest. Z2M's pattern is not touched.

F1_GRACE_S is a named constant written into the run file (two identical lines, one per hunk).
Set it at install time:  --ha-grace-s N / --z2m-grace-s N  (or env F1_HA_GRACE_S / F1_Z2M_GRACE_S).
Defaults: z2m 30, ha 90. N must be even, >= 10, and grace + 10 s (post-kill wait) + 10 s margin
must fit inside the service's runsv timeout (z2m 60 s, ha 120 s; the service's `timeout` file is
used if it holds an integer).

Safe to run twice (marker-checked). Backs up first (run.pre-f1; an EXISTING backup that differs
from the current file makes the patcher refuse). Refuses unless the current text is found
VERBATIM. Syntax-checks with `bash -n` (the run files are bash) before anything is written. Both
files are validated before either is written; a failed write or post-check rolls back from the
original text held in memory.

Usage:
    python3 install-f1.py --check       # FIRST-CLASS: run every check, change nothing
    python3 install-f1.py --dry-run     # same as --check
    python3 install-f1.py               # patch both
    python3 install-f1.py --svdir DIR   # default: $PREFIX/var/service
    python3 install-f1.py --only z2m    # one service (testing)

Exit: 0 patched / already patched / check ok; 1 refused or failed; 2 usage.
The last line of output is always `RESULT: ...` (CHECK OK | INSTALLED | ALREADY PATCHED | REFUSED).
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

GUARD_OLD_MARKER = "Orphan guard (check 10 item 1"
SHIM_OLD_MARKER = "Signal shim (check 10 item 2"
GUARD_F1_MARKER = "# F1 (phoenix f1f2) guard -9 rung"
SHIM_F1_MARKER = "# F1 (phoenix f1f2) shim -9 rung"
HA_PATTERN_OLD = 'pgrep -f "havenv312/bin/hass"'
# strays() for HA: pids of the hass main process only. A `hass --script ...` helper never matches.
HA_PATTERN_NEW = (
    'pgrep -f "havenv312/bin/hass" | while read -r p; do '
    "c=$(tr '\\0' ' ' </proc/$p/cmdline 2>/dev/null); "
    'case "$c" in "") ;; *" --script"*) ;; *) echo "$p";; esac; done | grep .'
)
HA_PATTERN_MARKER = '*" --script"*) ;; *) echo "$p";; esac; done | grep .'
BACKUP_SUFFIX = ".pre-f1"
POST_KILL_WAIT_S = 10
MARGIN_S = 10

SERVICES = {
    "z2m": {"guest": "bash /opt/z2m-run.sh", "grace": 30, "timeout": 60, "env": "F1_Z2M_GRACE_S"},
    "ha": {"guest": "bash /opt/ha-run.sh", "grace": 90, "timeout": 120, "env": "F1_HA_GRACE_S"},
}


class Refuse(Exception):
    pass


# --------------------------------------------------------------------------- templates
def guard_old(name):
    return (
        "  kill $S 2>/dev/null\n"
        "  i=0; while [ $i -lt 15 ]; do strays >/dev/null || break; sleep 2; i=$((i+1)); done\n"
        '  if strays >/dev/null; then echo "@NAME@: stray guest would not exit - not starting a second copy"; exit 1; fi\n'
    ).replace("@NAME@", name)


def guard_new(name, grace):
    return (
        "  kill $S 2>/dev/null\n"
        "  F1_GRACE_S=@G@\n"
        "  i=0; while [ $i -lt $((F1_GRACE_S / 2)) ]; do strays >/dev/null || break; sleep 2; i=$((i+1)); done\n"
        + GUARD_F1_MARKER + " (19 Dec 2026).\n"
        "  # F1_GRACE_S = TERM grace in seconds (set by install-f1.py). By its end the guest has either\n"
        "  # exited or finished its graceful stop and then hung (Z2M: the herdsman/adapter close never\n"
        "  # returns - proven in the check-10 battery, 19 Dec). A guest still here has nothing left to\n"
        "  # flush, so kill -9 loses nothing (manual recovery proved it). Then 10 s for it to be reaped.\n"
        "  if strays >/dev/null; then\n"
        "    S9=$(strays | tr '\\n' ' ')\n"
        '    echo "@NAME@: orphan guard - stray guest ${S9% } ignored TERM for ${F1_GRACE_S}s; escalating to kill -9 $(date \'+%F %T\')"\n'
        "    kill -9 $S9 2>/dev/null\n"
        "    i=0; while [ $i -lt 5 ]; do strays >/dev/null || break; sleep 2; i=$((i+1)); done\n"
        "  fi\n"
        '  if strays >/dev/null; then echo "@NAME@: stray guest would not exit - not starting a second copy"; exit 1; fi\n'
    ).replace("@NAME@", name).replace("@G@", str(grace))


def shim_old(guest):
    return (
        "proot-distro login debian -- @GUEST@ &\n"
        "TRACER=$!\n"
        "trap 'G=$(strays); [ -n \"$G\" ] && kill $G 2>/dev/null; wait $TRACER 2>/dev/null; exit 0' TERM INT\n"
    ).replace("@GUEST@", guest)


def shim_new(name, guest, grace, ha):
    extra = ""
    if ha:
        extra = ("# (ha) strays() above ignores `hass --script ...` helpers (e.g. check_config): only the\n"
                 "# hass main process counts as the guest.\n")
    return (
        SHIM_F1_MARKER + " (19 Dec 2026).\n"
        "# stop_guest: TERM the guest, poll up to F1_GRACE_S for it to go, then kill -9, then poll up to\n"
        "# 10 s more. By grace expiry the guest has either exited or completed its graceful stop and\n"
        "# hung (Z2M herdsman close - proven in the check-10 battery), so the -9 loses nothing. Worst\n"
        "# case F1_GRACE_S + 10 s: must stay inside the runsv timeout (z2m 60 s, ha 120 s). Returns 0 if\n"
        "# the guest is gone, 1 if it survived even kill -9. The trap ignores further TERM/INT as its\n"
        "# first step, so a second TERM cannot restart the handler and reset the grace clock.\n"
        + extra +
        "F1_GRACE_S=@G@\n"
        "stop_guest() {\n"
        "  G=$(strays | tr '\\n' ' ')\n"
        '  [ -n "$G" ] || return 0\n'
        "  kill $G 2>/dev/null\n"
        "  i=0; while [ $i -lt $((F1_GRACE_S / 2)) ]; do strays >/dev/null || return 0; sleep 2; i=$((i+1)); done\n"
        "  G=$(strays | tr '\\n' ' ')\n"
        '  [ -n "$G" ] || return 0\n'
        '  echo "@NAME@: guest ${G% } still present ${F1_GRACE_S}s after TERM; kill -9 $(date \'+%F %T\')"\n'
        "  kill -9 $G 2>/dev/null\n"
        "  i=0; while [ $i -lt 5 ]; do strays >/dev/null || return 0; sleep 2; i=$((i+1)); done\n"
        "  return 1\n"
        "}\n"
        "proot-distro login debian -- @GUEST@ &\n"
        "TRACER=$!\n"
        "trap 'trap \"\" TERM INT; if stop_guest; then wait $TRACER 2>/dev/null; "
        'else echo "@NAME@: guest survived kill -9; leaving it to the orphan guard"; fi; exit 0\' TERM INT\n'
    ).replace("@NAME@", name).replace("@GUEST@", guest).replace("@G@", str(grace))


# --------------------------------------------------------------------------- helpers
def classify(name, text):
    """'clean', 'patched', or raise Refuse for a half-patched file."""
    marks = {"guard": GUARD_F1_MARKER in text, "shim": SHIM_F1_MARKER in text}
    if name == "ha":
        marks["ha-pattern"] = HA_PATTERN_MARKER in text
    if all(marks.values()):
        return "patched"
    if any(marks.values()):
        raise Refuse("half-patched (%s) - restore %s by hand and look"
                     % (", ".join("%s=%s" % kv for kv in sorted(marks.items())), "run" + BACKUP_SUFFIX))
    return "clean"


def build_new_text(name, text, grace):
    spec = SERVICES[name]
    for marker in (GUARD_OLD_MARKER, SHIM_OLD_MARKER):
        if marker not in text:
            raise Refuse('expected marker "%s" not found - this is not the file the patcher was written for' % marker)
    hunks = [
        ("orphan-guard TERM tail", guard_old(name), guard_new(name, grace)),
        ("signal-shim trap", shim_old(spec["guest"]), shim_new(name, spec["guest"], grace, name == "ha")),
    ]
    if name == "ha":
        hunks.append(("ha process match", HA_PATTERN_OLD, HA_PATTERN_NEW))
    new = text
    for label, old, repl in hunks:
        n = new.count(old)
        if n != 1:
            raise Refuse("expected %s text found %d times (need exactly 1) - refusing. Expected verbatim:\n%s"
                         % (label, n, old))
        new = new.replace(old, repl)
    return new


def read_text(path):
    with open(path, newline="") as fh:
        return fh.read()


def write_atomic(path, text, mode):
    fd, tpath = tempfile.mkstemp(prefix=".f1.", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w", newline="\n") as fh:
            fh.write(text)
        os.chmod(tpath, mode)
        os.replace(tpath, path)
    except BaseException:
        try:
            os.unlink(tpath)
        except OSError:
            pass
        raise


def bash_syntax_ok(text, workdir):
    bash = shutil.which("bash")
    if not bash:
        return False, "bash not found on PATH (the run files are bash; refusing to fall back to sh -n)"
    p = os.path.join(workdir, "syntax-check.sh")
    with open(p, "w", newline="\n") as fh:
        fh.write(text)
    r = subprocess.run([bash, "-n", p], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    return r.returncode == 0, r.stdout.strip()


def pick_grace(name, flag_value, svdir):
    """Return (grace, explicit, timeout, timeout_source). Raises Refuse on a bad value."""
    spec = SERVICES[name]
    raw = flag_value if flag_value is not None else os.environ.get(spec["env"])
    explicit = raw not in (None, "")
    grace = spec["grace"]
    if explicit:
        try:
            grace = int(raw)
        except ValueError:
            raise Refuse("%s: grace %r is not an integer" % (name, raw))
    timeout, src = spec["timeout"], "brief"
    tf = os.path.join(svdir, name, "timeout")
    if os.path.isfile(tf):
        try:
            v = int(open(tf).read().strip())
            if v > 0:
                timeout, src = v, "%s/timeout file" % name
        except (ValueError, OSError):
            pass
    if grace < 10 or grace % 2:
        raise Refuse("%s: grace %d s must be an even number >= 10 (the loops count 2 s laps)" % (name, grace))
    need = grace + POST_KILL_WAIT_S + MARGIN_S
    if need > timeout:
        raise Refuse("%s: grace %d s + %d s post-kill wait + %d s margin = %d s does not fit the runsv timeout %d s (%s); "
                     "max grace here is %d" % (name, grace, POST_KILL_WAIT_S, MARGIN_S, need, timeout, src,
                                               timeout - POST_KILL_WAIT_S - MARGIN_S))
    return grace, explicit, timeout, src


def live_graces(text):
    return [int(x) for x in re.findall(r"^[ \t]*F1_GRACE_S=(\d+)", text, re.M)]


def main():
    ap = argparse.ArgumentParser(description="Phoenix F1: kill -9 escalation rung in the z2m + ha run files.")
    ap.add_argument("--svdir", default=None, help="service dir (default $PREFIX/var/service)")
    ap.add_argument("--only", choices=sorted(SERVICES), help="patch one service only (testing)")
    ap.add_argument("--check", action="store_true", help="run every check; write nothing")
    ap.add_argument("--dry-run", action="store_true", help="same as --check")
    ap.add_argument("--z2m-grace-s", default=None, help="TERM grace for z2m in seconds (default 30)")
    ap.add_argument("--ha-grace-s", default=None, help="TERM grace for ha in seconds (default 90)")
    a = ap.parse_args()
    check_only = a.check or a.dry_run

    def result(code, msg):
        print("RESULT: " + msg)
        return code

    prefix = os.environ.get("PREFIX", "/data/data/com.termux/files/usr")
    svdir = a.svdir or os.path.join(prefix, "var", "service")
    names = [a.only] if a.only else sorted(SERVICES)
    flags = {"z2m": a.z2m_grace_s, "ha": a.ha_grace_s}

    plan = []   # dicts: name, path, text, new (None if already patched), mode
    tmp = tempfile.mkdtemp(prefix="install-f1-")
    try:
        # ---- stage 1: validate everything, write nothing -------------------
        for name in names:
            path = os.path.join(svdir, name, "run")
            try:
                grace, explicit, timeout, tsrc = pick_grace(name, flags[name], svdir)
                if not os.path.isfile(path):
                    raise Refuse("%s not found" % path)
                text = read_text(path)
                if "\r" in text:
                    raise Refuse("run file has CR characters; expected plain LF text")
                state = classify(name, text)
                if state == "patched":
                    have = live_graces(text)
                    if len(have) != 2 or have[0] != have[1]:
                        raise Refuse("patched, but F1_GRACE_S lines are %s (expected two equal values) - fix by hand" % have)
                    if explicit and have[0] != grace:
                        raise Refuse("already patched with F1_GRACE_S=%d; you asked for %d. Edit both F1_GRACE_S= lines "
                                     "in %s, or restore run%s and re-run" % (have[0], grace, path, BACKUP_SUFFIX))
                    print("%-4s already patched (F1_GRACE_S=%d) - %s" % (name, have[0], path))
                    plan.append({"name": name, "path": path, "text": text, "new": None})
                    continue
                bak = path + BACKUP_SUFFIX
                if os.path.exists(bak) and read_text(bak) != text:
                    raise Refuse("backup %s already exists and DIFFERS from the current run file - a rollback from it would "
                                 "restore the wrong text. Move it aside (or compare the two) and re-run" % bak)
                new = build_new_text(name, text, grace)
                ok, msg = bash_syntax_ok(new, tmp)
                if not ok:
                    raise Refuse("patched text fails bash -n, nothing written:\n%s" % msg)
            except Refuse as e:
                print("REFUSE %s: %s" % (name, e))
                return result(1, "REFUSED")
            print("%-4s ok to patch: hunks match verbatim, grace %d s (runsv timeout %d s, %s), patched text passes bash -n (%s)"
                  % (name, grace, timeout, tsrc, path))
            plan.append({"name": name, "path": path, "text": text, "new": new})

        todo = [p for p in plan if p["new"] is not None]
        if check_only:
            print("%s: nothing written." % ("--check" if a.check else "--dry-run"))
            return result(0, "CHECK OK (%s)" % ", ".join("%s: %s" % (p["name"], "will patch" if p["new"] else "already patched")
                                                         for p in plan))

        # ---- stage 2: backup first, then write (atomic replace) ------------
        done = []   # (path, original_text, mode) captured BEFORE each write
        try:
            for p in todo:
                bak = p["path"] + BACKUP_SUFFIX
                if not os.path.exists(bak):          # never overwrite an existing backup (stage 1 proved it equal)
                    shutil.copy2(p["path"], bak)
                    print("%-4s backup: %s" % (p["name"], bak))
                else:
                    print("%-4s backup already exists and matches, kept: %s" % (p["name"], bak))
                mode = os.stat(p["path"]).st_mode & 0o7777
                done.append((p["path"], p["text"], mode))
                write_atomic(p["path"], p["new"], mode)
                print("%-4s PATCHED %s (%d -> %d lines)" % (p["name"], p["path"], p["text"].count("\n"), p["new"].count("\n")))
        except Exception as e:
            print("ERROR during write: %s - rolling back from the original text held in memory" % e)
            rollback(done)
            return result(1, "REFUSED (write failed, rolled back)")

        # ---- stage 3: re-read and re-check what is now on disk -------------
        for p in plan:
            try:
                live = read_text(p["path"])
                if classify(p["name"], live) != "patched":
                    raise Refuse("markers missing after write")
                ok, msg = bash_syntax_ok(live, tmp)
                if not ok:
                    raise Refuse("bash -n failed on the live file:\n%s" % msg)
            except Refuse as e:
                print("POST-CHECK FAIL %s: %s - rolling back all written files" % (p["name"], e))
                rollback(done)
                return result(1, "REFUSED (post-check failed, rolled back)")
        if todo:
            print("F1 install OK. A running service keeps its OLD run script (and old trap) until runsv next")
            print("starts it; nothing was restarted. Cycle each service once, then prove with f1-proof.sh.")
            return result(0, "INSTALLED")
        return result(0, "ALREADY PATCHED")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def rollback(done):
    for path, original, mode in done:
        try:
            write_atomic(path, original, mode)
            print("rolled back %s" % path)
        except Exception as e:
            print("ROLLBACK FAILED for %s: %s - restore by hand from %s%s" % (path, e, path, BACKUP_SUFFIX))


if __name__ == "__main__":
    sys.exit(main())
