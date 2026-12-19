#!/usr/bin/env python3
"""install-f2.py - Phoenix fix F2: export LOGDIR next to SVDIR in the two scripts that launch runsvdir.

The runsvdir the restarter relaunches (job 9102) carried SVDIR but no LOGDIR. A NEW service's
stock svlogd logger runs `mkdir -p "$LOGDIR/sv/<name>"`; with LOGDIR empty it collapses to
/sv/<name> and the logger crash-loops. Existing services are unaffected (their runsv + loggers
predate the relaunch and keep the boot environment).

This patcher inserts, immediately after the existing `export SVDIR=...` line in BOTH files

    # F2 (phoenix f1f2) LOGDIR ...
    export LOGDIR=$PREFIX/var/log

    1. the Termux:Boot script        ~/.termux/boot/00-supervisor.sh
    2. the job-9102 restarter script  runsvdir-restarter.sh   (location: see --restarter)

The new line must land BEFORE the first service-daemon / runsvdir start line, so the patcher
refuses if the SVDIR export is missing, appears more than once, or comes after a start line.
Marker-checked (safe to run twice), backups <file>.pre-f2 made first (an EXISTING backup that
differs from the current file makes the patcher refuse), `bash -n` on the patched text before
anything is written (the scripts are bash). Both files are validated before either is written;
a failed write or post-check rolls back from the original text held in memory.

THIS DOES NOT RELAUNCH runsvdir and must not be followed by a hot relaunch (the six running
runsv hold their supervise locks; a second runsvdir would fight them). The proof is the next
cold boot: /proc/<runsvdir pid>/environ must then contain LOGDIR.

Usage:
    python3 install-f2.py                       # default locations
    python3 install-f2.py --check | --dry-run   # FIRST-CLASS: run every check, change nothing
    python3 install-f2.py --boot FILE --restarter FILE
Exit: 0 patched / already patched / check ok, 1 refused or failed, 2 usage.
The last line of output is always `RESULT: ...` (CHECK OK | INSTALLED | ALREADY PATCHED | REFUSED).
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

MARKER = "# F2 (phoenix f1f2) LOGDIR"
EXPORT_LINE = "export LOGDIR=$PREFIX/var/log"
BACKUP_SUFFIX = ".pre-f2"

SVDIR_RE = re.compile(r"^([ \t]*)export SVDIR=[^\n]*$", re.M)
LOGDIR_RE = re.compile(r"^[ \t]*(export[ \t]+)?LOGDIR=", re.M)
START_RE = re.compile(r"service-daemon[ \t]+start|(?:^|[\s;&|(])(?:nohup[ \t]+)?runsvdir[ \t]+-P\b", re.M)


class Refuse(Exception):
    pass


def comment_lines(indent):
    return (
        indent + MARKER + " (19 Dec 2026): runsvdir's svlogger needs LOGDIR; without it a NEW\n"
        + indent + "# service's svlogd logger collapses to /sv/<name> and crash-loops. Same value termux-services sets.\n"
    )


def patch_text(label, text):
    """Return (new_text or None if already patched). Raise Refuse when unsafe."""
    if MARKER in text:
        if EXPORT_LINE not in text:
            raise Refuse("%s: F2 marker present but the export line is not - half-patched, look by hand" % label)
        return None
    sv = list(SVDIR_RE.finditer(text))
    if not sv:
        raise Refuse("%s: no `export SVDIR=...` line found - refusing (expected it as a line of its own)" % label)
    if len(sv) > 1:
        raise Refuse("%s: %d `export SVDIR=` lines - ambiguous, refusing" % (label, len(sv)))
    m = sv[0]
    prior = LOGDIR_RE.search(text)
    if prior:
        line = text.count("\n", 0, prior.start()) + 1
        raise Refuse("%s: a LOGDIR assignment already exists at line %d (no F2 marker) - "
                     "refusing to guess; check by hand and, if it is right, nothing is needed" % (label, line))
    # the export must come before the first start line (comment lines ignored)
    body_starts = [s for s in START_RE.finditer(text)
                   if not text[text.rfind("\n", 0, s.start()) + 1:s.start()].lstrip().startswith("#")]
    if body_starts and body_starts[0].start() < m.start():
        line = text.count("\n", 0, body_starts[0].start()) + 1
        raise Refuse("%s: a service-daemon/runsvdir start line (line %d) comes BEFORE the SVDIR export - "
                     "inserting after SVDIR would be too late; refusing" % (label, line))
    if not body_starts:
        print("WARNING %s: no service-daemon/runsvdir start line recognised; inserted after SVDIR anyway" % label)
    insert_at = m.end()
    indent = m.group(1)
    return text[:insert_at] + "\n" + comment_lines(indent) + indent + EXPORT_LINE + text[insert_at:]


def bash_ok(text, workdir):
    bash = shutil.which("bash")
    if not bash:
        return False, "bash not found on PATH (the scripts are bash; refusing to fall back to sh -n)"
    p = os.path.join(workdir, "syntax-check.sh")
    with open(p, "w", newline="\n") as fh:
        fh.write(text)
    r = subprocess.run([bash, "-n", p], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    return r.returncode == 0, r.stdout.strip()


def write_atomic(path, text, mode):
    fd, tpath = tempfile.mkstemp(prefix=".f2.", dir=os.path.dirname(path))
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


def rollback(done):
    for path, original, mode in done:
        try:
            write_atomic(path, original, mode)
            print("rolled back %s" % path)
        except Exception as e:
            print("ROLLBACK FAILED for %s: %s - restore by hand from %s%s" % (path, e, path, BACKUP_SUFFIX))


def find_restarter(home, prefix):
    cands = [os.path.join(home, d, "runsvdir-restarter.sh") for d in
             ("", "bin", "scripts", ".termux", ".termux/tasks", "phoenix", "phoenix-restore", "runit")]
    cands.append(os.path.join(prefix, "bin", "runsvdir-restarter.sh"))
    hits = [c for c in cands if os.path.isfile(c)]
    return hits, cands


def main():
    ap = argparse.ArgumentParser(description="Phoenix F2: export LOGDIR beside SVDIR in 00-supervisor.sh and the restarter.")
    ap.add_argument("--boot", help="Termux:Boot script (default ~/.termux/boot/00-supervisor.sh)")
    ap.add_argument("--restarter", help="job-9102 restarter script (default: search the usual places)")
    ap.add_argument("--check", action="store_true", help="run every check; write nothing")
    ap.add_argument("--dry-run", action="store_true", help="same as --check")
    a = ap.parse_args()
    check_only = a.check or a.dry_run

    def result(code, msg):
        print("RESULT: " + msg)
        return code

    home = os.environ.get("HOME") or os.path.expanduser("~")
    prefix = os.environ.get("PREFIX", "/data/data/com.termux/files/usr")
    boot = a.boot or os.path.join(home, ".termux", "boot", "00-supervisor.sh")
    restarter = a.restarter
    if not restarter:
        hits, cands = find_restarter(home, prefix)
        if len(hits) == 1:
            restarter = hits[0]
        else:
            print("REFUSE: cannot pick the restarter script: %s." % (
                "found %d candidates: %s" % (len(hits), ", ".join(hits)) if hits else "not found in any of: " + ", ".join(cands)))
            print("Find the script job 9102 runs (termux-job-scheduler -p) and pass it with --restarter FILE.")
            return result(1, "REFUSED")

    targets = [("boot", boot), ("restarter", restarter)]
    tmp = tempfile.mkdtemp(prefix="install-f2-")
    plan = []
    try:
        for label, path in targets:
            try:
                if not os.path.isfile(path):
                    raise Refuse("%s: %s not found" % (label, path))
                with open(path, newline="") as fh:
                    text = fh.read()
                if "\r" in text:
                    raise Refuse("%s: CR characters in %s" % (label, path))
                new = patch_text(label, text)
                if new is not None:
                    bak = path + BACKUP_SUFFIX
                    if os.path.exists(bak):
                        with open(bak, newline="") as fh:
                            if fh.read() != text:
                                raise Refuse("%s: backup %s already exists and DIFFERS from the current file - a rollback from it "
                                             "would restore the wrong text. Move it aside (or compare the two) and re-run" % (label, bak))
                    ok, msg = bash_ok(new, tmp)
                    if not ok:
                        raise Refuse("%s: patched text fails bash -n, nothing written:\n%s" % (label, msg))
            except Refuse as e:
                print("REFUSE %s" % e)
                return result(1, "REFUSED")
            if new is None:
                print("%-9s already patched (F2 marker present) - %s" % (label, path))
            else:
                print("%-9s ok to patch: SVDIR export found once, precedes the start line, patched text passes bash -n (%s)" % (label, path))
            plan.append({"label": label, "path": path, "text": text, "new": new})

        todo = [p for p in plan if p["new"] is not None]
        if check_only:
            print("%s: nothing written." % ("--check" if a.check else "--dry-run"))
            return result(0, "CHECK OK (%s)" % ", ".join("%s: %s" % (p["label"], "will patch" if p["new"] else "already patched")
                                                         for p in plan))

        done = []   # (path, original_text, mode) captured BEFORE each write
        try:
            for p in todo:
                bak = p["path"] + BACKUP_SUFFIX
                if not os.path.exists(bak):
                    shutil.copy2(p["path"], bak)
                    print("%-9s backup: %s" % (p["label"], bak))
                else:
                    print("%-9s backup already exists and matches, kept: %s" % (p["label"], bak))
                mode = os.stat(p["path"]).st_mode & 0o7777
                done.append((p["path"], p["text"], mode))
                write_atomic(p["path"], p["new"], mode)
                print("%-9s PATCHED %s (+%d lines)" % (p["label"], p["path"], p["new"].count("\n") - p["text"].count("\n")))
        except Exception as e:
            print("ERROR during write: %s - rolling back from the original text held in memory" % e)
            rollback(done)
            return result(1, "REFUSED (write failed, rolled back)")

        for p in plan:
            with open(p["path"], newline="") as fh:
                live = fh.read()
            ok, msg = (MARKER in live and EXPORT_LINE in live), "marker/export missing after write"
            if ok:
                ok, msg = bash_ok(live, tmp)
            if not ok:
                print("POST-CHECK FAIL %s: %s - rolling back all written files" % (p["label"], msg))
                rollback(done)
                return result(1, "REFUSED (post-check failed, rolled back)")
        if todo:
            print("F2 install OK. NOTHING was relaunched (and do not hot-relaunch runsvdir). Proof = next cold boot:")
            print("  tr '\\0' '\\n' < /proc/$(pgrep -f '^(/data/data/com\\.termux/files/usr/bin/)?runsvdir( |$)')/environ | grep -E '^(SVDIR|LOGDIR)='")
            return result(0, "INSTALLED")
        return result(0, "ALREADY PATCHED")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
