#!/usr/bin/env python3
"""
release.py — byobu/trustmux release pipeline

Usage:
    ./release.py [rc]               # build and tag an RC (default, non-interactive)
    ./release.py [rc] --interactive # same, but prompt for confirmation at each step
    ./release.py final              # cut a full release
    ./release.py salsa-ci           # local Docker dry-run of the Debian Salsa CI
    ./release.py test-pr <PR#|branch>
        # Pre-merge PR review: runs the Phase 4 smoke test (build +
        # test_byobu.sh + mobile/tests) against an isolated `git worktree`
        # of the PR's head commit, entirely inside Docker. Never touches the
        # reviewer's checkout or host state (~/.local/state/trustmux, the
        # live tmux/byobu session, etc.) — use this instead of running
        # mobile/tests or any daemon-spawning code by hand on the host.

RC phases:
    1  Pre-flight checks
    2  Determine versions
    3  Push PyPI git tag (triggers GH Actions)
    4  Smoke test (Debian build)   ┐
    4b pip install smoke test      ├─ run in parallel
    4c Homebrew trustmux smoke test │
    4d Fedora Rawhide RPM build    │
    4e Homebrew byobu smoke test   │
    4f Salsa CI (gbp buildpackage) │
    4g Nix build + smoke test      │
    4h trustmux PWA end-to-end     │
    4i trustmux PWA on Android     ┘
    5  PPA source builds

Final skips phase 4 (smoke already passed on RC commit):
    6  GitHub pre-release
    7  Sign and upload (GPG sign + dput, interactive)

Final adds:
    5b Debian unstable source build (Docker) — RC no longer builds a Debian source package at
       all (dropped 2026-07-08 pending a decision on whether the mentors.debian.net/Salsa
       sponsorship path is still needed); final still does, for the real archive upload
    6c Ubuntu dev-series source build (Docker)  ┐
    6e Fedora Rawhide RPM build (Docker)        ┘ run in parallel with 5b
    6d Homebrew formula update
    GitHub release (non-prerelease, both byobu and trustmux tags)
    8  Regenerate PWA screenshots → commit + push trustmux-web
    9  Push release commit + tag to Debian Salsa (salsa/debian/latest); also
       writes a minimal "New upstream release" debian/changelog stanza (9c),
       folding any not-yet-uploaded stanzas (and their Closes:/LP: lines)
       into it so the next upload closes those bugs —
       debian/changelog is packaging-only per Andreas Tille's 2026-07-14
       guidance, so phase 2's version check requires a matching, non-empty
       curated entry already exist in the top-level ChangeLog file before this runs
"""

import argparse
import concurrent.futures
import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

BYOBU_SRC = Path(__file__).resolve().parent.parent


def read_configure_ac_version():
    """Return (pkg, version) parsed from configure.ac's AC_INIT.

    configure.ac is the single source of truth for the upstream version.
    Debian packaging (debian/) lives only on salsa/debian/latest — see
    .maintainer/DEBIAN_PACKAGING_CONTEXT.md.
    """
    text = (BYOBU_SRC / "configure.ac").read_text()
    m = re.search(r"AC_INIT\(\[([^\]]+)\], \[([^\]]+)\]", text)
    if not m:
        die("Cannot find AC_INIT version in configure.ac")
    return m.group(1), m.group(2)


def _changelog_top_entry() -> str | None:
    """Version named by the top-level ChangeLog's newest stanza, or None if the
    file is missing or its top line does not parse.

    Shared by determine_versions()'s two ChangeLog checks: a non-blocking
    reminder on every rc (so a curated entry accretes incrementally, alongside
    the work, rather than being reconstructed from memory under pressure at
    final) and the hard gate on final itself.
    """
    changelog_path = BYOBU_SRC / "ChangeLog"
    if not changelog_path.exists():
        return None
    m = re.search(r"^byobu \(([^)]+)\)", changelog_path.read_text(), re.MULTILINE)
    return m.group(1) if m else None


def _changelog_top_body() -> str:
    """Text of the top-level ChangeLog's newest stanza, heading excluded.

    The heading alone proves nothing: open_dev() writes the next version's
    'UNRELEASED' heading the moment development opens, so a version-only
    check passes on an empty entry -- which is exactly how 7.22 shipped
    with no release notes at all.
    """
    changelog_path = BYOBU_SRC / "ChangeLog"
    if not changelog_path.exists():
        return ""
    parts = re.split(r"^byobu \([^)]+\).*$", changelog_path.read_text(),
                     maxsplit=2, flags=re.MULTILINE)
    return parts[1].strip() if len(parts) > 1 else ""


def fold_debian_changelog(path: Path, pkg: str, base_ver: str,
                          fullname: str, email: str) -> None:
    """Make debian/changelog's top stanza '{base_ver}-1 UNRELEASED', folding
    every not-yet-uploaded stanza into it.

    Debian closes bugs (and Launchpad, on sync, marks LP bugs fixed) only
    from the stanzas an upload's .changes covers, which by default is just
    the top one. Stacking a fresh stanza on top of an UNRELEASED one --
    what a plain `dch --newversion` does -- strands every Closes:/LP: line
    added since the last upload one stanza down, where no upload will ever
    see it. That happened on 7.21 and 7.22, after each round of Debian bug
    triage. Standard Debian practice is one stanza per upload, so collapse
    all the leading UNRELEASED stanzas into the new one, keeping every
    bullet except their "New upstream release" placeholders.
    """
    from email.utils import formatdate
    text = path.read_text()
    stanzas = re.split(r"(?m)^(?=\S+ \()", text)
    stanzas = [s for s in stanzas if s.strip()]
    pending, rest = [], stanzas
    while rest and re.match(r"\S+ \([^)]+\) UNRELEASED;", rest[0]):
        pending.append(rest[0])
        rest = rest[1:]

    upstream_vers, bullets = [], []
    for s in pending:
        ver = re.match(r"\S+ \(([^)]+)\)", s).group(1)
        uv = re.sub(r"-[^-]*$", "", ver)
        if uv not in upstream_vers:
            upstream_vers.append(uv)
        body = [l for l in s.splitlines()[1:]
                if l.strip() and not l.startswith(" -- ")]
        keep, placeholder, skipping = [], [], False
        for l in body:
            if l.startswith("  * "):
                skipping = l.startswith("  * New upstream release")
            (placeholder if skipping else keep).append(l)
        bullets.extend(keep)
        # A stanza folded earlier names its versions in the placeholder
        # ("New upstream releases 7.20, 7.21 and 7.22"); keep them.
        m = re.search(r"New upstream releases (.*?)\. See", " ".join(placeholder))
        for uv in re.findall(r"[0-9][0-9.~a-z]*[0-9]", m.group(1) if m else ""):
            if uv not in upstream_vers:
                upstream_vers.append(uv)
    if base_ver not in upstream_vers:
        upstream_vers.insert(0, base_ver)
    upstream_vers.sort(key=lambda s: [int(x) if x.isdigit() else x
                                      for x in re.split(r"[.~]", s)])

    if len(upstream_vers) == 1:
        first = ["  * New upstream release. See /usr/share/doc/byobu/changelog for",
                 "    upstream changes."]
    else:
        vers = ", ".join(upstream_vers[:-1]) + " and " + upstream_vers[-1]
        first = [f"  * New upstream releases {vers}. See",
                 "    /usr/share/doc/byobu/changelog for upstream changes."]
    stamp = formatdate(localtime=True)
    top = (f"{pkg} ({base_ver}-1) UNRELEASED; urgency=medium\n\n"
           + "\n".join(first + bullets) + "\n\n"
           + f" -- {fullname} <{email}>  {stamp}\n\n")
    path.write_text(top + "".join(rest))

# Set to True by --interactive; when False all confirm() calls auto-proceed.
_interactive = False


# ── thread-local stdout (parallel output capture) ──────────────────────────
#
# Parallel phase threads set _tls.buf to a StringIO.  All print() calls and
# subprocess runs in that thread then write into the buffer instead of the
# real terminal.  The main thread replays each buffer in phase order after
# all parallel phases have joined, giving clean, interleave-free output.

_tls = threading.local()


class _TLSStdout:
    """sys.stdout shim: routes writes to a per-thread StringIO when set."""

    def __init__(self, real):
        self._real = real

    def _buf(self):
        return getattr(_tls, "buf", None)

    def write(self, s):
        b = self._buf()
        (b if b is not None else self._real).write(s)

    def flush(self):
        if self._buf() is None:
            self._real.flush()

    def isatty(self):
        return False if self._buf() is not None else self._real.isatty()

    def fileno(self):
        return self._real.fileno()


sys.stdout = _TLSStdout(sys.stdout)


# ── helpers ────────────────────────────────────────────────────────────────

def run(cmd, check=True, capture=False, **kwargs):
    kw = dict(text=True, **kwargs)
    if capture:
        kw.update(stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return subprocess.run(cmd, shell=isinstance(cmd, str), check=check, **kw)
    # In a parallel phase thread, pipe subprocess output into the thread buffer
    # so it is replayed in-order with the rest of that phase's output.
    buf = getattr(_tls, "buf", None)
    if buf is not None:
        kw.update(stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        # check=False here regardless of the caller's `check`: subprocess.run's
        # own check=True raises from inside the call, before this function ever
        # reaches the buf.write() below -- silently discarding exactly the
        # output a failure needs to be diagnosable. Do the check ourselves,
        # after capturing.
        result = subprocess.run(cmd, shell=isinstance(cmd, str), check=False, **kw)
        buf.write(result.stdout or "")
        if check and result.returncode != 0:
            short = (cmd[0] if isinstance(cmd, list) else str(cmd).split()[0])
            buf.write(f"\n[exit {result.returncode}] {short}\n")
            raise subprocess.CalledProcessError(result.returncode, cmd, result.stdout)
        return result
    return subprocess.run(cmd, shell=isinstance(cmd, str), check=check, **kw)


def run_phases_parallel(labeled_fns, log_dir=None):
    """Run phase functions concurrently; replay each section's captured output
    in-order after all phases complete.

    labeled_fns: list of (label, callable).  Callables must be thread-safe.
    A single-element list is run directly with no threading overhead.
    log_dir: optional Path; each phase's full output is written to
             {log_dir}/{label}.log so failures are diagnosable after the run.
    """
    if not labeled_fns:
        return
    if len(labeled_fns) == 1:
        labeled_fns[0][1]()
        return

    labels = [l for l, _ in labeled_fns]
    print(f"\n  ⟳ Launching in parallel: {', '.join(labels)}")

    outcomes = {}  # label → (output_str, exc_or_None)

    def _run_one(label, fn):
        buf = io.StringIO()
        _tls.buf = buf
        try:
            fn()
            outcomes[label] = (buf.getvalue(), None)
        except BaseException as exc:
            outcomes[label] = (buf.getvalue(), exc)
        finally:
            _tls.buf = None

    threads = [
        threading.Thread(target=_run_one, args=(l, f), name=l)
        for l, f in labeled_fns
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    any_failed = False
    failed_logs = []
    for label in labels:
        out, exc = outcomes.get(label, ("", RuntimeError("phase did not run")))
        ok = exc is None
        marker = "✓" if ok else "✗"
        print(f"\n── {marker} {label} " + "─" * max(0, 55 - len(label)))
        if out.strip():
            for line in out.rstrip().splitlines():
                print(f"  {line}")
        if not ok:
            if isinstance(exc, SystemExit):
                print(f"  ✗ {label}: aborted (see stderr above)")
            else:
                print(f"  ✗ {label}: {exc}")
            any_failed = True
        if log_dir is not None:
            slug = label.replace(" ", "-").replace("/", "-")
            log_path = Path(log_dir) / f"{slug}.log"
            with open(log_path, "w") as lf:
                lf.write(out)
                if not ok:
                    if isinstance(exc, subprocess.CalledProcessError):
                        short = (exc.cmd[0] if isinstance(exc.cmd, list)
                                 else str(exc.cmd).split()[0])
                        lf.write(f"\n--- FAILED (exit {exc.returncode}): {short}\n")
                        extra = (exc.output or "").strip()
                        if extra and extra not in out:
                            lf.write(f"--- subprocess output ---\n{extra}\n")
                    else:
                        lf.write(f"\n--- FAILED: {exc}\n")
            if not ok:
                print(f"  (full log: {log_path})")
                failed_logs.append(log_path)

    if any_failed:
        print("\n✗  Failed phase logs:")
        for p in failed_logs:
            print(f"     {p}")
        die("One or more parallel phases failed (see output above).")


def die(msg):
    print(f"\n✗  {msg}", file=sys.stderr)
    sys.exit(1)


def _agent_state(*args):
    """Tell byobu's window list (and Trustmux) what this run is doing, as a
    coding agent does (byobu-agent-state(1)): a question waiting on you shows
    as ?, instead of the shell's turning mark. Only inside tmux, and never
    in the way: any failure is ignored."""
    if not os.environ.get("TMUX_PANE") or not shutil.which("byobu-agent-state"):
        return
    try:
        subprocess.run(["byobu-agent-state", *args], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
    except Exception:
        pass


def ask(question):
    """input(), with this pane marked blocked on the question until it is
    answered (then working again: the shell's own hook says done or failed
    when the run ends)."""
    _agent_state("blocked", " ".join(question.split()))
    try:
        return input(question)
    finally:
        _agent_state("working", "")    # the question, answered, goes


def confirm(prompt, skippable=False, always=False):
    """Prompt the user to proceed, skip, or abort.

    In non-interactive mode (default) auto-proceeds without prompting,
    unless always=True: that is for the one step that puts the maintainer's
    signature on artifacts and publishes them, which must never happen
    without a human reading what is about to be signed.
    Returns True  — user chose to proceed (y/yes), or auto-proceed.
    Returns False — user chose to skip this step (s/skip); only when skippable=True.
    Calls die()   — user chose to abort (anything else).
    """
    if not _interactive and not always:
        print(f"\n  (auto-proceeding: {prompt[:60]}{'…' if len(prompt) > 60 else ''})")
        return True
    if always and not sys.stdin.isatty():
        die("This step needs an explicit yes from a terminal and stdin is not one.\n"
            "  Re-run from an interactive shell (or with -i).")
    opts = "[y/s/N]" if skippable else "[y/N]"
    ans = ask(f"\n{prompt} {opts} ").strip().lower()
    if ans in ("y", "yes"):
        return True
    if skippable and ans in ("s", "skip"):
        print("  (skipped)")
        return False
    die("Aborted.")


def banner(msg):
    w = 62
    print(f"\n{'━' * w}\n  {msg}\n{'━' * w}")


def section(msg):
    print(f"\n── {msg} " + "─" * max(0, 58 - len(msg)))


# ── phase resumption ──────────────────────────────────────────────────────

# Canonical phase order (6b is an alias for 5b; 6e is Fedora RPM, runs with 5b/6c)
_PHASE_ORDER = ["3", "4", "5", "5b", "6c", "6e", "6", "6d", "7", "8", "9"]

def _phase_idx(phase):
    if phase == "6b":
        phase = "5b"
    return _PHASE_ORDER.index(phase)


def should_run(phase, start_from):
    if start_from is None:
        return True
    return _phase_idx(phase) >= _phase_idx(start_from)


# ── phase 1: pre-flight ────────────────────────────────────────────────────

def _extract_bashrc_var(key):
    bashrc = Path("~/.bashrc").expanduser().read_text()
    m = re.search(rf"export {key}=['\"]?([^'\"#\n]+)['\"]?", bashrc)
    return m.group(1).strip() if m else ""


def load_identity():
    section("Phase 1: Pre-flight checks")
    identity = {
        "DEBEMAIL":    _extract_bashrc_var("DEBEMAIL"),
        "DEBFULLNAME": _extract_bashrc_var("DEBFULLNAME"),
        "GPGKEY":      _extract_bashrc_var("GPGKEY"),
    }
    for k, v in identity.items():
        print(f"  {k}={v}")

    if not all(identity.values()):
        die(
            "Missing identity in ~/.bashrc. Add:\n"
            "  export DEBFULLNAME='Your Name'\n"
            "  export DEBEMAIL='you@example.com'\n"
            "  export GPGKEY='<your GPG key fingerprint>'\n\n"
            "  Note: DEBEMAIL must match your Debian Developer keyring entry.\n"
            "  Debian ftp-master silently drops uploads with a mismatched address."
        )

    return identity


def check_salsa_sync(mode):
    """Verify Salsa is reachable and its packaging branches exist.

    debian/ lives only on salsa/debian/latest, maintained there directly —
    this repo's master has no ancestor relationship to it (see
    .maintainer/DEBIAN_PACKAGING_CONTEXT.md), so there is nothing to
    reconcile against local history.  Phase 9 merges into it via gbp
    import-orig, which fails loudly on its own if something is wrong;
    this check just catches an unreachable remote or a missing branch
    early, before the rest of the pipeline runs.
    """
    section("Phase 1: Salsa sync check")
    r = run(
        ["git", "-C", str(BYOBU_SRC), "fetch", "salsa"],
        check=False, capture=True,
    )
    if r.returncode != 0:
        msg = "salsa remote unreachable"
        if mode == "final":
            die(f"{msg} — required for final release (Phase 9 pushes to Salsa).")
        print(f"  (⚠ {msg} — skipping sync check)")
        return

    for branch in ("debian/latest", "upstream/latest"):
        ref = run(
            ["git", "-C", str(BYOBU_SRC), "rev-parse", f"salsa/{branch}"],
            capture=True, check=False,
        )
        if ref.returncode != 0:
            msg = f"salsa/{branch} not found"
            if mode == "final":
                die(f"{msg} — has it been created on Salsa?")
            print(f"  (⚠ {msg})")
        else:
            print(f"  ✓ salsa/{branch} found ({ref.stdout.strip()[:10]})")


def check_tools(mode="rc"):
    required = ["dput", "debsign", "git", "docker", "python3", "gh"]
    if mode == "final":
        required.append("gbp")   # needed for gbp import-orig → upstream/latest
    missing = [t for t in required if not shutil.which(t)]
    if missing:
        die(f"Missing tools: {' '.join(missing)}\n"
            "  sudo apt install devscripts dput gh git-buildpackage")
    print(f"  Tools OK: {' '.join(required)}")


def check_uv_lock_fresh():
    """Refuse to release if mobile/uv.lock is out of sync with pyproject.toml.

    mobile/uv.lock drifted for months after 68a68a0a raised the tornado floor
    to clear GHSA-pw6j-qg29-8w7f: pyproject.toml required >=6.5.7 but the
    committed lock still resolved 6.5.6, because nothing regenerates the lock
    mid-cycle when a dependency floor changes there. open_dev() now
    regenerates it at the start of every cycle, but that alone would not have
    caught this — the floor bump happened mid-cycle, not at open-dev. This is
    the backstop: any RC or final build fails loudly, immediately, rather
    than shipping — or worse, silently leaving a stale Dependabot alert open
    — again.
    """
    section("Phase 1: uv.lock freshness check")
    uv = shutil.which("uv")
    if not uv:
        die("uv not found — required to verify mobile/uv.lock is in sync.\n"
            "  https://docs.astral.sh/uv/getting-started/installation/")
    r = run([uv, "lock", "--check"], check=False, capture=True,
            cwd=str(BYOBU_SRC / "mobile"))
    if r.returncode != 0:
        die("mobile/uv.lock is out of sync with mobile/pyproject.toml.\n"
            f"{r.stdout}{r.stderr}\n"
            "  Fix with:  cd mobile && uv lock && git commit -am 'mobile: refresh uv.lock'")
    print("  mobile/uv.lock is up to date with pyproject.toml")


def _version_tuple(s):
    return tuple(int(p) for p in s.split(".") if p.isdigit())


def check_homebrew_resources_fresh():
    """Refuse to release if the Homebrew formula's bundled resources have
    fallen below mobile/pyproject.toml's dependency floors.

    homebrew/Formula/trustmux.rb pins its own url/sha256 per resource
    (tornado, cryptography, …), separate from mobile/uv.lock — update_homebrew()
    only ever rewrites the top-level trustmux package's url/sha256/version at
    release time and copies the rest of this repo's formula verbatim, so
    these resource pins drift independently and silently: Dependabot does not
    parse Ruby resource blocks, so a vulnerable pin here raises no alert at
    all. Found by hand while chasing GHSA-pw6j-qg29-8w7f (09362753):
    tornado was still pinned to the pre-fix 6.5.6, and cryptography to
    48.0.1, which is still vulnerable to GHSA-6vqw-3v5j-54x4 even though it
    postdates the >=43.0 floor that was in pyproject.toml at the time.
    """
    section("Phase 1: Homebrew resource freshness check")
    formula_path = BYOBU_SRC / "homebrew/Formula/trustmux.rb"
    formula = formula_path.read_text()
    resources = dict(re.findall(
        r'resource "([a-zA-Z0-9_-]+)" do\s*\n\s*url "[^"]*-([0-9][0-9.]*)\.tar\.gz"',
        formula,
    ))

    pyproject = (BYOBU_SRC / "mobile" / "pyproject.toml").read_text()
    # A dependency may carry environment markers and appear more than once
    # (tornado: >=6.6 on Python 3.11+, >=6.5.8 below). The formula pins one
    # modern Python, so hold its resources to the highest floor listed.
    floors = {}
    for name, floor in re.findall(r'"([a-zA-Z0-9_-]+)>=([0-9.]+)[";]', pyproject):
        if name not in floors or _version_tuple(floor) > _version_tuple(floors[name]):
            floors[name] = floor

    stale = []
    for name, floor in floors.items():
        pinned = resources.get(name)
        if pinned is None:
            continue   # not bundled as a Homebrew resource (e.g. stdlib-only dep)
        if _version_tuple(pinned) < _version_tuple(floor):
            stale.append(f"    {name}: formula has {pinned}, pyproject.toml requires >={floor}")
    if stale:
        die("homebrew/Formula/trustmux.rb resource(s) below pyproject.toml's floor:\n"
            + "\n".join(stale) +
            "\n  Bump the resource url/sha256 by hand (fetch from "
            "https://pypi.org/pypi/<name>/<version>/json).")
    print(f"  Homebrew resources OK: {', '.join(sorted(resources))}")


def check_rpm_spec_fresh():
    """Refuse to release if rpm/byobu.spec's %files list is missing a trustmux
    module that mobile/Makefile.am actually installs.

    Same drift shape as uv.lock and the Homebrew resources, a third time:
    rpm/byobu.spec hand-lists every trustmux/*.py file under %{trustmuxlibdir}
    rather than globbing the directory, so a new module has to be added there
    by hand too. Found the hard way cutting 7.17-rc3: mobile/Makefile.am's
    dist_trustmuxmod_DATA had _paths.py and _advertise.py (added by #123/#126)
    but the spec's %files did not, so rpmbuild refused the package outright --
    "Installed (but unpackaged) file(s) found" -- rather than silently
    shipping something broken. Good failure mode, but one Phase 1 should catch
    before a multi-hour parallel build phase does.
    """
    section("Phase 1: RPM spec freshness check")
    makefile = (BYOBU_SRC / "mobile" / "Makefile.am").read_text()
    m = re.search(r"dist_trustmuxmod_DATA\s*=\s*\\(.*?)\n\n", makefile, re.S)
    if not m:
        die("mobile/Makefile.am: could not find dist_trustmuxmod_DATA — "
            "check_rpm_spec_fresh()'s parsing has fallen out of sync with it.")
    installed = set(re.findall(r"trustmux/(\w+\.py)", m.group(1)))

    spec = (BYOBU_SRC / "rpm" / "byobu.spec").read_text()
    packaged = set(re.findall(r"%\{trustmuxlibdir\}/trustmux/(\w+\.py)", spec))

    missing = sorted(installed - packaged)
    if missing:
        die("rpm/byobu.spec's %files is missing trustmux module(s) that "
            "mobile/Makefile.am installs:\n"
            + "\n".join(f"    {name}" for name in missing) +
            "\n  Add %{trustmuxlibdir}/trustmux/<name> to rpm/byobu.spec's %files.")
    print(f"  rpm/byobu.spec OK: {len(packaged)} trustmux modules packaged")


def prewarm_gpg(identity):
    """Sign a throwaway blob to unlock the gpg-agent now, before the long builds start.

    The passphrase is cached in the agent for the debsign calls in phase 7,
    so the user is not interrupted mid-release.
    """
    import tempfile
    section("Phase 1b: GPG pre-warm (cache passphrase before builds start)")
    gpgkey = identity["GPGKEY"]
    print(f"  Key: {gpgkey}")
    print(f"  Enter passphrase now — gpg-agent will serve it automatically in phase 7.")
    with tempfile.NamedTemporaryFile(suffix=".txt", delete=False) as f:
        f.write(b"byobu release gpg pre-warm\n")
        tmpfile = Path(f.name)
    sig = Path(str(tmpfile) + ".asc")
    try:
        run(["gpg", "--armor", "--detach-sign", "-u", gpgkey,
             "--output", str(sig), str(tmpfile)])
        print(f"  ✓ GPG agent unlocked — passphrase cached")
    finally:
        tmpfile.unlink(missing_ok=True)
        sig.unlink(missing_ok=True)


# Everything the pipeline writes and later reads back -- build output, clones,
# tarballs -- lives under here rather than /tmp.  /tmp is shared, and a
# predictable name there (/tmp/byobu-release-7.19, /tmp/homebrew-trustmux)
# can be created first by any other local user: a planted .deb would then be
# what "sudo dpkg -i" installs, a planted .git/config would run their hooks
# under the maintainer's account.  A directory under $HOME that we create
# 0700 has neither problem.
RELEASE_CACHE = Path.home() / ".cache" / "byobu-release"


def private_dir(path: Path) -> Path:
    """Create path 0700 if missing; refuse it if it is not ours or is loose."""
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    st = path.stat()
    if st.st_uid != os.getuid():
        die(f"{path} is owned by uid {st.st_uid}, not by you — refusing to use it.")
    if st.st_mode & 0o077:
        die(f"{path} is mode {st.st_mode & 0o777:04o}; it must be 0700 "
            f"(chmod 700 {path}) — its contents get installed as root and signed.")
    if path.is_symlink():
        die(f"{path} is a symlink — refusing to use it.")
    return path


def find_tap(name, mode):
    """Locate or clone a dustinkirkland/homebrew-{name} tap. Returns None for rc."""
    if mode == "rc":
        return None
    expected = f"dustinkirkland/homebrew-{name}"
    for d in [
        Path.home() / f"src/homebrew-{name}",
        Path.home() / f"homebrew-{name}",
        RELEASE_CACHE / f"homebrew-{name}",
    ]:
        if not (d / ".git").is_dir():
            continue
        # git pull/commit/push run whatever this checkout's config and hooks
        # say, and push to wherever "origin" points: make sure it is ours and
        # really is the tap before touching it.
        if d.stat().st_uid != os.getuid():
            die(f"{d} is not owned by you — refusing to use it as the {name} tap.")
        origin = run(["git", "-C", str(d), "remote", "get-url", "origin"],
                     capture=True, check=False).stdout.strip()
        if expected not in origin:
            die(f"{d} has origin {origin!r}, not {expected} — refusing to use it.")
        print(f"  Homebrew tap ({name}): {d}")
        return d
    tap = private_dir(RELEASE_CACHE) / f"homebrew-{name}"
    run(["git", "clone", f"git@github.com:{expected}.git", str(tap)])
    return tap


# ── phase 2: versions ─────────────────────────────────────────────────────

def ubuntu_series():
    """Return (supported, devel, devel_status) Ubuntu series names.

    Launchpad is authoritative: the host's distro-info-data lags behind each
    Ubuntu release (on 26.10 release week it still listed stonking as the
    newest series and `ubuntu-distro-info --devel` failed), and the old
    hardcoded fallback then pointed final uploads at a released series.
    ubuntu-distro-info is only a fallback for when Launchpad is unreachable,
    and must then actually know a devel series (--devel fails when stale).
    supported excludes the devel series; it's what the PPA builds for.
    """
    try:
        def lp(url):
            return json.loads(urllib.request.urlopen(url, timeout=30).read())
        devel = lp("https://api.launchpad.net/1.0/ubuntu")["current_series_link"].rsplit("/", 1)[1]
        entries = lp("https://api.launchpad.net/1.0/ubuntu/series")["entries"]
        status = {e["name"]: e["status"] for e in entries}
        supported = [
            e["name"]
            for e in sorted(entries, key=lambda e: float(e.get("version") or "0"))
            if e["status"] in ("Current Stable Release", "Supported")
            and float(e.get("version") or "0") >= 22.04
        ]
        if devel not in status or devel in supported or not supported:
            raise RuntimeError(f"implausible Launchpad series data: devel={devel}")
        return supported, devel, status[devel]
    except Exception as e:
        print(f"  (Launchpad series query failed: {e} — falling back to ubuntu-distro-info)")
    try:
        supported = run(["ubuntu-distro-info", "--supported"], capture=True).stdout.split()
        devel = run(["ubuntu-distro-info", "--devel"], capture=True, check=False).stdout.strip()
    except (FileNotFoundError, subprocess.CalledProcessError):
        supported, devel = [], ""
    if not devel:
        die("Could not determine the Ubuntu development series: Launchpad is unreachable\n"
            "  and ubuntu-distro-info has no devel series (update distro-info-data).")
    supported = [s for s in supported if s != devel]
    return supported, devel, "unknown (from distro-info)"


def determine_versions(mode, resume=False):
    section("Phase 2: Determine versions")

    # Guard: refuse to release if HEAD is an open-dev bump commit.
    # open-dev bumps the version and commits "bump version to X.Y and open for
    # development".  If the release pipeline runs while HEAD is that commit,
    # the release tag lands on the version-bump commit rather than on real
    # development work — which is what happened with trustmux-v7.8.
    head_msg = run(
        ["git", "-C", str(BYOBU_SRC), "log", "--format=%s", "-1"],
        capture=True,
    ).stdout.strip()
    if re.match(r"^bump version to .* and open for development$", head_msg):
        die(
            f"HEAD is an open-dev bump commit: '{head_msg}'\n"
            f"  Release tags must not land on a version-bump commit.\n"
            f"  Either:\n"
            f"    • Add development commits before running the release pipeline, or\n"
            f"    • Run the release pipeline BEFORE running 'open-dev'."
        )
    print(f"  HEAD: {head_msg[:60]}")

    # Canonical base version from configure.ac (single source of truth —
    # debian/ lives only on salsa/debian/latest, not in this repo).
    pkg, base_ver = read_configure_ac_version()
    print(f"  Package:      {pkg}")
    print(f"  Base version: {base_ver}")

    if mode == "rc":
        # RC number: next after the highest existing trustmux-v{base_ver}rcN git tag
        r = run(
            ["git", "-C", str(BYOBU_SRC), "tag", "--list", f"trustmux-v{base_ver}rc*"],
            capture=True,
        )
        existing = [
            int(m.group(1))
            for tag in r.stdout.splitlines()
            for m in [re.search(r"rc(\d+)$", tag)]
            if m
        ]
        if resume:
            # Phase 3 (push_pypi_tag) already pushed the tag for the run being
            # resumed, so "next after highest" would skip ahead to a new RC
            # number whose byobu-release-* dir was never built. Reuse the
            # highest existing tag instead of incrementing past it.
            if not existing:
                die(
                    f"--start-from: no existing trustmux-v{base_ver}rc* tag found "
                    f"to resume.\n  Run without --start-from first to create one."
                )
            rc_num = max(existing)
        else:
            rc_num = (max(existing) if existing else 0) + 1
        pypi_version = f"{base_ver}rc{rc_num}"
        # 0-prefix: 7.1~0rc1~noble1 < 7.1~noble1 in dpkg ordering
        ppa_base = f"{base_ver}~0rc{rc_num}"
        # Unused for rc (no Debian source package built for RC anymore) — kept only so
        # the dict shape matches final's; harmless if referenced.
        deb_exp_version = f"{base_ver}~0rc{rc_num}-1"
        ubuntu_ver = None
        print(f"  RC:           {rc_num}  →  trustmux-v{pypi_version}")
        print(f"  PPA base:     {ppa_base}~{{series}}1")

        # Non-blocking: nudge toward writing the curated ChangeLog entry
        # incrementally, across the rc's that lead up to a release, rather
        # than reconstructing it from git log under pressure right before
        # final -- which is the hard gate below, and does block.
        top = _changelog_top_entry()
        if top == base_ver and _changelog_top_body():
            print(f"  ChangeLog:    top entry already covers {base_ver} ✓")
        elif top == base_ver:
            print(f"  ChangeLog:    {base_ver} entry is still empty — add curated "
                  f"bullets before running final (final refuses an empty entry).")
        else:
            print(f"  ChangeLog:    top entry is {top!r}, not yet {base_ver!r} — "
                  f"remember to add/extend a curated entry before running final.")
    else:
        pypi_version = base_ver
        ppa_base = base_ver
        deb_exp_version = f"{base_ver}-1"
        ubuntu_ver = f"{base_ver}-0ubuntu1"
        print(f"  PyPI version: {pypi_version}")
        print(f"  PPA base:     {ppa_base}~{{series}}1")
        print(f"  Debian unstable: {deb_exp_version}")
        print(f"  Ubuntu:       {ubuntu_ver}")

        # ChangeLog currency check. push_salsa() only ever writes a minimal
        # "New upstream release" debian/changelog stanza (packaging-only,
        # per Andreas Tille's 2026-07-14 guidance) — the curated upstream
        # release notes belong in the top-level ChangeLog file, and nothing
        # in this pipeline can write good bullets for you. Catch a forgotten
        # entry here rather than shipping a release with a stale ChangeLog.
        # (The rc branch above prints a non-blocking reminder of the same
        # check throughout the cycle; this is the hard gate.)
        top = _changelog_top_entry()
        if top != base_ver:
            found = top if top is not None else "(no entry found)"
            die(
                f"ChangeLog's top entry is {found!r}, expected {base_ver!r}.\n"
                f"  Add a curated 'byobu ({base_ver}) {{date}}  {{name}} <{{email}}>' "
                f"stanza to {BYOBU_SRC / 'ChangeLog'} before running final — "
                f"debian/changelog only ever gets a one-line placeholder."
            )
        if not _changelog_top_body():
            die(
                f"ChangeLog's {base_ver} entry has a heading but no bullets.\n"
                f"  Write the curated release notes under 'byobu ({base_ver})' in "
                f"{BYOBU_SRC / 'ChangeLog'} before running final."
            )
        print(f"  ChangeLog:    top entry matches {base_ver} and has notes ✓")

        # open_dev() stamps a fresh heading as "UNRELEASED" so a curated
        # entry always has a correctly-versioned home from day one (see
        # that function); replace it with the real date now, at the point
        # the version is actually being cut. Committed immediately: the tag
        # push_pypi_tag() creates next tags whatever HEAD is at that point,
        # and every build downstream of it (PPA, Homebrew, GitHub's own
        # archive of the tag) pulls from committed git state, not the
        # working tree -- an uncommitted edit here would ship "UNRELEASED"
        # regardless of what this printed.
        changelog_path = BYOBU_SRC / "ChangeLog"
        changelog_text = changelog_path.read_text()
        unreleased_heading = f"byobu ({base_ver}) UNRELEASED"
        if unreleased_heading in changelog_text:
            today = time.strftime("%Y-%m-%d")
            changelog_path.write_text(
                changelog_text.replace(unreleased_heading,
                                       f"byobu ({base_ver}) {today}", 1))
            run(["git", "-C", str(BYOBU_SRC), "add", "ChangeLog"])
            run(["git", "-C", str(BYOBU_SRC), "commit",
                 "-m", f"ChangeLog: stamp {today} release date for {base_ver}"])
            print(f"  ChangeLog:    stamped and committed release date {today}")

        # rpm/byobu.spec's Version:/%changelog drift silently otherwise (GH
        # #164): build_fedora_rpm() already patches Version/Release into a
        # throwaway copy of the spec at build time via sed, so a stale
        # committed value here has never broken an actual RPM build -- it
        # just means the spec file checked into the repo (and baked into
        # this tag's GitHub release tarball, which Fedora dist-git syncs
        # from) silently lies about what version it packages. Committed here,
        # before push_pypi_tag() cuts the tag, for the same reason as the
        # ChangeLog stamp above: downstream only ever sees committed state.
        # Minimal one-line stanza, matching push_salsa()'s debian/changelog
        # placeholder -- no hand-curated highlights; those belong solely in
        # the top-level ChangeLog now (see the ChangeLog-currency gate above).
        spec_path = BYOBU_SRC / "rpm" / "byobu.spec"
        spec_text = spec_path.read_text()
        m = re.search(r"^Version:\s*(\S+)", spec_text, re.MULTILINE)
        if not m:
            die("rpm/byobu.spec: could not find a Version: line — "
                "the final-mode version-bump logic has fallen out of sync with it.")
        spec_ver = m.group(1)
        if spec_ver == base_ver:
            print(f"  rpm/byobu.spec: already at {base_ver} ✓")
        else:
            fullname = _extract_bashrc_var("DEBFULLNAME")
            email = _extract_bashrc_var("DEBEMAIL")
            if not fullname or not email:
                die("Missing identity in ~/.bashrc for the rpm/byobu.spec "
                    "changelog stanza. Add:\n"
                    "  export DEBFULLNAME='Your Name'\n"
                    "  export DEBEMAIL='you@example.com'")
            spec_text = re.sub(r"^Version:\s*\S+", f"Version:\t{base_ver}",
                                spec_text, count=1, flags=re.MULTILINE)
            spec_text = re.sub(r"^Release:\s*\S+", "Release:\t1%{?dist}",
                                spec_text, count=1, flags=re.MULTILINE)
            today_rpm = time.strftime("%a %b %d %Y")
            marker = "%changelog\n"
            idx = spec_text.index(marker) + len(marker)
            entry = (
                f"* {today_rpm} {fullname} <{email}> - {base_ver}-1\n"
                f"- Update to {base_ver}; see the upstream ChangeLog for full details.\n\n"
            )
            spec_text = spec_text[:idx] + entry + spec_text[idx:]
            spec_path.write_text(spec_text)
            run(["git", "-C", str(BYOBU_SRC), "add", "rpm/byobu.spec"])
            run(["git", "-C", str(BYOBU_SRC), "commit",
                 "-m", f"rpm/byobu.spec: update to {base_ver}"])
            print(f"  rpm/byobu.spec: {spec_ver} → {base_ver}, changelog stanza added")

    series, devel_series, devel_status = ubuntu_series()
    print(f"  Series:       {' '.join(series)}")
    print(f"  Devel series: {devel_series}  ({devel_status})")
    if mode == "final" and devel_status != "Active Development":
        print(f"  ⚠ {devel_series} is in '{devel_status}', not 'Active Development';\n"
              f"    an upload may sit in the unapproved queue until the archive opens.")

    # Final releases do not upload to the PPA; skip the slot check entirely.
    # Also skip on resume — slots are already occupied.
    if mode == "rc" and not resume:
        print("  Checking Launchpad for existing PPA slot…")
        try:
            base_url = (
                "https://api.launchpad.net/1.0/~byobu/+archive/ubuntu/ppa"
                "?ws.op=getPublishedSources&source_name=byobu&status="
            )
            all_entries = []
            for status in ("Published", "Pending"):
                d = json.loads(urllib.request.urlopen(base_url + status, timeout=30).read())
                all_entries += d.get("entries", [])

            def dpkg_ge(v1, v2):
                return subprocess.run(
                    ["dpkg", "--compare-versions", v1, "ge", v2],
                    check=False, capture_output=True,
                ).returncode == 0

            # For each existing PPA version under base_ver, compute what our
            # per-series upload target would be and check if existing >= target.
            # This handles exact collisions and cross-scheme RC conflicts in one
            # authoritative pass.
            conflicting = []
            for e in all_entries:
                ev = e["source_package_version"]
                if not ev.startswith(f"{base_ver}~"):
                    continue
                m = re.search(r"([a-z]+)\d+$", ev)
                if not m:
                    continue
                target = f"{ppa_base}~{m.group(1)}1"
                if dpkg_ge(ev, target):
                    conflicting.append(ev)

            if conflicting:
                die(
                    f"PPA already has versions >= {ppa_base}~{{series}}1:\n"
                    f"  {' '.join(conflicting)}\n"
                    f"  Delete at https://launchpad.net/~byobu/+archive/ubuntu/ppa\n"
                    f"  then re-run."
                )

            print(f"  PPA slot {ppa_base}~{{series}}1 is free.")
        except urllib.error.URLError as e:
            print(f"  (Launchpad check skipped — network error: {e})")

    # Output directory: private to us (see RELEASE_CACHE), never /tmp.
    outdir = private_dir(RELEASE_CACHE) / f"byobu-release-{ppa_base}"
    if resume:
        if not outdir.exists():
            die(
                f"--start-from: output directory {outdir} not found.\n"
                f"  Run without --start-from first to create it."
            )
        # Whatever is in here is about to be signed and offered to dpkg -i.
        private_dir(outdir)
        # Ensure all subdirs exist (harmless if already there)
        (outdir / "debs").mkdir(exist_ok=True)
        (outdir / "debian").mkdir(exist_ok=True)
        (outdir / "rpm").mkdir(exist_ok=True)
        (outdir / "logs").mkdir(exist_ok=True)
        if mode == "rc":
            (outdir / "ppa").mkdir(exist_ok=True)
        if mode == "final":
            (outdir / "ubuntu").mkdir(exist_ok=True)
        print(f"  Resuming in:  {outdir}")
    else:
        if outdir.exists():
            shutil.rmtree(outdir)
        outdir.mkdir(mode=0o700, parents=True)
        (outdir / "debs").mkdir()
        (outdir / "debian").mkdir()
        (outdir / "rpm").mkdir()
        (outdir / "logs").mkdir()
        if mode == "rc":
            (outdir / "ppa").mkdir()
        if mode == "final":
            (outdir / "ubuntu").mkdir()
        print(f"  Output dir:   {outdir}")

    return dict(
        pkg=pkg,
        base_ver=base_ver,
        pypi_version=pypi_version,
        ppa_base=ppa_base,
        deb_exp_version=deb_exp_version,
        ubuntu_ver=ubuntu_ver,
        series=series,
        devel_series=devel_series,
        outdir=outdir,
    )


# ── phase 3: PyPI tag ─────────────────────────────────────────────────────

def push_pypi_tag(v, mode):
    section("Phase 3: Push PyPI tag (triggers GH Actions → PyPI upload)")
    tag = f"trustmux-v{v['pypi_version']}"
    # On final, the bare byobu tag (e.g. "7.22") is cut here too, on the same
    # commit. Left to create_github_release()'s `gh release create`, GitHub
    # creates it at origin's master HEAD instead -- which does not yet have
    # the ChangeLog-stamp and rpm/byobu.spec commits determine_versions() just
    # made locally (pushing a tag does not move master). That is how 7.21's
    # GitHub tarball shipped a 7.20 spec and an "UNRELEASED" ChangeLog (GH
    # #164). With the tag already on origin, `gh release create` reuses it.
    tags = [tag] if mode == "rc" else [tag, v["base_ver"]]
    if not confirm(f"Push git tag(s) {', '.join(tags)} to origin?", skippable=True):
        print(f"  (tag push skipped — downstream phases will use existing tag state)")
        return

    def _local_sha(t):
        r = run(["git", "-C", str(BYOBU_SRC), "rev-parse", "-q", "--verify",
                 f"refs/tags/{t}^{{commit}}"], capture=True, check=False)
        return r.stdout.strip() if r.returncode == 0 else None

    # Idempotent: skip local creation if tag already exists (e.g. re-run after partial failure)
    for t in tags:
        if _local_sha(t) is None:
            # Every tag after the first goes on the first one's commit, not
            # HEAD, so a resumed run where HEAD has since moved still keeps
            # them together.
            run(["git", "-C", str(BYOBU_SRC), "tag", t] + ([] if t == tag else [tag]))
        else:
            print(f"  (local tag {t} already exists — skipping creation)")
    sha = _local_sha(tag)
    for t in tags[1:]:
        if _local_sha(t) != sha:
            die(f"Local tag {t} is on {_local_sha(t)[:12]}, but {tag} is on {sha[:12]}.\n"
                f"  Both must tag the same commit — delete the stale one and re-run.")

    # Skip push if tag already on remote. Full refs: ls-remote matches patterns
    # against ref name suffixes, so a bare "7.22" would also match the
    # Debian-side "upstream/7.22" tag.
    to_push = []
    for t in tags:
        remote = run(["git", "-C", str(BYOBU_SRC), "ls-remote", "origin",
                      f"refs/tags/{t}", f"refs/tags/{t}^{{}}"], capture=True)
        # An annotated tag lists its tag object first, then the commit it
        # peels to as "<ref>^{}"; keep the last, which is the commit either way.
        lines = remote.stdout.split("\n")
        remote_sha = [l.split()[0] for l in lines if l.strip()][-1:] or [None]
        remote_sha = remote_sha[0]
        if remote_sha is None:
            to_push.append(t)
        elif remote_sha != sha:
            die(f"Tag {t} is already on origin at {remote_sha[:12]}, not {sha[:12]}.\n"
                f"  Refusing to release from mismatched tags.")
        else:
            print(f"  (tag {t} already on remote — skipping push)")
    if to_push:
        run(["git", "-C", str(BYOBU_SRC), "push", "origin"]
            + [f"refs/tags/{t}" for t in to_push])
    print(f"  ✓ Tag(s) {', '.join(tags)} ready on {sha[:12]}.")
    print("    Monitor: https://github.com/dustinkirkland/byobu/actions")


# ── shared smoke-check fragments ─────────────────────────────────────────
#
# Self-contained shell snippets injected into every container script that
# installs byobu or trustmux.  Add new checks here — they propagate to all
# build targets automatically.
#
# _SMOKE_BYOBU    — full byobu package (deb, rpm)
# _SMOKE_TRUSTMUX — trustmux only (pip, brew) or alongside byobu (deb, rpm)

_SMOKE_BYOBU = r"""
echo "--- Smoke: byobu binaries ---"
byobu --version
echo "--- Smoke: byobu test suite ---"
_suite=/usr/share/byobu/tests/test_byobu.sh
command -v brew >/dev/null 2>&1 && _suite="$(brew --prefix)/share/byobu/tests/test_byobu.sh"
# in a container: the suite may start its own tmux server
BYOBU_TEST_TMUX=1 bash "$_suite"
"""

_SMOKE_TRUSTMUX = r"""
echo "--- Smoke: trustmux CLI ---"
# trustmux refuses to run as root — create a non-root smoke user.
if ! id smokeuser >/dev/null 2>&1; then
    useradd -m -s /bin/sh smokeuser 2>/dev/null || \
    adduser -D -h /home/smokeuser -s /bin/sh smokeuser 2>/dev/null || true
    mkdir -p /home/smokeuser && chown smokeuser /home/smokeuser 2>/dev/null || true
fi
_TMX=$(command -v trustmux)
_TMUX=$(command -v tmux)
su smokeuser -s /bin/sh -c "$_TMX --help" 2>&1 | grep -qi usage
echo "--- Smoke: trustmux runtime ---"
su smokeuser -s /bin/sh -c "$_TMUX new-session -d -s smoketest 'sleep 300' 2>/dev/null || true"
su smokeuser -s /bin/sh -c "$_TMX start-direct"
sleep 2
su smokeuser -s /bin/sh -c "$_TMX status | grep -q running"
"""


# ── phase 4: smoke test ───────────────────────────────────────────────────

_SMOKE_SCRIPT = r"""
set -e
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y --no-install-recommends \
  build-essential dpkg-dev debhelper dh-python \
  gettext-base automake autoconf \
  python3 python3-all python3-cryptography python3-tornado tmux \
  devscripts bc ca-certificates distro-info 2>&1 | tail -5

WORKDIR=$(mktemp -d)
cp -a /src "$WORKDIR/byobu"
cd "$WORKDIR/byobu"

echo "--- Build step ---"
dh build --with python3

echo "--- Test step ---"
BYOBU_TEST_TMUX=1 bash usr/share/byobu/tests/test_byobu.sh
python3 -m unittest discover -s mobile/tests -v

echo "--- Install step ---"
dh install --with python3

echo "=== Smoke test PASSED ==="
"""


def run_smoke_test():
    section("Phase 4: Smoke test (Docker ubuntu:noble)")
    print("  This takes a few minutes…")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "ubuntu:noble", "bash", "-c", _SMOKE_SCRIPT,
    ])
    print("  ✓ Smoke test PASSED")


# ── test-pr: RC-style test barrage for a single PR, pre-merge ────────────
#
# 2026-09-12 incident: reviewing PR147 by hand, the mobile/trustmux suite got
# run directly on the host. test_ctl.py rmtree's whatever the XDG path
# helpers resolve to; unisolated, that's the real ~/.local/state/trustmux,
# which took the live daemon's socket down along with the byobu/tmux session
# the reviewing Claude Code process was itself running inside. This command
# exists so that never has to happen again, or get re-explained: it runs the
# exact same Phase 4 smoke test (build + usr/share/byobu/tests/test_byobu.sh
# + mobile/tests, all inside Docker) against an isolated `git worktree` of
# the PR's head commit — never the checked-out working tree, never the host.

def _fetch_pr_ref(pr_ref: str, unique_suffix: str) -> str | None:
    """Resolve a PR number or branch name to a local ref, without touching
    the current checkout. A bare number is fetched as refs/pull/<n>/head into
    a throwaway local branch unique to this run (returned); anything else is
    assumed to already be a valid git ref (a local or remote branch name),
    and None is returned since there is no throwaway branch to clean up.

    The throwaway branch name includes unique_suffix (the caller's worktree
    dir name) rather than being fixed per PR number: a fixed name collides
    with, and permanently wedges retries against, a leftover branch from a
    prior run that was interrupted before its own cleanup ran."""
    if pr_ref.isdigit():
        local_branch = f"pr-{pr_ref}-{unique_suffix}"
        run(["git", "fetch", "origin", f"pull/{pr_ref}/head:{local_branch}"],
            cwd=BYOBU_SRC)
        return local_branch
    return None


def test_pr(pr_ref: str):
    section(f"test-pr: {pr_ref}")
    missing = [t for t in ("git", "docker") if not shutil.which(t)]
    if missing:
        die(f"Missing tools: {' '.join(missing)}")

    worktree_dir = Path(tempfile.mkdtemp(prefix="byobu-test-pr-"))
    created_branch = _fetch_pr_ref(pr_ref, worktree_dir.name)
    branch = created_branch or pr_ref
    # Worktree, not a branch switch: the reviewer's current checkout
    # (uncommitted work included) is never touched.
    run(["git", "worktree", "add", "--detach", str(worktree_dir), branch],
        cwd=BYOBU_SRC)
    try:
        _extract_debian_into(worktree_dir)  # dh build needs debian/ present
        print(f"  Testing {branch} from an isolated worktree: {worktree_dir}")
        print("  This takes a few minutes…")
        run([
            "docker", "run", "--rm",
            "-v", f"{worktree_dir}:/src:ro",
            "ubuntu:noble", "bash", "-c", _SMOKE_SCRIPT,
        ])
        print(f"  ✓ test-pr PASSED — {pr_ref} is clean under the RC-style test barrage")
    finally:
        run(["git", "worktree", "remove", "--force", str(worktree_dir)],
            check=False, cwd=BYOBU_SRC)
        # Only ever delete a branch this run itself created -- never one a
        # caller passed in by name, even if it happens to look similar.
        if created_branch:
            run(["git", "branch", "-D", created_branch], check=False, cwd=BYOBU_SRC)


# ── phase 4b: pip smoke test ─────────────────────────────────────────────

_PIP_SMOKE_SCRIPT = (
    r"""
set -e
apk update -q
apk add --no-cache python3 py3-pip tmux

echo "--- Installing trustmux from local source ---"
cp -r /mobile /tmp/trustmux-src
pip install --break-system-packages /tmp/trustmux-src
"""
    + _SMOKE_TRUSTMUX
    + r"""
echo "=== pip smoke test PASSED ==="
"""
)


def run_pwa_e2e_test():
    """Drive the trustmux PWA in headless Chromium against a real daemon.

    mobile/tests/e2e/run.sh pairs a phone-sized Chromium with trustmux in a
    throwaway container and taps the real UI (Send, keyboard Enter, key bar,
    Esc/Ctrl-C, direct mode, password mode, pane switching), checking the
    exact bytes each tmux pane receives.  Catches app.js regressions that the
    Python tests and install smoke tests can't see.
    """
    section("Phase 4h: trustmux PWA end-to-end (Docker, headless Chromium)")
    run([str(BYOBU_SRC / "mobile" / "tests" / "e2e" / "run.sh")])


def run_pwa_android_test():
    """Drive the trustmux PWA in real Chrome on an Android emulator.

    mobile/tests/android/run.sh boots an x86_64 Android emulator (KVM) in a
    throwaway container and touches the PWA through adb, so Chrome's own
    text-selection handles and long press are exercised -- what headless
    Chromium (4h) can't do. Needs /dev/kvm; without it this phase is
    skipped with a warning rather than failing the release.
    """
    section("Phase 4i: trustmux PWA on Android (Docker, emulator + Chrome)")
    if not os.access("/dev/kvm", os.R_OK | os.W_OK):
        print("  ⚠ /dev/kvm isn't usable here; skipping the Android emulator tests")
        return
    run([str(BYOBU_SRC / "mobile" / "tests" / "android" / "run.sh")])


def run_pip_smoke_test(v):
    section("Phase 4b: pip smoke test (Chainguard Wolfi, local source)")
    mobile = BYOBU_SRC / "mobile"
    print("  pip install /mobile → tmux session → trustmux start-direct…")
    run([
        "docker", "run", "--rm",
        "-v", f"{mobile}:/mobile:ro",
        "cgr.dev/chainguard/wolfi-base", "sh", "-c", _PIP_SMOKE_SCRIPT,
    ])
    print("  ✓ pip smoke test PASSED")


# ── phase 4c: Homebrew smoke test ────────────────────────────────────────

_HOMEBREW_SMOKE_SCRIPT = (
    r"""
set -e
apk update -q
apk add --no-cache bash brew tmux

. /etc/profile.d/brew.sh

echo "--- Patching formula with local RC sdist ---"
mkdir -p /tmp/homebrew-trustmux/Formula
cp /formula/trustmux.rb /tmp/homebrew-trustmux/Formula/trustmux.rb
sed -i "s|^  url \"[^\"]*\"|  url \"file:///sdist/$TARBALL_NAME\"|" /tmp/homebrew-trustmux/Formula/trustmux.rb
sed -i "s|^  sha256 \"[a-f0-9]*\"|  sha256 \"$TARBALL_SHA256\"|" /tmp/homebrew-trustmux/Formula/trustmux.rb
sed -i "s|^  version \"[^\"]*\"|  version \"$PYPI_VERSION\"|" /tmp/homebrew-trustmux/Formula/trustmux.rb

echo "--- Creating local git tap ---"
git -C /tmp/homebrew-trustmux init -q
git -C /tmp/homebrew-trustmux config user.email "smoke@test.local"
git -C /tmp/homebrew-trustmux config user.name "Smoke Test"
git -C /tmp/homebrew-trustmux add Formula/trustmux.rb
git -C /tmp/homebrew-trustmux commit -q -m "trustmux rc formula"

echo "--- Installing via Homebrew (resources from PyPI, main pkg local) ---"
brew tap local/trustmux /tmp/homebrew-trustmux
brew trust local/trustmux
brew install local/trustmux/trustmux
"""
    + _SMOKE_TRUSTMUX
    + r"""
echo "=== Homebrew smoke test PASSED ==="
"""
)


def _build_local_sdist(v):
    """Build the trustmux sdist from local source. Returns (Path, sha256_hex)."""
    import hashlib, shutil
    mobile = BYOBU_SRC / "mobile"
    # Copy source to a writable scratch dir — previous Docker runs may have
    # left root-owned trustmux.egg-info and dist/ files inside mobile/.
    import tempfile
    scratch = Path(tempfile.mkdtemp(prefix="trustmux-sdist-"))
    src_copy = scratch / "src"
    shutil.copytree(mobile, src_copy, ignore=shutil.ignore_patterns(".venv", "__pycache__"))
    dist = scratch / "dist"
    dist.mkdir()
    # Prefer `uv build` (no separate install required); fall back to
    # `python3 -m build` if uv is not on PATH.
    uv = shutil.which("uv")
    if uv:
        run([uv, "build", "--sdist", "--out-dir", str(dist)], cwd=str(src_copy))
    else:
        py = "python3"
        check = subprocess.run([py, "-c", "import build"], capture_output=True)
        if check.returncode != 0:
            run([py, "-m", "pip", "install", "--quiet", "--break-system-packages", "build"])
        run([py, "-m", "build", "--sdist", "--outdir", str(dist)], cwd=str(src_copy))
    tarballs = sorted(dist.glob("trustmux-*.tar.gz"))
    if not tarballs:
        die(f"sdist build produced no tarball in {dist}")
    tarball = tarballs[-1]
    sha256 = hashlib.sha256(tarball.read_bytes()).hexdigest()
    print(f"  sdist: {tarball.name}")
    print(f"  sha256: {sha256}")
    return tarball, sha256


def run_homebrew_smoke_test(v):
    section("Phase 4c: Homebrew smoke test (Chainguard Wolfi, local sdist)")
    formula = BYOBU_SRC / "homebrew/Formula/trustmux.rb"
    tarball, sha256 = _build_local_sdist(v)
    print("  brew install (local sdist) → tmux session → trustmux start-direct…")
    run([
        "docker", "run", "--rm",
        "-v", f"{formula}:/formula/trustmux.rb:ro",
        "-v", f"{tarball}:/sdist/{tarball.name}:ro",
        "-e", f"TARBALL_NAME={tarball.name}",
        "-e", f"TARBALL_SHA256={sha256}",
        "-e", f"PYPI_VERSION={v['pypi_version']}",
        "cgr.dev/chainguard/wolfi-base", "sh", "-c", _HOMEBREW_SMOKE_SCRIPT,
    ])
    print("  ✓ Homebrew trustmux smoke test PASSED")


# ── phase 4e: Homebrew byobu smoke test ──────────────────────────────────

_HOMEBREW_BYOBU_SMOKE_SCRIPT = (
    r"""
set -e
apk update -q
apk add --no-cache bash brew git

. /etc/profile.d/brew.sh

echo "--- Building source tarball from HEAD ---"
git config --global --add safe.directory /src
git -C /src archive --format=tar.gz --prefix="byobu-${VERSION}/" HEAD \
  -o /tmp/byobu-${VERSION}.tar.gz
TARBALL_SHA256=$(sha256sum /tmp/byobu-${VERSION}.tar.gz | cut -d' ' -f1)
echo "  sha256: $TARBALL_SHA256"

echo "--- Patching formula with local tarball ---"
mkdir -p /tmp/homebrew-byobu/Formula
cp /src/homebrew/Formula/byobu.rb /tmp/homebrew-byobu/Formula/byobu.rb
sed -i "s|^  url \"[^\"]*\"|  url \"file:///tmp/byobu-${VERSION}.tar.gz\"|" \
  /tmp/homebrew-byobu/Formula/byobu.rb
sed -i "s|^  sha256 \"[a-f0-9]*\"|  sha256 \"${TARBALL_SHA256}\"|" \
  /tmp/homebrew-byobu/Formula/byobu.rb
sed -i "s|^  version \"[^\"]*\"|  version \"${VERSION}\"|" \
  /tmp/homebrew-byobu/Formula/byobu.rb

echo "--- Creating local git tap ---"
git -C /tmp/homebrew-byobu init -q
git -C /tmp/homebrew-byobu config user.email "smoke@test.local"
git -C /tmp/homebrew-byobu config user.name "Smoke Test"
git -C /tmp/homebrew-byobu add Formula/byobu.rb
git -C /tmp/homebrew-byobu commit -q -m "byobu local formula"

echo "--- Installing via Homebrew (build from source) ---"
brew tap local/byobu /tmp/homebrew-byobu
brew trust local/byobu
brew install local/byobu/byobu
"""
    + _SMOKE_BYOBU
    + r"""
echo "=== Homebrew byobu smoke test PASSED ==="
"""
)


def run_homebrew_byobu_smoke_test(v):
    section("Phase 4e: Homebrew byobu smoke test (Chainguard Wolfi, local tarball)")
    print("  brew install (local tarball, build from source) → byobu tests…")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "-e", f"VERSION={v['base_ver']}",
        "cgr.dev/chainguard/wolfi-base", "sh", "-c", _HOMEBREW_BYOBU_SMOKE_SCRIPT,
    ])
    print("  ✓ Homebrew byobu smoke test PASSED")


# ── phase 4d / 6e: Fedora Rawhide RPM build ──────────────────────────────

_FEDORA_RPM_SCRIPT = (
    r"""
set -eo pipefail

dnf install -y --setopt=install_weak_deps=False \
  rpm-build rpmdevtools make git automake autoconf gettext \
  python3-devel python3-newt python3-tornado \
  desktop-file-utils 2>&1 | tail -10

rpmdev-setuptree

git config --global --add safe.directory /src

# Build source tarball from HEAD using the release version
git -C /src archive --format=tar.gz --prefix="byobu-${VERSION}/" HEAD \
  -o ~/rpmbuild/SOURCES/byobu-${VERSION}.tar.gz

# Copy the Fedora-specific sources
cp /src/rpm/fedoracommon ~/rpmbuild/SOURCES/

# Patch version and release into the spec
sed \
  -e "s/^Version:.*/Version:\t${VERSION}/" \
  -e "s/^Release:.*/Release:\t${RPM_RELEASE}/" \
  /src/rpm/byobu.spec > ~/rpmbuild/SPECS/byobu.spec

rpmbuild -ba ~/rpmbuild/SPECS/byobu.spec

find ~/rpmbuild/RPMS ~/rpmbuild/SRPMS -name "*.rpm" -exec cp -v {} /out/ \;
chown -R $(stat -c '%u:%g' /out) /out/

echo "--- Build PASSED ---"
ls -lh /out/

echo "--- Install step ---"
dnf install -y ~/rpmbuild/RPMS/noarch/byobu-*.rpm 2>&1 | tail -5
"""
    + _SMOKE_BYOBU
    + _SMOKE_TRUSTMUX
    + r"""
echo "=== Fedora RPM build + install smoke test PASSED ==="
"""
)


def build_fedora_rpm(v):
    section("Phase 4d: Fedora Rawhide RPM build + install smoke test (Docker fedora:rawhide)")
    if "rc" in v["pypi_version"]:
        m = re.search(r"rc(\d+)$", v["pypi_version"])
        rc_tag = f"rc{m.group(1)}" if m else "rc"
        rpm_release = f"0.1.{rc_tag}%{{?dist}}"
    else:
        rpm_release = "1%{?dist}"
    outdir = v["outdir"] / "rpm"
    outdir.mkdir(exist_ok=True)
    print(f"  Version: {v['base_ver']},  Release: {rpm_release}")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "-v", f"{outdir}:/out",
        "-e", f"VERSION={v['base_ver']}",
        "-e", f"RPM_RELEASE={rpm_release}",
        "fedora:rawhide", "bash", "-c", _FEDORA_RPM_SCRIPT,
    ])
    rpms = sorted(outdir.glob("*.rpm"))
    if not rpms:
        die(f"Fedora RPM build produced no .rpm files in {outdir}\n"
            "  Check Docker output above for rpmbuild errors.")
    print(f"  ✓ Fedora RPM build + install smoke test PASSED ({len(rpms)} package(s)):")
    for r in rpms:
        print(f"    {r.name}")


# ── phase 4g: Nix build ──────────────────────────────────────────────────
#
# Installs Nix on a stock debian:bookworm base rather than using the minimal
# nixos/nix image: it's the more representative real-world setup (most Nix
# users run it on an existing distro, not NixOS), and it comes with
# /etc/os-release, bash, gawk, and bc already present, all of which the
# minimal Nix-only image lacks and which byobu's own test suite needs. src
# is overridden to the local, read-only-mounted checkout so this actually
# validates the release candidate against Nix's packaging assumptions,
# matching how the Fedora/Debian phases build from /src rather than a
# published tarball. See GH #128.
_NIX_BUILD_SCRIPT = r"""
set -e
apt-get update -qq
apt-get install -y -qq curl xz-utils bc gawk 2>&1 | tail -5

useradd -m nixuser
mkdir -m 0755 /nix && chown nixuser /nix
curl -L https://nixos.org/nix/install > /tmp/install-nix.sh
su nixuser -c 'sh /tmp/install-nix.sh --no-daemon' 2>&1 | tail -10

cat > /tmp/local-byobu.nix <<'NIXEOF'
with import <nixpkgs> {};
byobu.overrideAttrs (old: { src = /src; })
NIXEOF

echo "--- Build step ---"
# nixpkgs is pinned to a commit rather than the moving nixpkgs-unstable
# channel, so the build is the same today as when it last passed and a
# compromised or merely broken channel cannot change what this smoke test
# runs.  Bump NIXPKGS_REV deliberately (git ls-remote
# https://github.com/NixOS/nixpkgs nixpkgs-unstable) when the byobu
# derivation in nixpkgs changes.
NIXPKGS_REV=e8be7818e19ada32105a8af937a6a473b38167ca   # nixpkgs-unstable 2026-08-29
su nixuser -c "
. /home/nixuser/.nix-profile/etc/profile.d/nix.sh
nix-channel --add https://github.com/NixOS/nixpkgs/archive/$NIXPKGS_REV.tar.gz nixpkgs
nix-channel --update
nix-build /tmp/local-byobu.nix -o /tmp/result
"
echo "--- Build PASSED ($(ls /tmp/result/bin | wc -l) binaries) ---"

echo "--- Smoke: byobu test suite (Nix-built, local source) ---"
BYOBU_TEST_TMUX=1 bash /tmp/result/share/byobu/tests/test_byobu.sh

echo "=== Nix build + smoke test PASSED ==="
"""


def build_nix_package(v):
    section("Phase 4g: Nix build + smoke test (Docker debian:bookworm + Nix)")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "debian:bookworm", "bash", "-c", _NIX_BUILD_SCRIPT,
    ])
    print("  ✓ Nix build + smoke test PASSED")


# ── phase 2b: local binary build ─────────────────────────────────────────

_LOCAL_BUILD_SCRIPT = (
    r"""
set -e
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y --no-install-recommends \
  build-essential dpkg-dev debhelper dh-python \
  gettext-base automake autoconf \
  python3 python3-all python3-cryptography python3-tornado \
  devscripts bc ca-certificates 2>&1 | tail -5

cp -a /src /build
cd /build

# debian/changelog fetched from salsa/debian/latest still names the last
# *released* version (e.g. 7.14-1) — a plain -b (binary-only) build doesn't
# invoke dpkg-source, so nothing catches that mismatch, and the .deb ends up
# mislabeled with a stale version even though its actual contents are built
# from the current dev tree. Stamp a throwaway top stanza with the version
# actually being built here, matching what the PPA/Debian source builds
# already do. Discarded with the rest of /build; never touches the host
# tree or gets pushed anywhere.
DATESTAMP=$(date -R)
{
  printf "%s (%s) UNRELEASED; urgency=medium\n\n" "$PKG" "$VERSION"
  printf "  * Local smoke-test build %s\n\n" "$VERSION"
  printf " -- %s <%s>  %s\n\n" "$DEBFULLNAME" "$DEBEMAIL" "$DATESTAMP"
  cat debian/changelog
} > debian/changelog.new
mv debian/changelog.new debian/changelog

DEB_BUILD_OPTIONS=parallel=1 dpkg-buildpackage -us -uc -b
cp /build/../*.deb /out/
echo "--- Build PASSED ---"
ls -lh /out/*.deb
chown -R $(stat -c '%u:%g' /out) /out/

echo "--- Install step ---"
apt-get install -y /out/*.deb 2>&1 | tail -5
"""
    + _SMOKE_BYOBU
    + _SMOKE_TRUSTMUX
    + r"""
echo "=== Ubuntu deb install smoke test PASSED ==="
"""
)


def build_local_debs(v, identity):
    section("Phase 2b: Ubuntu deb build + install smoke test (ubuntu:noble)")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "-v", f"{v['outdir']}/debs:/out",
        "-e", f"PKG={v['pkg']}",
        "-e", f"VERSION={v['ppa_base']}",
        "-e", f"DEBFULLNAME={identity['DEBFULLNAME']}",
        "-e", f"DEBEMAIL={identity['DEBEMAIL']}",
        "ubuntu:noble", "bash", "-c", _LOCAL_BUILD_SCRIPT,
    ])
    debs = sorted((v["outdir"] / "debs").glob("*.deb"))
    print(f"  ✓ Ubuntu deb build + install smoke test PASSED ({len(debs)} package(s)):")
    for d in debs:
        print(f"    {d}")


# ── phase 5: PPA source builds (parallel per-series) ─────────────────────
#
# Each Ubuntu series gets its own Docker container so all series build
# concurrently.  Output files have distinct names (version includes the
# codename), so there is no contention on the shared /out volume.

_PPA_SERIES_SCRIPT = r"""
set -eo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y --no-install-recommends \
  build-essential dpkg-dev debhelper dh-python \
  gettext-base automake autoconf \
  python3 python3-all python3-cryptography python3-tornado \
  devscripts bc ca-certificates git 2>&1 | tail -5

SRCDIR=$(mktemp -d)
git config --global --add safe.directory /src
git -C /src archive --format=tar HEAD | tar -x -C "$SRCDIR" -f -

PPA_VER="${PPA_BASE}~${CODENAME}1"
echo "=== Building $PPA_VER ==="

BUILDDIR=$(mktemp -d)
cp -a "$SRCDIR" "$BUILDDIR/${PKG}-${PPA_VER}"
cp -a /src/debian "$BUILDDIR/${PKG}-${PPA_VER}/"
cd "$BUILDDIR/${PKG}-${PPA_VER}"

echo "3.0 (native)" > debian/source/format

DATESTAMP=$(date -R)
{
  printf "%s (%s) %s; urgency=medium\n\n" "$PKG" "$PPA_VER" "$CODENAME"
  printf "  * PPA candidate build %s\n\n" "$PPA_VER"
  printf " -- %s <%s>  %s\n\n" "$DEBFULLNAME" "$DEBEMAIL" "$DATESTAMP"
  cat debian/changelog
} > debian/changelog.new
mv debian/changelog.new debian/changelog

dpkg-buildpackage -S -us -uc -d 2>&1 | tail -3

cp -v "$BUILDDIR"/*.changes "$BUILDDIR"/*.dsc \
      "$BUILDDIR"/*.tar.* "$BUILDDIR"/*.buildinfo /out/ 2>/dev/null || true
chown -R $(stat -c '%u:%g' /out) /out/

echo "=== $CODENAME done ==="
"""


def build_ppa_packages(v, identity):
    section("Phase 5: PPA source builds (parallel, all series)")
    # Exclude the devel series — PPA uploads target stable/supported series only.
    ppa_series = [s for s in v["series"] if s != v["devel_series"]]
    print(f"  Series ({len(ppa_series)}): {' '.join(ppa_series)}")
    print(f"  Launching {len(ppa_series)} containers in parallel…")

    series_outputs = {}
    series_errors = {}

    def _build_one(codename):
        # Each worker thread gets its own capture buffer; the parent thread's
        # _tls.buf (if set, i.e. we're inside run_phases_parallel) is separate.
        buf = io.StringIO()
        prev = getattr(_tls, "buf", None)
        _tls.buf = buf
        try:
            run([
                "docker", "run", "--rm",
                "-v", f"{BYOBU_SRC}:/src:ro",
                "-v", f"{v['outdir']}/ppa:/out",
                "-e", f"DEBEMAIL={identity['DEBEMAIL']}",
                "-e", f"DEBFULLNAME={identity['DEBFULLNAME']}",
                "-e", f"PKG={v['pkg']}",
                "-e", f"BASE_VER={v['base_ver']}",
                "-e", f"PPA_BASE={v['ppa_base']}",
                "-e", f"CODENAME={codename}",
                "ubuntu:noble", "bash", "-c", _PPA_SERIES_SCRIPT,
            ])
            series_outputs[codename] = buf.getvalue()
        except Exception as exc:
            series_errors[codename] = (buf.getvalue(), exc)
        finally:
            _tls.buf = prev

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(ppa_series)) as ex:
        futures = {ex.submit(_build_one, c): c for c in ppa_series}
        concurrent.futures.wait(futures)

    # Replay per-series output in deterministic order (writes to parent buf
    # if we are ourselves inside a parallel phase, or to real stdout otherwise).
    for codename in ppa_series:
        if codename in series_errors:
            out, exc = series_errors[codename]
            print(f"  ── {codename}: FAILED ({exc})")
            for line in out.rstrip().splitlines():
                print(f"     {line}")
        else:
            print(f"  ── {codename}: OK")
            out = series_outputs.get(codename, "")
            if out.strip():
                for line in out.rstrip().splitlines():
                    print(f"     {line}")

    if series_errors:
        die(f"PPA build failed for: {', '.join(series_errors)}")

    changes = sorted((v["outdir"] / "ppa").glob("*.changes"))
    if not changes:
        die(f"PPA build produced no .changes files in {v['outdir']}/ppa/\n"
            "  Check Docker output above for dpkg-buildpackage errors.")
    print(f"  ✓ PPA source packages built ({len(changes)} series)")
    for f in changes:
        print(f"    {f.name}")


# ── phase 5b/6b: Debian source build (experimental for RC, unstable for final) ──

_DEB_SOURCE_SCRIPT = r"""
set -eo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y --no-install-recommends \
  build-essential dpkg-dev debhelper dh-python \
  gettext-base automake autoconf \
  python3 python3-all python3-cryptography python3-tornado \
  devscripts bc ca-certificates git 2>&1 | tail -5

git config --global --add safe.directory /src

BUILDDIR=$(mktemp -d)

# 3.0 (quilt): orig tarball must match the upstream portion of DEB_EXP_VERSION.
# For a final release (7.12-1) that equals BASE_VER; for an RC (7.12~0rc1-1)
# dpkg-source expects byobu_7.12~0rc1.orig.tar.gz, not byobu_7.12.orig.tar.gz.
UPSTREAM_VER="${DEB_EXP_VERSION%-*}"

git -C /src archive --format=tar.gz --prefix="${PKG}-${UPSTREAM_VER}/" HEAD \
  -o "$BUILDDIR/${PKG}_${UPSTREAM_VER}.orig.tar.gz"

mkdir "$BUILDDIR/${PKG}-${UPSTREAM_VER}"
tar -xzf "$BUILDDIR/${PKG}_${UPSTREAM_VER}.orig.tar.gz" \
    -C "$BUILDDIR/${PKG}-${UPSTREAM_VER}" --strip-components=1
cp -a /src/debian "$BUILDDIR/${PKG}-${UPSTREAM_VER}/"

cd "$BUILDDIR/${PKG}-${UPSTREAM_VER}"

echo "3.0 (quilt)" > debian/source/format

# DEB_EXP_VERSION carries the full Debian version (e.g. 7.12-1 or 7.12~0rc1-1)
sed -i "1s/^${PKG} ([^)]*)/${PKG} (${DEB_EXP_VERSION})/" debian/changelog
sed -i "1s/) UNRELEASED;/) ${DEB_DIST};/" debian/changelog

dpkg-buildpackage -S -us -uc -d -sa 2>&1 | tail -3

cp -v "$BUILDDIR"/*.changes "$BUILDDIR"/*.dsc \
      "$BUILDDIR"/*.tar.* "$BUILDDIR"/*.buildinfo /out/ 2>/dev/null || true
chown -R $(stat -c '%u:%g' /out) /out/

echo "=== Debian ${DEB_DIST} source package built ==="
ls -lh /out/
"""


def build_debian_source(v, identity, dist):
    section(f"Phase 5b: Debian {dist} source build (Docker)")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "-v", f"{v['outdir']}/debian:/out",
        "-e", f"DEBEMAIL={identity['DEBEMAIL']}",
        "-e", f"DEBFULLNAME={identity['DEBFULLNAME']}",
        "-e", f"PKG={v['pkg']}",
        "-e", f"BASE_VER={v['base_ver']}",
        "-e", f"DEB_EXP_VERSION={v['deb_exp_version']}",
        "-e", f"DEB_DIST={dist}",
        "ubuntu:noble", "bash", "-c", _DEB_SOURCE_SCRIPT,
    ])
    changes = sorted((v["outdir"] / "debian").glob("*.changes"))
    if not changes:
        die(f"Debian {dist} build produced no .changes files in {v['outdir']}/debian/\n"
            "  Check Docker output above for dpkg-buildpackage errors.")
    print(f"  ✓ Debian {dist} source package built")
    for f in changes:
        print(f"    {f.name}")


# ── phase 6c: Ubuntu dev series (final only) ─────────────────────────────

_UBUNTU_SCRIPT = r"""
set -eo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y --no-install-recommends \
  build-essential dpkg-dev debhelper dh-python \
  gettext-base automake autoconf \
  python3 python3-all python3-cryptography python3-tornado \
  devscripts bc ca-certificates git 2>&1 | tail -5

STAGING=$(mktemp -d)
cp -a /src "$STAGING/src"

BUILDDIR=$(mktemp -d)

# Use git archive to avoid .venv / build/ / dist/ contamination
cd "$STAGING/src"
git config --global --add safe.directory "$STAGING/src"
git archive --format=tar.gz --prefix="${PKG}-${BASE_VER}/" HEAD \
  -o "$BUILDDIR/${PKG}_${BASE_VER}.orig.tar.gz"

mkdir "$BUILDDIR/${PKG}-${BASE_VER}"
tar -xzf "$BUILDDIR/${PKG}_${BASE_VER}.orig.tar.gz" \
    -C "$BUILDDIR/${PKG}-${BASE_VER}" --strip-components=1

cd "$BUILDDIR/${PKG}-${BASE_VER}"
[ ! -d debian ] && cp -a "$STAGING/src/debian" .
echo "3.0 (quilt)" > debian/source/format

DATESTAMP=$(date -R)
{
  printf "%s (%s) %s; urgency=medium\n\n" "$PKG" "$UBUNTU_VER" "$DEVEL_SERIES"
  printf "  * Ubuntu development series upload\n\n"
  printf " -- %s <%s>  %s\n\n" "$DEBFULLNAME" "$DEBEMAIL" "$DATESTAMP"
  cat debian/changelog
} > debian/changelog.new
mv debian/changelog.new debian/changelog

dpkg-buildpackage -S -us -uc -d -sa 2>&1 | tail -3

cp -v "$BUILDDIR"/*.changes "$BUILDDIR"/*.dsc \
      "$BUILDDIR"/*.tar.* "$BUILDDIR"/*.buildinfo /out/ 2>/dev/null || true
chown -R $(stat -c '%u:%g' /out) /out/

echo "=== Ubuntu ${DEVEL_SERIES} source package built ==="
ls -lh /out/
"""


def build_ubuntu_dev(v, identity):
    section(f"Phase 6c: Ubuntu {v['devel_series']} source build (Docker)")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "-v", f"{v['outdir']}/ubuntu:/out",
        "-e", f"DEBEMAIL={identity['DEBEMAIL']}",
        "-e", f"DEBFULLNAME={identity['DEBFULLNAME']}",
        "-e", f"PKG={v['pkg']}",
        "-e", f"BASE_VER={v['base_ver']}",
        "-e", f"UBUNTU_VER={v['ubuntu_ver']}",
        "-e", f"DEVEL_SERIES={v['devel_series']}",
        "ubuntu:noble", "bash", "-c", _UBUNTU_SCRIPT,
    ])
    changes = sorted((v["outdir"] / "ubuntu").glob("*.changes"))
    if not changes:
        die(f"Ubuntu {v['devel_series']} build produced no .changes files in {v['outdir']}/ubuntu/\n"
            "  Check Docker output above for dpkg-buildpackage errors.")
    print(f"  ✓ Ubuntu {v['devel_series']} source package built: {v['ubuntu_ver']}")
    for f in changes:
        print(f"    {f.name}")
    print(f"    Output dir: {v['outdir']}/ubuntu/")


# ── phase 6d: Homebrew (final only) ──────────────────────────────────────

def _tarball_tree(data: bytes) -> dict:
    """{path-below-top-dir: sha256} for every regular file in a tarball.

    Compares *contents*, not bytes: two sdists or archives of the same source
    differ in gzip headers and tar metadata (mtimes, uid, ordering) even when
    every file in them is identical, and it is the files that get built.
    """
    import hashlib, io, tarfile
    tree = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as tf:
        for m in tf:
            if not m.isfile():
                continue
            parts = m.name.split("/", 1)
            rel = parts[1] if len(parts) == 2 else parts[0]
            if rel in ("PKG-INFO",) or rel.endswith(".egg-info/PKG-INFO") \
                    or rel.startswith(("trustmux.egg-info/",)):
                continue        # generated by the sdist tool, not source
            tree[rel] = hashlib.sha256(tf.extractfile(m).read()).hexdigest()
    return tree


def _require_same_tree(what, published: dict, local: dict, hint):
    """die() unless the published archive holds exactly the files we built."""
    missing = sorted(set(local) - set(published))
    extra = sorted(set(published) - set(local))
    changed = sorted(p for p in set(local) & set(published) if local[p] != published[p])
    if not (missing or extra or changed):
        print(f"  ✓ {what}: {len(local)} files match what was built here")
        return
    print(f"\n✗  {what} does not match the source built here:", file=sys.stderr)
    for label, items in (("only local", missing), ("only published", extra), ("differ", changed)):
        for p in items[:20]:
            print(f"     {label}: {p}", file=sys.stderr)
        if len(items) > 20:
            print(f"     ... and {len(items) - 20} more {label}", file=sys.stderr)
    die(f"Refusing to pin a formula to an archive that is not our source.\n  {hint}")


def update_homebrew(v, tap_dir):
    section("Phase 6d: Homebrew formula update")
    if not confirm(
        f"Confirm GH Actions PyPI publish completed:\n"
        f"    https://github.com/dustinkirkland/byobu/actions\n"
        f"  trustmux {v['pypi_version']} should be live at:\n"
        f"    https://pypi.org/project/trustmux/{v['pypi_version']}/\n"
        f"  Continue to update Homebrew formula?",
        skippable=True,
    ):
        return
    print("  Polling PyPI for tarball (up to ~5 min)…")

    tarball_url = tarball_sha256 = None
    for attempt in range(20):
        try:
            url = f"https://pypi.org/pypi/trustmux/{v['pypi_version']}/json"
            d = json.loads(urllib.request.urlopen(url, timeout=30).read())
            for u in d["urls"]:
                if u["filename"].endswith(".tar.gz"):
                    tarball_url = u["url"]
                    tarball_sha256 = u["digests"]["sha256"]
                    break
            if tarball_url:
                break
        except Exception:
            pass
        print(f"  Attempt {attempt + 1}/20 — not ready, waiting 15s…")
        time.sleep(15)

    if not tarball_url:
        die(
            "Timed out waiting for PyPI tarball (20 attempts × 15s).\n"
            "  Check GH Actions: https://github.com/dustinkirkland/byobu/actions\n"
            "  Once the workflow completes, resume with:\n"
            "    python .maintainer/release.py final --start-from 6"
        )

    print(f"  URL:    {tarball_url}")
    print(f"  SHA256: {tarball_sha256}")

    # The formula is about to tell every Homebrew user to trust this exact
    # tarball.  PyPI's copy came out of GitHub Actions; make sure it is the
    # same source we build here (file by file -- sdists are not
    # byte-reproducible) before pinning its hash.
    import hashlib
    published = urllib.request.urlopen(tarball_url, timeout=60).read()
    if hashlib.sha256(published).hexdigest() != tarball_sha256:
        die("PyPI's JSON digest does not match the tarball it serves.")
    local_sdist, _ = _build_local_sdist(v)
    _require_same_tree("PyPI sdist", _tarball_tree(published),
                       _tarball_tree(local_sdist.read_bytes()),
                       "Compare with the GitHub Actions run before doing anything else.")

    # Always start from the repo formula so the tap stays in sync with the
    # canonical resource list (dependencies, test block, etc.).  Only the
    # url/sha256/version fields are replaced with the live PyPI values.
    repo_formula = BYOBU_SRC / "homebrew/Formula/trustmux.rb"
    formula = repo_formula.read_text()
    formula = re.sub(
        r'^  url "https://files\.pythonhosted\.org/[^"]*"',
        f'  url "{tarball_url}"',
        formula, count=1, flags=re.MULTILINE,
    )
    formula = re.sub(
        r'^  sha256 "[a-f0-9]+"',
        f'  sha256 "{tarball_sha256}"',
        formula, count=1, flags=re.MULTILINE,
    )
    formula = re.sub(
        r'^  version "[^"]*"',
        f'  version "{v["pypi_version"]}"',
        formula, count=1, flags=re.MULTILINE,
    )
    formula_path = tap_dir / "Formula/trustmux.rb"
    formula_path.write_text(formula)

    run(["git", "-C", str(tap_dir), "pull", "--ff-only"])
    run(["git", "-C", str(tap_dir), "add", "Formula/trustmux.rb"])
    dirty = run(["git", "-C", str(tap_dir), "diff", "--cached", "--quiet"],
                check=False)
    if dirty.returncode == 0:
        print("  (formula already up to date — nothing to commit)")
    else:
        run(["git", "-C", str(tap_dir), "commit", "-m", f"trustmux: update to {v['pypi_version']}"])
        try:
            run(["git", "-C", str(tap_dir), "push", "origin", "main"])
        except subprocess.CalledProcessError:
            run(["git", "-C", str(tap_dir), "push", "origin", "master"])

    print("  ✓ Homebrew trustmux formula updated and pushed")
    print("    brew upgrade dustinkirkland/trustmux/trustmux")


# ── phase 6d: Homebrew byobu tap update (final only) ─────────────────────

def update_homebrew_byobu(v, tap_dir):
    section("Phase 6d: Homebrew byobu tap update (dustinkirkland/homebrew-byobu)")
    import hashlib

    # push_pypi_tag() cuts this tag (v["base_ver"]) locally and pushes it, but
    # a --start-from resume in a different checkout (or a skipped tag push,
    # where `gh release create` makes it on GitHub only) may not have it.
    # The git archive comparison below needs it locally; best-effort here,
    # since a genuinely missing tag still surfaces as a clear "bad revision"
    # error from that archive call either way.
    run(["git", "-C", str(BYOBU_SRC), "fetch", "origin", "tag", v["base_ver"]],
        check=False)

    tarball_url = (
        f"https://github.com/dustinkirkland/byobu"
        f"/archive/refs/tags/{v['base_ver']}.tar.gz"
    )
    print(f"  Waiting for GitHub to generate release tarball…")
    print(f"  {tarball_url}")
    tarball_data = None
    for attempt in range(20):
        try:
            tarball_data = urllib.request.urlopen(tarball_url, timeout=30).read()
            break
        except urllib.error.URLError:
            pass
        print(f"  Attempt {attempt + 1}/20 — not ready, waiting 15s…")
        time.sleep(15)
    if tarball_data is None:
        die(
            f"Timed out waiting for byobu tarball (20 attempts × 15s).\n"
            f"  Ensure the GitHub release for {v['base_ver']} exists.\n"
            f"  Resume with: python .maintainer/release.py final --start-from 6"
        )
    tarball_sha256 = hashlib.sha256(tarball_data).hexdigest()
    print(f"  sha256: {tarball_sha256}")

    # GitHub's auto-generated archive must hold exactly `git archive <tag>`
    # of our own repository before its hash goes into the formula.
    r = subprocess.run(["git", "-C", str(BYOBU_SRC), "archive", "--format=tar",
                        f"--prefix=byobu-{v['base_ver']}/", v["base_ver"]],
                       capture_output=True, check=True)
    _require_same_tree("GitHub release tarball", _tarball_tree(tarball_data),
                       _tarball_tree(r.stdout),
                       f"Compare with: git archive {v['base_ver']}")

    formula_path = tap_dir / "Formula/byobu.rb"
    formula = formula_path.read_text()
    formula = re.sub(
        r'^  url "https://github\.com/dustinkirkland/byobu/archive/refs/tags/[^"]*"',
        f'  url "{tarball_url}"',
        formula, count=1, flags=re.MULTILINE,
    )
    formula = re.sub(
        r'^  sha256 "[a-f0-9]+"',
        f'  sha256 "{tarball_sha256}"',
        formula, count=1, flags=re.MULTILINE,
    )
    formula = re.sub(
        r'^  version "[^"]*"',
        f'  version "{v["base_ver"]}"',
        formula, count=1, flags=re.MULTILINE,
    )
    formula_path.write_text(formula)

    run(["git", "-C", str(tap_dir), "pull", "--ff-only"])
    run(["git", "-C", str(tap_dir), "add", "Formula/byobu.rb"])
    dirty = run(["git", "-C", str(tap_dir), "diff", "--cached", "--quiet"],
                check=False)
    if dirty.returncode == 0:
        print("  (formula already up to date — nothing to commit)")
    else:
        run(["git", "-C", str(tap_dir), "commit", "-m", f"byobu: update to {v['base_ver']}"])
        try:
            run(["git", "-C", str(tap_dir), "push", "origin", "main"])
        except subprocess.CalledProcessError:
            run(["git", "-C", str(tap_dir), "push", "origin", "master"])

    print(f"  ✓ Homebrew byobu formula updated and pushed")
    print(f"    brew upgrade dustinkirkland/byobu/byobu")


# ── github release ────────────────────────────────────────────────────────

def _final_trustmux_tags():
    """Return sorted list of final (non-RC) trustmux-v* tags."""
    r = subprocess.run(
        ["git", "-C", str(BYOBU_SRC), "tag", "--list", "trustmux-v*"],
        capture_output=True, text=True, check=True,
    )
    tags = [t.strip() for t in r.stdout.splitlines() if t.strip()]
    # Keep only final tags (no rc in the name)
    tags = [t for t in tags if "rc" not in t.lower()]
    # Sort by the numeric version after "trustmux-v"
    def _ver_key(t):
        try:
            parts = t[len("trustmux-v"):].split(".")
            return tuple(int(x) for x in parts)
        except ValueError:
            return (0,)
    return sorted(tags, key=_ver_key)


def _build_release_notes(v):
    """Return markdown release notes built from git log since the previous final tag."""
    base_ver = v["base_ver"]
    until_tag = f"trustmux-v{v['pypi_version']}"

    # Find the tag that immediately precedes until_tag in the sorted final-tag list
    all_tags = _final_trustmux_tags()
    try:
        idx = all_tags.index(until_tag)
    except ValueError:
        return f"byobu {base_ver} / trustmux {v['pypi_version']}"

    if idx == 0:
        return f"byobu {base_ver} / trustmux {v['pypi_version']}"

    prev_tag = all_tags[idx - 1]

    until_tag = f"trustmux-v{v['pypi_version']}"
    r = subprocess.run(
        ["git", "-C", str(BYOBU_SRC), "log", "--oneline", f"{prev_tag}..{until_tag}"],
        capture_output=True, text=True, check=True,
    )

    subjects = []
    for line in r.stdout.strip().splitlines():
        parts = line.split(None, 1)
        if len(parts) < 2:
            continue
        subject = parts[1]
        if subject.startswith("bump version to "):
            continue
        # Contributor-authored text on a public release page: strip control
        # characters and neutralise markdown so a subject cannot smuggle in
        # links or formatting.
        subject = re.sub(r"[\x00-\x1f\x7f]", "", subject)
        subject = re.sub(r"([\\`*_\[\]<>~|])", r"\\\1", subject)
        subjects.append(subject)

    if not subjects:
        return f"byobu {base_ver} / trustmux {v['pypi_version']}"

    bullets = "\n".join(f"- {s}" for s in subjects)
    return (
        f"## byobu {base_ver} / trustmux {v['pypi_version']}\n\n"
        f"Changes since {prev_tag}:\n\n"
        f"{bullets}\n"
    )


def create_github_release(v, mode):
    section("Phase 6: GitHub release" if mode == "rc" else "Phase 7: GitHub release")
    tag = f"trustmux-v{v['pypi_version']}"

    def _release_exists(release_tag):
        result = run(
            ["gh", "release", "view", release_tag, "--repo", "dustinkirkland/byobu"],
            check=False,
        )
        return result.returncode == 0

    if mode == "rc":
        notes = (
            f"Release candidate.\n\n"
            f"pip install trustmux=={v['pypi_version']}\n"
            f"PPA: ppa:byobu/ppa  ({v['ppa_base']}~{{series}}1)"
        )
        if _release_exists(tag):
            print(f"  (release {tag} already exists — skipping)")
        else:
            run([
                "gh", "release", "create", tag,
                "--repo", "dustinkirkland/byobu",
                "--title", f"Trustmux {v['pypi_version']} (RC)",
                "--prerelease",
                "--notes", notes,
            ])
    else:
        notes = _build_release_notes(v)
        print(f"  Release notes preview:\n")
        for line in notes.splitlines():
            print(f"    {line}")
        print()

        if _release_exists(tag):
            print(f"  (release {tag} already exists — updating notes)")
            run([
                "gh", "release", "edit", tag,
                "--repo", "dustinkirkland/byobu",
                "--notes", notes,
            ])
        else:
            run([
                "gh", "release", "create", tag,
                "--repo", "dustinkirkland/byobu",
                "--title", f"Trustmux {v['pypi_version']}",
                "--notes", notes,
            ])
        byobu_tag = v["base_ver"]
        if _release_exists(byobu_tag):
            print(f"  (release {byobu_tag} already exists — updating notes)")
            run([
                "gh", "release", "edit", byobu_tag,
                "--repo", "dustinkirkland/byobu",
                "--notes", notes,
            ])
        else:
            run([
                "gh", "release", "create", byobu_tag,
                "--repo", "dustinkirkland/byobu",
                "--title", f"byobu {v['base_ver']}",
                "--notes", notes,
            ])

    print("  ✓ GitHub release done")


# ── sign and upload ───────────────────────────────────────────────────────

def _sha256_stream(cmd, cwd=None):
    import hashlib
    h = hashlib.sha256()
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, cwd=cwd) as p:
        for chunk in iter(lambda: p.stdout.read(1 << 20), b""):
            h.update(chunk)
    if p.returncode != 0:
        die(f"{cmd[0]} failed while hashing")
    return h.hexdigest()


def verify_orig_tarballs(outdir, subdirs, pkg):
    """The source packages were produced inside containers pulled by mutable
    tag; before the maintainer's key goes on them, check that each
    .orig.tar.gz really is `git archive HEAD` of this checkout (same tar
    stream once decompressed), and that the .dsc names that exact file."""
    import hashlib
    checked = 0
    for subdir in subdirs:
        for orig in sorted((outdir / subdir).glob(f"{pkg}_*.orig.tar.gz")):
            upver = orig.name[len(pkg) + 1:-len(".orig.tar.gz")]
            want = _sha256_stream(["git", "-C", str(BYOBU_SRC), "archive",
                                   "--format=tar", f"--prefix={pkg}-{upver}/", "HEAD"])
            got = _sha256_stream(["gzip", "-dc", str(orig)])
            if want != got:
                die(f"{orig} does not match `git archive HEAD` of {BYOBU_SRC}.\n"
                    f"  The build container produced source that is not this tree.\n"
                    f"  Do not sign it. (--no-verify-orig skips this check.)")
            gz_sha = hashlib.sha256(orig.read_bytes()).hexdigest()
            for dsc in sorted((outdir / subdir).glob(f"{pkg}_{upver}-*.dsc")):
                text = dsc.read_text()
                if f"{gz_sha} {orig.stat().st_size} {orig.name}" not in text:
                    die(f"{dsc.name} does not list {orig.name} with its actual "
                        f"sha256 — refusing to sign.")
            checked += 1
            print(f"  ✓ {orig.name} is git archive HEAD; .dsc checksums agree")
    if not checked:
        die(f"No {pkg}_*.orig.tar.gz found under {outdir} to verify")


def _tar_content_diff(a, b):
    """Compare two .tar.xz archives by member content (name, kind, and for
    files/symlinks their bytes/target), ignoring the tar stream's own
    encoding: member order, embedded timestamps, and xz compression
    settings are not guaranteed identical between two independent builds
    of byte-identical input, so comparing compressed bytes directly gives
    false positives (confirmed directly: a real second build of unmodified
    input differed in raw bytes, but every extracted file was identical).
    Returns a list of human-readable mismatch descriptions (empty if the
    two archives' actual content is the same)."""
    import tarfile

    def _members(path):
        out = {}
        with tarfile.open(path, "r:xz") as tf:
            for m in tf.getmembers():
                parts = Path(m.name).parts
                rel = Path(*parts[1:]) if len(parts) > 1 else Path(".")
                if m.isdir():
                    out[rel] = ("dir", None)
                elif m.issym() or m.islnk():
                    out[rel] = ("link", m.linkname)
                elif m.isfile():
                    out[rel] = ("file", tf.extractfile(m).read())
        return out

    got, want = _members(a), _members(b)
    problems = []
    for extra in sorted(set(got) - set(want)):
        problems.append(f"present but not expected: {extra}")
    for missing in sorted(set(want) - set(got)):
        problems.append(f"expected but missing: {missing}")
    for common in sorted(set(got) & set(want)):
        gk, gv = got[common]
        wk, wv = want[common]
        if gk != wk:
            problems.append(f"{common}: {a.name} is a {gk}, {b.name} is a {wk}")
        elif gv != wv:
            problems.append(f"content differs: {common}")
    return problems


def verify_native_tarballs(outdir, pkg):
    """RC/PPA builds force debian/source/format to "3.0 (native)"
    (_PPA_SERIES_SCRIPT) -- a native package has no separate orig tarball
    at all, just one combined {pkg}_{version}.tar.xz, so verify_orig_tarballs
    (which looks for {pkg}_*.orig.tar.gz) can never find anything there and
    was never meant to cover this path. That doesn't mean nothing needs
    checking: the same threat verify_orig_tarballs exists for -- a
    compromised build container (pulled by mutable tag) producing source
    that didn't actually come from this git checkout, then getting signed
    with the maintainer's real key -- applies just as much here, and the
    PPA is a real channel real users install from, not just RC scaffolding.

    Rebuilds the same source package fresh, in a throwaway container, from
    this exact checkout, and requires the result to have identical content
    (see _tar_content_diff) to what the original build container produced.
    A first attempt at this compared extracted file trees directly and hit
    a real false positive: dpkg-source silently drops VCS metadata
    (.gitignore, .gitattributes, .bzrignore, ...) from the tarball it
    builds, so a naive "does every git-archived file appear in the
    tarball" check flags legitimate output as tampered. Reusing the real
    dpkg-source tool for the comparison side-steps needing to know (and
    keep in sync with) its exact exclusion rules -- if a future dpkg
    version changes what it drops, both sides of the comparison change
    together automatically. Only genuine unreproducibility risk: debian/
    changelog's synthetic top stanza embeds a build-time `date -R`
    timestamp with no fixed value to reproduce -- and no security property
    worth verifying anyway, since a tampered container could fake a
    plausible-looking one just as easily as a real one -- so it's read
    verbatim from the real tarball and reused rather than regenerated.
    Everything after that stanza in debian/changelog is checked against
    the currently-fetched salsa/debian/latest explicitly, since that
    genuinely is meant to be reproducible and is exactly the kind of
    thing worth catching tampering in.
    """
    import tarfile
    import tempfile
    debian_dir = BYOBU_SRC / "debian"
    if not debian_dir.is_dir():
        die("verify_native_tarballs(): debian/ not present -- call inside "
            "the prepare_debian()/cleanup_debian() window")
    checked = 0
    for tb in sorted((outdir / "ppa").glob(f"{pkg}_*.tar.xz")):
        ppa_ver = tb.name[len(pkg) + 1:-len(".tar.xz")]
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            with tarfile.open(tb, "r:xz") as tf:
                tf.extractall(tdp, filter="data")
            roots = [p for p in tdp.iterdir() if p.is_dir()]
            if len(roots) != 1:
                die(f"{tb.name}: expected exactly one top-level directory, found {len(roots)}")
            got_root = roots[0]

            fmt = (got_root / "debian" / "source" / "format").read_text()
            if fmt != "3.0 (native)\n":
                die(f"{tb.name}: debian/source/format is {fmt!r}, expected "
                    f"'3.0 (native)\\n' -- refusing to sign.")

            got_changelog = (got_root / "debian" / "changelog").read_text().splitlines(keepends=True)
            synthetic_stanza = "".join(got_changelog[:6])  # 3 printf calls x 2 lines each
            real_changelog = got_changelog[6:]
            want_changelog = debian_dir.joinpath("changelog").read_text().splitlines(keepends=True)
            if real_changelog != want_changelog:
                die(f"{tb.name}: debian/changelog (after the synthetic top stanza) does "
                    f"not match the currently-fetched salsa/debian/latest changelog.\n"
                    f"  Do not sign it. (--no-verify-orig skips this check.)")

        # Rebuild in a throwaway container, not on the host: dpkg-buildpackage
        # -S still needs `debian/rules clean`, which needs debhelper -- a
        # real new dependency this function would otherwise impose on
        # whatever machine runs release.py, unlike every other check here.
        # Every actual build in this file already runs in Docker for
        # exactly this reason; the verification rebuild should too, reusing
        # the same toolchain-install list _PPA_SERIES_SCRIPT itself uses.
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            srcdir = tdp / f"{pkg}-{ppa_ver}"
            srcdir.mkdir()
            run(["bash", "-c",
                 f"git -C {shlex.quote(str(BYOBU_SRC))} archive HEAD | "
                 f"tar -x -C {shlex.quote(str(srcdir))}"])
            shutil.copytree(debian_dir, srcdir / "debian")
            (srcdir / "debian" / "source" / "format").write_text("3.0 (native)\n")
            (srcdir / "debian" / "changelog").write_text(synthetic_stanza + "".join(want_changelog))
            run([
                "docker", "run", "--rm", "-v", f"{tdp}:/build",
                "ubuntu:noble", "bash", "-c",
                "set -eo pipefail; export DEBIAN_FRONTEND=noninteractive; "
                "apt-get update -qq; "
                "apt-get install -y --no-install-recommends "
                "build-essential dpkg-dev debhelper dh-python "
                "gettext-base automake autoconf "
                "python3 python3-all python3-cryptography python3-tornado "
                "devscripts bc ca-certificates >/dev/null 2>&1; "
                f"cd /build/{shlex.quote(srcdir.name)} && "
                "dpkg-buildpackage -S -us -uc -d",
            ])
            rebuilt = tdp / f"{pkg}_{ppa_ver}.tar.xz"
            if not rebuilt.is_file():
                die(f"verify_native_tarballs(): container rebuild of {tb.name} produced no "
                    f"{rebuilt.name}")
            # Compare actual member content, not compressed bytes: two
            # independent dpkg-source/xz invocations over byte-identical
            # input do not necessarily produce byte-identical .tar.xz
            # files (tar-stream member order, embedded timestamps, xz
            # settings are not guaranteed reproducible without deliberate
            # extra effort -- confirmed directly: a real rebuild of
            # unmodified input differed in raw bytes but `diff -rq
            # --no-dereference` on the two extracted trees found nothing).
            mismatches = _tar_content_diff(tb, rebuilt)
            if mismatches:
                detail = "\n    ".join(mismatches[:20])
                more = f"\n    … and {len(mismatches) - 20} more" if len(mismatches) > 20 else ""
                die(f"{tb.name} does not match a fresh rebuild of the same checkout "
                    f"(same git HEAD, same salsa/debian/latest, same synthetic changelog "
                    f"stanza):\n    {detail}{more}\n"
                    f"  The build container produced source that is not this tree.\n"
                    f"  Do not sign it. (--no-verify-orig skips this check.)")
        checked += 1
        print(f"  ✓ {tb.name} matches a fresh rebuild of git archive HEAD + salsa/debian/latest")
    if not checked:
        die(f"No {pkg}_*.tar.xz found under {outdir}/ppa to verify")


def sign_and_upload(v, identity, mode, verify_orig=True):
    section("Phase 7: Sign and upload" if mode == "rc" else "Phase 8: Sign and upload")
    outdir = v["outdir"]
    gpgkey = identity["GPGKEY"]
    private_dir(outdir)

    # ── Step 1: GPG signing ──────────────────────────────────────────────────
    print(f"\n── Step 1: GPG signing  (key: {gpgkey})")
    subdirs = ["ppa"] if mode == "rc" else ["debian", "ubuntu"]
    if verify_orig:
        if mode == "rc":
            # RC/PPA builds force native format (_PPA_SERIES_SCRIPT) -- one
            # combined .tar.xz, no separate .orig.tar.gz -- unlike final's
            # debian/ubuntu subdirs, which both keep real quilt format with
            # a genuine orig tarball. See verify_native_tarballs for why
            # this still needs its own, differently-shaped verification
            # rather than just being skipped.
            verify_native_tarballs(outdir, v["pkg"])
        else:
            verify_orig_tarballs(outdir, subdirs, v["pkg"])
    debian_sha = review_debian_latest()
    to_sign = [f for subdir in subdirs
               for f in sorted((outdir / subdir).glob("*_source.changes"))]
    for f in to_sign:
        print(f"  {f.relative_to(outdir)}")
    # Always asks, whatever -i says: this is the step that publishes under
    # the maintainer's signature.  Everything before it was reversible.
    if not confirm(f"  Sign {len(to_sign)} source package(s) with {gpgkey} and "
                   f"continue to upload?", always=True):
        die("Not signed.")
    signed = 0
    for subdir in subdirs:
        for f in sorted((outdir / subdir).glob("*_source.changes")):
            print(f"  Signing: {f.name}")
            run(["debsign", "-k", gpgkey, str(f)])
            signed += 1
    if not signed:
        die(f"No *_source.changes files found under {outdir}")
    print(f"  ✓ {signed} file(s) signed.")
    record_debian_latest(debian_sha)

    # ── Step 2: PPA (RC only) ────────────────────────────────────────────────
    if mode == "rc":
        print("\n── Step 2: PPA  ppa:byobu/ppa")
        if confirm("  Upload all series to ppa:byobu/ppa?", skippable=True):
            for f in sorted((outdir / "ppa").glob("*_source.changes")):
                print(f"  dput ppa:byobu/ppa {f.name}")
                run(["dput", "ppa:byobu/ppa", str(f)])
            print("  ✓ PPA uploads done.")
            print("    Monitor: https://launchpad.net/~byobu/+archive/ubuntu/ppa")
        else:
            print("  Skipped.")

    # ── Step 2: Ubuntu dev series (final only) ───────────────────────────────
    if mode == "final":
        print(f"\n── Step 2: Ubuntu {v['devel_series']}  (dev series)")
        ubuntu_changes = sorted((outdir / "ubuntu").glob("*_source.changes"))
        if ubuntu_changes:
            if confirm(f"  Upload to Ubuntu {v['devel_series']}?", skippable=True):
                for f in ubuntu_changes:
                    run(["dput", "ubuntu", str(f)])
                print(f"  ✓ Ubuntu {v['devel_series']} upload done.")
            else:
                print("  Skipped.")
        else:
            print("  (no ubuntu .changes files found — skipping)")

    # ── Step 3: Debian mentors (final only — RC no longer builds a Debian source
    #    package; see the note in main()) ────────────────────────────────────
    if mode == "final":
        print(f"\n── Step 3: Debian unstable  (mentors.debian.net)")
        deb_changes = sorted((outdir / "debian").glob("*_source.changes"))
        if deb_changes:
            if confirm("  Upload to mentors.debian.net for sponsor review?", skippable=True):
                run(["dput", "mentors", str(deb_changes[0])])
                print(f"\n  ✓ Uploaded. Email Andreas Tille <tille@debian.org>:")
                print(f"    Subject: byobu {v['base_ver']} sponsorship request (unstable)")
                print(f"    Body:    https://mentors.debian.net/package/byobu")
            else:
                print("  Skipped.")
        else:
            print("  (no debian .changes files found — skipping)")

    print("\n  ✓ Sign and upload complete.")
    if mode == "final":
        print(f"\n  Next: ./.maintainer/release.py open-dev")


# ── phase 8: website screenshots (final only) ─────────────────────────────

def update_website_screenshots(v):
    """Regenerate PWA demo PNGs and push them to the trustmux-web repo."""
    import tempfile
    section("Phase 8: Regenerate website screenshots → trustmux-web")

    mobile_dir  = BYOBU_SRC / "mobile"
    venv_python = mobile_dir / ".venv" / "bin" / "python"
    gen_script  = mobile_dir / "generate_screenshots.py"

    if not venv_python.exists():
        die(
            f"Mobile venv not found at {venv_python}\n"
            "  Run: cd mobile && uv venv && uv pip install -e '.[dev]' cairosvg pillow"
        )
    if not gen_script.exists():
        die(f"generate_screenshots.py not found at {gen_script}")

    # Locate trustmux-web repo
    web_repo = None
    for candidate in [
        Path.home() / "src/trustmux-web",
        Path.home() / "trustmux-web",
        BYOBU_SRC.parent / "trustmux-web",
    ]:
        if (candidate / ".git").is_dir():
            web_repo = candidate
            break
    if not web_repo:
        die("trustmux-web repo not found. Clone it to ~/src/trustmux-web first.")

    with tempfile.TemporaryDirectory() as tmpdir:
        run([str(venv_python), str(gen_script), "--out-dir", tmpdir])
        shots_dir = web_repo / "screenshots"
        shots_dir.mkdir(exist_ok=True)
        for png in sorted(Path(tmpdir).glob("*.png")):
            shutil.copy2(png, shots_dir / png.name)
            print(f"  copied {png.name} → {shots_dir}/")

    run(["git", "-C", str(web_repo), "add", "screenshots/"])
    dirty = run(
        ["git", "-C", str(web_repo), "diff", "--cached", "--quiet"], check=False
    )
    if dirty.returncode != 0:
        run([
            "git", "-C", str(web_repo), "commit", "-m",
            f"Regenerate PWA screenshots for trustmux {v['pypi_version']}",
        ])
        run(["git", "-C", str(web_repo), "push"])
        print(f"  ✓ Screenshots updated and pushed to trustmux-web ({v['pypi_version']})")
    else:
        print("  (screenshots unchanged — nothing to push)")


# ── debian/ build helper ─────────────────────────────────────────────────
#
# debian/ is not part of this repo — salsa/debian/latest is its only source
# of truth (see .maintainer/DEBIAN_PACKAGING_CONTEXT.md).  Docker build steps
# mount BYOBU_SRC as /src and expect debian/ at the root, so prepare_debian()
# fetches it from Salsa for the duration of the build; cleanup_debian()
# removes it afterwards.  The root-level debian/ is gitignored so it can
# never be committed here by accident.

_DEBIAN_LATEST_SEEN = RELEASE_CACHE / "debian-latest.last-signed"


def review_debian_latest():
    """Show what changed on salsa/debian/latest since the last release we
    signed, so the packaging that is about to be built, signed and uploaded
    under the maintainer's key has at least been looked at.  debian/ is
    fetched at tip from a repository other people can push to."""
    new = run(["git", "-C", str(BYOBU_SRC), "rev-parse", "salsa/debian/latest"],
              capture=True).stdout.strip()
    last = _DEBIAN_LATEST_SEEN.read_text().strip() if _DEBIAN_LATEST_SEEN.exists() else ""
    print(f"  salsa/debian/latest: {new[:12]}"
          + (f"  (last signed: {last[:12]})" if last else "  (no record of a previous release)"))
    if last and last != new:
        r = run(["git", "-C", str(BYOBU_SRC), "log", "--oneline", "--no-decorate",
                 f"{last}..{new}", "--", "debian"], capture=True, check=False)
        if r.returncode == 0 and r.stdout.strip():
            print("  debian/ commits since the last release you signed:")
            for line in r.stdout.strip().splitlines():
                print(f"    {line}")
            r = run(["git", "-C", str(BYOBU_SRC), "diff", "--stat", f"{last}..{new}",
                     "--", "debian"], capture=True, check=False)
            for line in r.stdout.strip().splitlines():
                print(f"    {line}")
        else:
            print(f"  (history from {last[:12]} is not linear to {new[:12]}; "
                  f"review it by hand: git log {last[:12]}..{new[:12]} -- debian)")
    return new


def record_debian_latest(sha):
    private_dir(RELEASE_CACHE)
    _DEBIAN_LATEST_SEEN.write_text(sha + "\n")


def _extract_debian_into(dst_root: Path):
    """Fetch salsa/debian/latest and extract its debian/ tree under dst_root
    (BYOBU_SRC for a real release build, an isolated worktree for test-pr).
    The fetch itself only updates refs in BYOBU_SRC's .git — safe to repeat
    against any target."""
    dst = dst_root / "debian"
    if dst.exists():
        shutil.rmtree(dst)
    run(["git", "-C", str(BYOBU_SRC), "fetch", "salsa", "debian/latest"])
    run([
        "bash", "-c",
        f"git -C {shlex.quote(str(BYOBU_SRC))} archive salsa/debian/latest debian "
        f"| tar -x -C {shlex.quote(str(dst_root))}",
    ])
    if not dst.is_dir():
        die(f"_extract_debian_into({dst_root}): fetched salsa/debian/latest but debian/ was not extracted")


def prepare_debian():
    review_debian_latest()
    _extract_debian_into(BYOBU_SRC)


def cleanup_debian():
    dst = BYOBU_SRC / "debian"
    if dst.exists():
        shutil.rmtree(dst)


# ── phase 9: Salsa push (final only) ─────────────────────────────────────

def push_salsa(v, identity):
    """Seed salsa/upstream/latest with the new release tarball and merge it
    into salsa/debian/latest via gbp's standard import-orig workflow, then
    add a minimal debian/changelog stanza for the new upstream version.

    We never touch debian/ content ourselves beyond that one mechanical
    changelog stanza — everything else about debian/ (control, rules,
    actual packaging changes) is maintained directly on salsa/debian/latest
    (see .maintainer/DEBIAN_PACKAGING_CONTEXT.md). gbp import-orig's default
    merge brings new upstream source onto debian/latest without disturbing
    debian/, exactly like a normal Debian packaging workflow. Both pushes
    are plain (non-force) fast-forwards; they fail loudly if Salsa has
    diverged instead of silently overwriting it.

    debian/changelog gets only "New upstream release" — per Andreas Tille's
    guidance (2026-07-14), debian/changelog documents packaging changes
    only, never upstream feature/bugfix history. That curated content
    belongs in the top-level ChangeLog file (part of the upstream tarball
    itself, auto-installed by dh_installchangelogs) — which must already
    have a matching top entry by this point; see determine_versions()'s
    changelog-currency check in final mode.
    """
    section("Phase 9: Push to Debian Salsa (upstream/latest → debian/latest via gbp)")
    base_ver = v["base_ver"]
    tag = base_ver  # e.g. "7.14"

    # Resolve the byobu version tag to a commit hash.
    r = run(
        ["git", "-C", str(BYOBU_SRC), "rev-parse", tag],
        capture=True, check=False,
    )
    if r.returncode != 0:
        print(f"  (tag {tag} not found locally — fetching from origin)")
        run(["git", "-C", str(BYOBU_SRC), "fetch", "origin",
             f"refs/tags/{tag}:refs/tags/{tag}"])
        r = run(["git", "-C", str(BYOBU_SRC), "rev-parse", tag], capture=True)

    commit = r.stdout.strip()
    print(f"  Tag:    {tag}")
    print(f"  Commit: {commit}")

    # Push the release tag to Salsa too, for reference; skip if already present.
    remote = run(
        ["git", "-C", str(BYOBU_SRC), "ls-remote", "--tags", "salsa", tag],
        capture=True,
    )
    if remote.stdout.strip():
        print(f"  (tag {tag} already on salsa — skipping tag push)")
    else:
        run(["git", "-C", str(BYOBU_SRC), "push", "salsa", tag])
        print(f"  ✓ Tag {tag} pushed to salsa")

    # ── seed upstream/latest and merge into debian/latest via gbp ─────────
    # This is the workflow Andreas Tille confirmed (2026-07-05): run
    # gbp import-orig --upstream-branch=upstream/latest in a Salsa clone.
    # We work in a temp clone so the local working tree is untouched.
    import tempfile
    section("Phase 9b: gbp import-orig (upstream/latest, merged into debian/latest)")

    tarball_name = f"{v['pkg']}_{base_ver}.orig.tar.gz"

    with tempfile.TemporaryDirectory(prefix="byobu-salsa-") as tmpdir:
        # The tarball lives in this private, unpredictable directory, not in
        # $TMPDIR under a guessable name where a pre-planted file or symlink
        # could be what git archive writes into and gbp import-orig reads back.
        tarball = Path(tmpdir) / tarball_name
        print(f"  Generating {tarball_name} from tag {tag}…")
        run([
            "git", "-C", str(BYOBU_SRC), "archive",
            "--format=tar.gz",
            f"--prefix={v['pkg']}-{base_ver}/",
            f"--output={tarball}",
            tag,
            # .gitignore's /debian/ rule exists only to keep prepare_debian()'s
            # transient, Docker-only checkout out of *this* repo's working tree
            # (see the comment above prepare_debian()) -- it has no business as
            # "upstream source". gbp import-orig merges this tarball's tree into
            # debian/latest, so shipping it would merge that rule into the actual
            # Debian packaging branch's own .gitignore, where it then makes every
            # `git add debian/<anything>` -- including the dch commit below --
            # look like an attempt to add an ignored path. Exactly what happened
            # cutting 7.17.
            "--", ".", ":!.gitignore",
        ])
        print(f"  ✓ {tarball}")
        salsa_clone = Path(tmpdir) / "byobu"
        print("  Cloning Salsa…")
        run(["git", "clone", "git@salsa.debian.org:debian/byobu.git",
             str(salsa_clone)])

        # git clone already checks out Salsa's default branch (debian/latest)
        # locally -- fetching it again here would fail with "refusing to
        # fetch into branch checked out". gbp also needs local branches for
        # upstream/latest and pristine-tar (gbp.conf: pristine-tar = True)
        # to import the tarball, merge it, and extend the pristine-tar
        # delta history.
        run(["git", "-C", str(salsa_clone), "fetch", "origin",
             "refs/heads/upstream/latest:refs/heads/upstream/latest",
             "refs/heads/pristine-tar:refs/heads/pristine-tar"],
            check=False)
        branch = run(
            ["git", "-C", str(salsa_clone), "branch", "--show-current"],
            capture=True,
        ).stdout.strip()
        if branch != "debian/latest":
            die(f"Expected Salsa's default checked-out branch to be "
                f"debian/latest, got {branch!r}")

        # Import the tarball into upstream/latest and merge it into
        # debian/latest — gbp's default behaviour.  debian/ itself is
        # untouched by the merge since upstream commits never contain it.
        # gbp also tags the imported commit upstream/<version> locally —
        # that tag must be pushed too, or it only ever exists in this
        # throwaway clone and is lost the moment tmpdir is removed.
        # gbp guesses the version from the tarball name and asks to confirm
        # it unless told: it's base_ver, from configure.ac, so say so.
        run([
            "gbp", "import-orig", "--no-interactive",
            f"--upstream-version={base_ver}",
            "--upstream-branch=upstream/latest",
            "--debian-branch=debian/latest",
            str(tarball),
        ], cwd=str(salsa_clone))

        upstream_tag = f"upstream/{base_ver}"
        tag_check = run(
            ["git", "-C", str(salsa_clone), "rev-parse", "--verify", "-q",
             f"refs/tags/{upstream_tag}"],
            check=False, capture=True,
        )
        if tag_check.returncode != 0:
            die(f"gbp import-orig did not create the expected tag "
                f"{upstream_tag} — inspect {salsa_clone} before retrying.")

        # ── minimal debian/changelog stanza (packaging-only; see docstring) ──
        section("Phase 9c: debian/changelog — minimal new-upstream-release stanza")
        # Not `dch --newversion`: that stacks a new stanza on top of any
        # not-yet-uploaded one and strands its Closes:/LP: lines (see
        # fold_debian_changelog()).
        changelog = salsa_clone / "debian" / "changelog"
        fold_debian_changelog(changelog, v["pkg"], base_ver,
                              identity["DEBFULLNAME"], identity["DEBEMAIL"])
        closes = run(["dpkg-parsechangelog", "-l", str(changelog), "-S", "Closes"],
                     capture=True, check=False).stdout.split()
        lp = run(["dpkg-parsechangelog", "-l", str(changelog),
                  "-S", "Launchpad-Bugs-Fixed"], capture=True, check=False).stdout.split()
        print(f"  {base_ver}-1 closes: Debian {' '.join('#' + b for b in closes) or '(none)'}"
              f"; LP {' '.join('#' + b for b in lp) or '(none)'}")
        # That edits debian/changelog on disk; commit it explicitly (gbp
        # import-orig's own commit above never touches debian/).
        # -f: belt and suspenders alongside excluding .gitignore from the
        # upstream tarball above -- debian/changelog is always meant to be
        # tracked here, so forcing past a stray ignore rule (this one or any
        # other) is correct regardless of where it came from.
        run(["git", "-C", str(salsa_clone), "add", "-f", "debian/changelog"])
        run(["git", "-C", str(salsa_clone), "commit", "-m",
             f"debian/changelog: new upstream release {base_ver}"])
        print(f"  ✓ debian/changelog: {base_ver}-1 UNRELEASED stanza written")

        # Push all three branches plus the upstream tag — never force.  A
        # rejected push here means Salsa moved since we cloned; re-run
        # rather than overwrite it.
        push = run(
            ["git", "-C", str(salsa_clone), "push", "origin",
             "refs/heads/upstream/latest:refs/heads/upstream/latest",
             "refs/heads/debian/latest:refs/heads/debian/latest",
             "refs/heads/pristine-tar:refs/heads/pristine-tar",
             f"refs/tags/{upstream_tag}:refs/tags/{upstream_tag}"],
            check=False,
        )
        if push.returncode != 0:
            die(
                "Push to salsa/upstream/latest, salsa/debian/latest, "
                "salsa/pristine-tar, or the upstream tag was rejected "
                "(non-fast-forward).\n"
                "  Someone else likely pushed to Salsa concurrently — "
                "re-run the release."
            )
        print(f"  ✓ salsa/upstream/latest, salsa/debian/latest, salsa/pristine-tar, "
              f"and tag {upstream_tag} updated with {v['pkg']} {base_ver}")

    print(f"    https://salsa.debian.org/debian/byobu")


# ── summary ───────────────────────────────────────────────────────────────

def offer_local_install(debs):
    """Offer to install the just-built .deb(s) right after showing the
    command for it -- saves retyping it when testing the build on this
    same machine, which is the common case right after an rc/final build.

    Deliberately independent of --interactive/-i: that flag gates
    confirmations *within* the pipeline (each phase asking "proceed?"),
    while this is a one-off convenience question after the pipeline has
    already fully succeeded, so it always asks. Defaults to No, matching
    confirm()'s convention that a system-modifying action needs an
    explicit yes -- and unlike confirm(), a "no" here just skips the
    install rather than aborting anything, since there's nothing left to
    abort.
    """
    try:
        ans = ask("\n  Install now? [y/N] ").strip().lower()
    except (EOFError, KeyboardInterrupt):
        print()
        return
    if ans not in ("y", "yes"):
        return
    # check=False: a failed install (e.g. a dependency gap) shouldn't read
    # as the release itself having failed -- the build already succeeded
    # and the command above is still there to retry by hand.
    run(["sudo", "dpkg", "-i", *(str(d) for d in debs)], check=False)


def print_summary(v, mode):
    outdir = v["outdir"]
    mode_label = "RC" if mode == "rc" else "Release"
    banner(f"{mode_label} complete: {v['pkg']} {v['ppa_base']}")
    lines = [
        f"\n  PyPI:  trustmux-v{v['pypi_version']} → GH Actions",
        f"         https://github.com/dustinkirkland/byobu/actions",
    ]
    if mode == "rc":
        lines += [
            f"  PPA:   ppa:byobu/ppa — {v['ppa_base']}~{{series}}1",
            f"         https://launchpad.net/~byobu/+archive/ubuntu/ppa",
        ]
    else:
        lines.append(f"  Debian: byobu {v['deb_exp_version']} → unstable")
    print("\n".join(lines))
    if mode == "final":
        print(
            f"  Ubuntu: byobu {v['ubuntu_ver']} → {v['devel_series']}"
            f"\n          (files in {outdir}/ubuntu/)"
            f"\n  Homebrew: brew upgrade dustinkirkland/byobu/byobu"
            f"\n            brew upgrade dustinkirkland/trustmux/trustmux"
            f"\n  Website: trustmux-web screenshots regenerated and pushed"
        )
    rpms = sorted((outdir / "rpm").glob("*.rpm"))
    if rpms:
        print(f"\n  Fedora RPMs:")
        for r in rpms:
            print(f"    {r}")

    debs = sorted((outdir / "debs").glob("*.deb"))
    if debs:
        print(f"\n  Local install:")
        print(f"    sudo dpkg -i " + " ".join(str(d) for d in debs))
        offer_local_install(debs)

    if mode == "final":
        print("  Next: run ./release.py open-dev to bump version and open development.\n")


# ── salsa-ci: local dry-run ───────────────────────────────────────────────

_SALSA_CI_SCRIPT = r"""
set -eo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y --no-install-recommends \
  git git-buildpackage pristine-tar devscripts debhelper dh-python \
  gettext-base automake autoconf \
  python3 python3-all python3-cryptography python3-tornado \
  bc ca-certificates 2>&1 | tail -10

# lintian on its own: debuild (gbp's builder) runs it after the build. sid
# is sometimes mid-transition and can't install it (rc17: lintian needs
# libsereal-decoder-perl 7.013, which breaks the 7.012 encoder still in
# sid), which says nothing about byobu; take it from testing then, and
# failing that, build without it, saying so.
if ! apt-get install -y --no-install-recommends lintian >/tmp/lintian-apt.log 2>&1; then
  echo "WARNING: lintian isn't installable from sid today:"; tail -3 /tmp/lintian-apt.log
  echo "deb http://deb.debian.org/debian testing main" > /etc/apt/sources.list.d/testing.list
  apt-get update -qq
  if apt-get install -y --no-install-recommends -t testing lintian >/tmp/lintian-apt.log 2>&1; then
    echo "lintian installed from testing instead: $(lintian --version)"
  else
    echo "WARNING: nor from testing; building without lintian:"; tail -3 /tmp/lintian-apt.log
  fi
fi

# The bind-mounted /src is owned by the host user, not root inside the
# container.  Allow all directories so git clone can read it.
git config --global --add safe.directory '*'
git clone /src /build/byobu
cd /build/byobu

# gbp.conf sets pristine-tar = True; pull in the real pristine-tar branch
# (fetched from Salsa on the host) so gbp can find the orig tarball delta.
git fetch /pristine-tar.bundle pristine-tar:pristine-tar

# Simulate the debian/latest branch that the real Salsa CI checks out.
# Real debian/latest's non-debian/ content is whatever the last `gbp
# import-orig` merged there — i.e. the last *released* upstream version, not
# current dev HEAD. Checking out current master here would diff a
# post-release dev tree (new commits since the last final) against the
# pristine-tar delta for the last release, which dpkg-source correctly
# rejects as "unexpected upstream changes" even though nothing is actually
# wrong. Check out the matching upstream/<version> tag instead — created by
# push_salsa()'s gbp import-orig on every final release — so this simulation
# builds the same tree the real debian/latest actually has.
# gbp reads debian/changelog from git (HEAD:debian/changelog), not from disk,
# so we must commit debian/ into the clone — not just copy it.
CHANGELOG_VER=$(dpkg-parsechangelog -l /src/debian/changelog -S Version | sed 's/-[^-]*$//')
echo "debian/changelog declares upstream version: $CHANGELOG_VER"
git checkout -b debian/latest "upstream/${CHANGELOG_VER}"
cp -a /src/debian debian/
git config user.email "ci@salsa.local"
git config user.name "Salsa CI"
git add -f debian/
git commit -q -m "debian: add packaging directory (Salsa CI simulation)"

echo "--- debian/gbp.conf ---"
cat debian/gbp.conf

echo "--- gbp buildpackage (mimicking Salsa CI) ---"
gbp buildpackage \
  --git-export-dir=/tmp/build-area \
  --git-no-sign-tags \
  --git-ignore-branch \
  -us -uc -d -sa

echo "--- Build output ---"
ls -lh /tmp/build-area/

echo "=== Salsa CI simulation PASSED ==="
"""


def run_salsa_ci():
    """Run a local Docker build that mimics the Debian Salsa CI pipeline.

    Clones the repo inside the container so gbp has a clean git view, then
    runs gbp buildpackage with the same flags the Salsa CI uses.  Lets you
    catch gbp / quilt / lintian failures before pushing to salsa.

    gbp.conf sets pristine-tar = True, so the synthetic debian/latest clone
    needs a real pristine-tar branch too — /src is just the read-only GitHub
    checkout, which doesn't have one, so it's fetched from Salsa and handed
    to the container as a bundle.
    """
    import tempfile
    banner("Salsa CI local simulation (docker debian:sid + gbp buildpackage)")
    print("  Fetching salsa/pristine-tar for the simulation…")
    run(["git", "-C", str(BYOBU_SRC), "fetch", "salsa", "pristine-tar"], check=False)
    bundle_dir = Path(tempfile.mkdtemp(prefix="byobu-pristine-"))
    bundle = bundle_dir / "byobu-pristine-tar.bundle"
    had_local_branch = run(
        ["git", "-C", str(BYOBU_SRC), "rev-parse", "--verify", "-q", "pristine-tar"],
        check=False, capture=True,
    ).returncode == 0
    if had_local_branch:
        die("Local branch 'pristine-tar' already exists — remove it before running salsa-ci.")
    run(["git", "-C", str(BYOBU_SRC), "branch", "pristine-tar", "salsa/pristine-tar"])
    try:
        run(["git", "-C", str(BYOBU_SRC), "bundle", "create", str(bundle),
             "pristine-tar"])
    finally:
        run(["git", "-C", str(BYOBU_SRC), "branch", "-D", "pristine-tar"])

    print("  Cloning repo inside container and running gbp buildpackage…")
    run([
        "docker", "run", "--rm",
        "-v", f"{BYOBU_SRC}:/src:ro",
        "-v", f"{bundle}:/pristine-tar.bundle:ro",
        "debian:sid", "bash", "-c", _SALSA_CI_SCRIPT,
    ])
    shutil.rmtree(bundle_dir, ignore_errors=True)
    print("  ✓ Salsa CI simulation PASSED")
    print("    Safe to push to salsa — gbp buildpackage will succeed.")


# ── open-dev (post-final) ─────────────────────────────────────────────────

def open_dev():
    """Bump configure.ac and trustmux version files to next minor version after a final release."""
    banner("open-dev: bump to next development version")

    configure_ac = BYOBU_SRC / "configure.ac"
    _, current_ver = read_configure_ac_version()
    major, minor = current_ver.split(".")[:2]
    next_ver = f"{major}.{int(minor) + 1}"
    print(f"  {current_ver}  →  {next_ver}")

    text = configure_ac.read_text()
    text = text.replace(
        f"AC_INIT([byobu], [{current_ver}]",
        f"AC_INIT([byobu], [{next_ver}]",
    )
    configure_ac.write_text(text)

    init_py = BYOBU_SRC / "mobile" / "trustmux" / "__init__.py"
    init_text = init_py.read_text()
    init_py.write_text(
        re.sub(r'__version__ = "[^"]+"', f'__version__ = "{next_ver}"', init_text)
    )

    pyproject = BYOBU_SRC / "mobile" / "pyproject.toml"
    pyproject_text = pyproject.read_text()
    pyproject.write_text(
        re.sub(r'^version = "[^"]+"', f'version = "{next_ver}"', pyproject_text, flags=re.MULTILINE)
    )

    # Give the new cycle its own ChangeLog home from day one. Without this,
    # every curated entry added during the cycle has nowhere correct to go
    # and ends up appended under the previous (already-shipped) version's
    # heading instead -- caught only much later by determine_versions()'s
    # hard gate on the *next* final, by which point untangling months of
    # misfiled entries is exactly the kind of judgment call this pipeline
    # deliberately leaves to a human instead of automating (see that gate's
    # own comment) -- so avoid ever needing it again rather than get better
    # at doing it. UNRELEASED stands in for the date: _changelog_top_entry()
    # only ever reads the version out of the heading, so the gate is
    # satisfied as soon as a bullet lands here, and final's version check
    # below replaces it with the real date at cut time.
    fullname = _extract_bashrc_var("DEBFULLNAME")
    email = _extract_bashrc_var("DEBEMAIL")
    if not fullname or not email:
        die("Missing identity in ~/.bashrc for the new ChangeLog stanza. Add:\n"
            "  export DEBFULLNAME='Your Name'\n"
            "  export DEBEMAIL='you@example.com'")
    changelog = BYOBU_SRC / "ChangeLog"
    changelog_text = changelog.read_text()
    marker = "Entries below 7.15 are the original, unedited history"
    idx = changelog_text.index(marker)
    idx = changelog_text.index("\n\n", idx) + 2
    stanza = f"byobu ({next_ver}) UNRELEASED  {fullname} <{email}>\n\n"
    changelog.write_text(changelog_text[:idx] + stanza + changelog_text[idx:])

    # Refresh the lockfile every cycle so it never has the chance to drift for
    # months the way it did before GHSA-pw6j-qg29-8w7f: mobile/pyproject.toml
    # picked up a raised tornado floor mid-cycle (68a68a0a) but mobile/uv.lock
    # was never regenerated, so the vulnerable version stayed locked — and
    # that's the file Dependabot actually scans. check_uv_lock_fresh() is the
    # backstop that catches a mid-cycle drift like that one immediately; this
    # is the routine upkeep that keeps it from accumulating in the first place.
    uv = shutil.which("uv")
    if not uv:
        die("uv not found — required to refresh mobile/uv.lock.\n"
            "  https://docs.astral.sh/uv/getting-started/installation/")
    run([uv, "lock"], cwd=str(BYOBU_SRC / "mobile"))

    run(["git", "-C", str(BYOBU_SRC), "add",
         "configure.ac",
         "mobile/trustmux/__init__.py",
         "mobile/pyproject.toml",
         "mobile/uv.lock",
         "ChangeLog"])
    run(["git", "-C", str(BYOBU_SRC), "commit",
         "-m", f"bump version to {next_ver} and open for development"])
    print(f"  ✓ Committed: bump version to {next_ver} (uv.lock refreshed)")


# ── main ──────────────────────────────────────────────────────────────────

def main():
    parser = argparse.ArgumentParser(
        description="byobu/trustmux release pipeline",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="Modes: rc (default), final, open-dev, salsa-ci, test-pr <PR#|branch>",
    )
    parser.add_argument(
        "mode", nargs="?",
        choices=["rc", "final", "open-dev", "salsa-ci", "test-pr"],
        default="rc",
    )
    parser.add_argument(
        "pr_ref", nargs="?", metavar="PR",
        help="PR number or branch to test — required for, and only used by, test-pr mode",
    )
    parser.add_argument(
        "--start-from",
        metavar="PHASE",
        choices=_PHASE_ORDER + ["6b"],
        help=(
            "Resume from this phase, reusing the existing /tmp/byobu-release-* dir. "
            "Phases: 3 4 5 5b(=6b) 6c 6e 6 6d 7 8 9"
        ),
    )
    parser.add_argument(
        "--no-verify-orig", action="store_true",
        help="Skip checking that each .orig.tar.gz equals `git archive HEAD` "
             "before signing (only if you understand why it differs)",
    )
    parser.add_argument(
        "--interactive", "-i",
        action="store_true",
        default=False,
        help="Prompt for confirmation at each step (default: auto-proceed)",
    )
    args = parser.parse_args()
    mode = args.mode
    start_from = args.start_from

    global _interactive
    _interactive = args.interactive

    if mode == "test-pr":
        if not args.pr_ref:
            die("test-pr requires a PR number or branch: ./release.py test-pr <PR#|branch>")
        test_pr(args.pr_ref)
        return

    if mode == "open-dev":
        open_dev()
        return

    if mode == "salsa-ci":
        prepare_debian()
        try:
            run_salsa_ci()
        finally:
            cleanup_debian()
        return

    banner(f"byobu/trustmux release pipeline — {mode.upper()}"
           + (f"  [resuming from phase {start_from}]" if start_from else ""))

    identity = load_identity()
    check_tools(mode)
    check_uv_lock_fresh()
    check_homebrew_resources_fresh()
    check_rpm_spec_fresh()
    check_salsa_sync(mode)
    prewarm_gpg(identity)
    tap_trustmux = find_tap("trustmux", mode) if should_run("6d", start_from) else None
    tap_byobu    = find_tap("byobu",    mode) if should_run("6d", start_from) else None
    v = determine_versions(mode, resume=(start_from is not None))

    if should_run("3", start_from):
        push_pypi_tag(v, mode)

    # ── phases 4 / 5 / 5b (RC) or 5b / 6c (final): run in parallel ────
    #
    # All builds are independent: each mounts /src read-only and writes to a
    # different output directory.  Running them concurrently saves ~5 minutes
    # on a typical RC run.  The smoke test only runs for RC — the final is cut
    # from the same commit that passed the RC smoke test, so re-running it
    # would test identical bytes a second time.
    parallel = []
    if mode == "rc" and should_run("4", start_from):
        parallel.append(("smoke test",    run_smoke_test))
        parallel.append(("pip install",   lambda: run_pip_smoke_test(v)))
        parallel.append(("brew install",  lambda: run_homebrew_smoke_test(v)))
        parallel.append(("local deb",     lambda: build_local_debs(v, identity)))
        parallel.append(("Fedora RPM",    lambda: build_fedora_rpm(v)))
        parallel.append(("Homebrew byobu", lambda: run_homebrew_byobu_smoke_test(v)))
        parallel.append(("Nix build",     lambda: build_nix_package(v)))
        parallel.append(("PWA e2e",       run_pwa_e2e_test))
        parallel.append(("PWA Android",   run_pwa_android_test))
        parallel.append(("Salsa CI",      run_salsa_ci))
    if mode == "rc" and should_run("5", start_from):
        parallel.append(("PPA builds", lambda: build_ppa_packages(v, identity)))
    # RC no longer builds/uploads a Debian source package (dropped 2026-07-08 — the local
    # Ubuntu deb build covers local smoke-testing; whether the mentors.debian.net/Salsa
    # sponsorship path is still needed is under review). Final still builds "unstable" for
    # the real Debian archive upload.
    if mode == "final" and should_run("5b", start_from):
        parallel.append(("Debian source", lambda: build_debian_source(v, identity, "unstable")))
    if mode == "final" and should_run("6c", start_from):
        parallel.append(("Ubuntu dev", lambda: build_ubuntu_dev(v, identity)))
    if mode == "final" and should_run("6e", start_from):
        parallel.append(("Fedora RPM", lambda: build_fedora_rpm(v)))

    prepare_debian()
    try:
        run_phases_parallel(parallel, log_dir=v["outdir"] / "logs")

        if should_run("6", start_from):
            create_github_release(v, mode)

        if mode == "final":
            if should_run("6d", start_from):
                update_homebrew(v, tap_trustmux)
                update_homebrew_byobu(v, tap_byobu)

        if should_run("7", start_from):
            sign_and_upload(v, identity, mode, verify_orig=not args.no_verify_orig)

        if mode == "final" and should_run("8", start_from):
            update_website_screenshots(v)

        if mode == "final" and should_run("9", start_from):
            push_salsa(v, identity)

        if mode == "final":
            # A final release pins the just-shipped version as immutable on
            # PyPI (and everywhere else): any further commit to master is now
            # homeless unless something bumps configure.ac first. Forgetting
            # this step is exactly what happened after 7.20 shipped: ten real
            # commits (font bundling, a scroll-mode fix, a tornado security
            # bump, the wordmark fix, GH #164's own rpm spec fix) landed on
            # master still labeled "7.20", because nobody ran open-dev right
            # after that release. Nothing caught it until the *next* final
            # attempt, when determine_versions() found PyPI's immutable 7.20
            # didn't match current HEAD — by which point it was a manual
            # recovery (bump to 7.21, re-run final) instead of a routine
            # pipeline step. Closing the loop here means the next cycle
            # always has a home from the moment this one's process exits.
            section("Phase 10: Open next development cycle")
            if confirm(
                f"Final release {v['base_ver']} is complete. Run open-dev now "
                f"to bump configure.ac/trustmux to the next version and open "
                f"a fresh ChangeLog heading, so post-release commits don't "
                f"accumulate under the {v['base_ver']} label again?",
                skippable=True,
            ):
                open_dev()

        print_summary(v, mode)
    finally:
        cleanup_debian()


if __name__ == "__main__":
    main()
