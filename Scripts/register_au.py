#!/usr/bin/env python3
"""Local verification helper for the standalone AUv2 component (user-run).

Default component: zig-out/au/MiniChimera.component, as built by
Scripts/build_au.py.

What this script does, in order:

  1. verifies the component bundle structure and its Info.plist against
     the single rule set owned by Scripts/build_au.py (imported from
     there, never duplicated here);
  2. verifies the ad-hoc signature with `codesign --verify --strict`;
  3. prints manual installation instructions for the user Audio Plug-Ins
     folder — the script itself copies nothing anywhere;
  4. with --validate, additionally runs `auval -v <type> <subtype>
      <manufacturer>` from the canonical constants owned by
      Scripts/build_au.py (currently `auval -v aumu nrpn vbum`).
     auval validates the *installed* component through the macOS
     component registry, so install the component first (see the
     printed instructions); the zig-out bundle is not scanned by auval.

What this script never does: no installation or copying, no sudo, no
Launch Services `lsregister`, no `pluginkit`, no killing of processes,
no outward actions, no changes to anything outside reading local files
and running the two read-only checks above (auval instantiates the
component, but registers or changes nothing).  All subprocesses run
with list argv (never shell=True) and bounded timeouts.

Usage:
    python3 Scripts/register_au.py [--validate]

Exit codes: 0 success, 1 a verification failed, 2 usage error.
Standard library only; no third-party dependencies.
"""

import argparse
import os
import plistlib
import shlex
import shutil
import subprocess
import sys
from pathlib import Path
from xml.parsers.expat import ExpatError

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
try:
    import build_au
except ImportError as exc:  # pragma: no cover - clear diagnostic path
    print(f"register_au: cannot import Scripts/build_au.py (the owner of the "
          f"component model): {exc}", file=sys.stderr)
    sys.exit(1)

COMPONENT_BUNDLE = build_au.COMPONENT_BUNDLE
AUVAL_TIMEOUT_S = 180
CODESIGN_TIMEOUT_S = 120


def fail(message):
    print(f"register_au: {message}", file=sys.stderr)
    sys.exit(1)


def usage_error(message):
    print(__doc__.strip(), file=sys.stderr)
    print(f"\nregister_au: {message}", file=sys.stderr)
    sys.exit(2)


def run_check(command, timeout):
    """Run one read-only verification command; return (ok, combined output)."""
    printable = " ".join(shlex.quote(str(part)) for part in command)
    print(f"+ {printable}", flush=True)
    try:
        proc = subprocess.run(
            [str(part) for part in command], cwd=str(build_au.REPO_ROOT),
            text=True, capture_output=True, timeout=timeout, check=False,
        )
    except subprocess.TimeoutExpired:
        return False, f"timed out after {timeout:g}s"
    output = proc.stdout + proc.stderr
    return proc.returncode == 0, output


def verify_bundle_structure(component):
    """Structural verification against the model owned by build_au.py."""
    if not component.is_dir():
        fail(f"component bundle not found: {component} "
             f"(build it with Scripts/build_au.py)")
    if component.suffix != ".component":
        fail(f"expected a .component bundle, got {component}")

    contents = component / "Contents"
    info_plist = contents / "Info.plist"
    if not info_plist.is_file():
        fail(f"missing {info_plist}")
    with open(info_plist, "rb") as handle:
        try:
            plist = plistlib.load(handle)
        except (OSError, ValueError, ExpatError) as exc:
            fail(f"{info_plist} is not a valid plist: {exc}")
    if plist != build_au.component_info_plist():
        fail(f"{info_plist} differs from the canonical MiniChimera component")
    errors = build_au.validate_component_info_plist(plist)
    if errors:
        fail(f"{info_plist} failed validation:\n  - " + "\n  - ".join(errors))
    print(f"ok {info_plist} matches the component model")

    pkg_info = contents / "PkgInfo"
    if not pkg_info.is_file():
        fail(f"missing {pkg_info}")
    with open(pkg_info, "rb") as handle:
        errors = build_au.validate_pkginfo(handle.read())
    if errors:
        fail(f"{pkg_info} failed validation: " + "; ".join(errors))
    print(f"ok {pkg_info}")

    executable = contents / "MacOS" / build_au.EXECUTABLE_NAME
    if not executable.is_file():
        fail(f"missing bundle executable {executable}")
    mode = os.stat(executable).st_mode
    if not mode & 0o111:
        fail(f"bundle executable is not executable: {executable} "
             f"(mode {mode:04o})")
    print(f"ok {executable} (mode {mode:04o})")

    resources = contents / "Resources"
    if not resources.is_dir():
        fail(f"missing {resources}")
    print(f"ok bundle structure verified at {component}")


def print_install_instructions(component):
    """Manual, user-run installation; this script copies nothing."""
    print()
    print("Installation (manual, run by you; this script copies nothing):")
    print(f"  mkdir -p ~/Library/Audio/Plug-Ins/Components")
    print(f"  ditto '{component}' "
          f"'$HOME/Library/Audio/Plug-Ins/Components/{component.name}'")
    print()
    print("Audio Unit hosts scan the user and system Plug-Ins folders when "
          "they launch; restart your host afterwards.  To validate the "
          "installed component through the component registry, re-run this "
          "script with --validate (it runs `auval -v "
          f"{' '.join(build_au.auval_triple())}`).")


def main(argv):
    parser = argparse.ArgumentParser(
        description="Verify the local AUv2 component bundle; with --validate, "
                    "run auval against the installed component.")
    parser.add_argument(
        "--validate", action="store_true",
        help="additionally run 'auval -v " +
             " ".join(build_au.auval_triple()) +
             "' (validates the installed component; install it first)")
    args = parser.parse_args(argv[1:])

    verify_bundle_structure(COMPONENT_BUNDLE)

    ok, output = run_check(
        ["codesign", "--verify", "--strict", "--verbose=1", COMPONENT_BUNDLE],
        timeout=CODESIGN_TIMEOUT_S,
    )
    if not ok:
        fail(f"codesign verification failed for {COMPONENT_BUNDLE}:\n{output}")
    if output.strip():
        print(output, end="" if output.endswith("\n") else "\n")
    print(f"ok ad-hoc signature verified for {COMPONENT_BUNDLE}")

    print_install_instructions(COMPONENT_BUNDLE)

    if args.validate:
        auval = shutil.which("auval")
        if auval is None:
            fail("auval not found on PATH; it ships with macOS "
                 "(/usr/bin/auval) — check your environment")
        triple = build_au.auval_triple()
        ok, output = run_check(["auval", "-v", *triple], timeout=AUVAL_TIMEOUT_S)
        if output.strip():
            print(output, end="" if output.endswith("\n") else "\n")
        if not ok:
            fail("auval failed: the component must be installed first (see "
                 "the instructions above), and the installed copy must pass "
                 "validation")
        print(f"ok auval validated {' '.join(triple)}")

    print("\nregister_au: local verification complete. This script never "
          "registers, installs, or distributes anything.")
    sys.exit(0)


if __name__ == "__main__":
    main(sys.argv)
