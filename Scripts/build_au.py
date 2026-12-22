#!/usr/bin/env python3
"""Build and package the standalone AUv2 component bundle (no Xcode).

The only output this script creates is the script-owned generated bundle
zig-out/au/MiniChimera.component (everything under zig-out/ is ignored):

    MiniChimera.component/
      Contents/
        Info.plist           written by this tool (validated, canonical bytes)
        PkgInfo              written by this tool (validated, atomic)
        MacOS/MiniChimeraAU  the SwiftPM dynamic-library product MiniChimeraAU
        Resources/           (empty)

Steps (serial, standard tool invocations only; never xcodebuild or the
Xcode IDE):

  1. zig build -Doptimize=ReleaseSafe            (standalone GUI + engine)
  2. zig build plugin-ui -Doptimize=ReleaseSafe  (zig-out/lib/libChimeraUI.a)
  3. swift build -c release --product MiniChimeraAU
         --package-path SwiftPackages/MiniChimera
         --build-system native
         -Xcc -DCH_DOUBLE=1
         -Xlinker <absolute zig-out/lib/libChimeraUI.a>
         -Xlinker -framework -Xlinker OpenGL
     with MACOSX_DEPLOYMENT_TARGET=14.0 in the environment.  No
     -parse-as-library, no -application-extension, no _NSExtensionMain:
     the component is a plain dynamic library, not an app extension.

The SwiftPM *dynamic-library* product named MiniChimeraAU is copied to
Contents/MacOS/MiniChimeraAU. (The OpenGL framework flag is a deliberate
safeguard: libChimeraUI.a
resolves its GL entry points at runtime through the com.apple.opengl
CF bundle, but linking the framework explicitly keeps the OpenGL
framework present in the component's load graph for hosts.)

Structural data (Info.plist, PkgInfo) is written only by this tool: the
complete object is validated against the invariants in
validate_component_info_plist(), written as canonical
plistlib.dumps(..., sort_keys=True) bytes, placed atomically, re-read
and re-validated.  --selftest proves the valid canonical model, many
invalid-model refusals and the atomic write/reread cycle without
building anything and without touching anything outside a temporary
directory.

Signing is ad-hoc ("codesign --sign -"), inner executable first, then
the bundle, then "codesign --verify --strict".  That is a local
development signature only: it does NOT make the component distributable,
and building does NOT register the component with the system.  Run
Scripts/register_au.py yourself when you want local verification and
validation instructions.

Usage:
    python3 Scripts/build_au.py [--skip-build]
    python3 Scripts/build_au.py --selftest

Exit codes: 0 success, 1 a step failed, 2 usage error.
Standard library only; no third-party dependencies.
"""

import argparse
import copy
import os
import platform
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SWIFT_PACKAGE_DIR = REPO_ROOT / "SwiftPackages" / "MiniChimera"   # SwiftPM package root (Package.swift, Sources/, Tests/)
AU_OUT_DIR = REPO_ROOT / "zig-out" / "au"
COMPONENT_BUNDLE = AU_OUT_DIR / "MiniChimera.component"
PLUGIN_UI_LIB = REPO_ROOT / "zig-out" / "lib" / "libChimeraUI.a"
EXPORT_MANIFEST = AU_OUT_DIR / "au_exports.txt"
DYLIB_NAME = "libMiniChimeraAU.dylib"

DEPLOYMENT_TARGET = "14.0"
SWIFT_TRIPLE = f"{platform.machine().lower()}-apple-macos{DEPLOYMENT_TARGET}"

# Canonical component model: the single rule set for the bundle's
# structural data.  register_au.py imports these constants and the
# validators below rather than keeping a second copy.
COMPONENT_BUNDLE_NAME = "MiniChimera.component"
BUNDLE_ID = "umajho.vibumajho.mini-chimera.audio-unit"  # the exact canonical bundle ID
BUNDLE_DISPLAY_NAME = "Mini Chimera"
EXECUTABLE_NAME = "MiniChimeraAU"               # Contents/MacOS/MiniChimeraAU
PACKAGE_TYPE = "BNDL"                           # component bundle, not APPL/XPC!
COMPONENT_TYPE = "aumu"
COMPONENT_SUBTYPE = "nrpn"
MANUFACTURER = "vbum"                           # ASCII 4-char code (auval triple); not the display vendor
COMPONENT_VENDOR_NAME = "Vibumaĵo"              # visible vendor display name, UTF-8
COMPONENT_DISPLAY_NAME = "Vibumaĵo: Mini Chimera"  # "<vendor display name>: <name>"
COMPONENT_DESCRIPTION = "NRPN-driven speech synthesizer"
COMPONENT_TAGS = ["Synthesizer", "MIDI", "Vocal"]
COMPONENT_VERSION = 65536                       # 1.0.0 packed: (1<<16)|(0<<8)|0
FACTORY_FUNCTION = "MiniChimeraComponentFactory"
SHORT_VERSION = "1.0.0"
BUNDLE_VERSION = "1"                            # "1.0.0 build1" -> short 1.0.0, build 1
MIN_MACOS = "14.0"
INFO_DICTIONARY_VERSION = "6.0"

BUILD_TIMEOUT_S = 1800
SIGN_TIMEOUT_S = 120


def auval_triple():
    """The canonical auval validation triple: '<type> <subtype> <manufacturer>'."""
    return (COMPONENT_TYPE, COMPONENT_SUBTYPE, MANUFACTURER)

CODE_RE = re.compile(r"^[\x21-\x7e]{4}$")           # 4 printable ASCII
BUNDLE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.\-]*$")
EXECUTABLE_RE = re.compile(r"^[A-Za-z0-9_]+$")
IDENTIFIER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")
BUILD_NUMBER_RE = re.compile(r"^\d+$")
SYSTEM_VERSION_RE = re.compile(r"^\d+\.\d+$")

KNOWN_TAGS = {"Synthesizer", "MIDI", "Vocal"}
REQUIRED_TOP_KEYS = {
    "AudioComponents",
    "CFBundleDevelopmentRegion",
    "CFBundleExecutable",
    "CFBundleIdentifier",
    "CFBundleInfoDictionaryVersion",
    "CFBundleName",
    "CFBundlePackageType",
    "CFBundleShortVersionString",
    "CFBundleVersion",
    "LSMinimumSystemVersion",
}
REQUIRED_COMPONENT_KEYS = {
    "description",
    "factoryFunction",
    "manufacturer",
    "name",
    "sandboxSafe",
    "subtype",
    "tags",
    "type",
    "version",
}
# AUv3 container remnants must never appear on the standalone AUv2 component.
FORBIDDEN_TOP_KEYS = {"NSExtension", "AudioComponentBundle"}


class BuildError(Exception):
    """A build, packaging or signing step failed."""


class StructuralDataError(Exception):
    """Structural data was malformed, or did not survive a write/reread."""


# ---------------------------------------------------------------------------
# Canonical model and validation
# ---------------------------------------------------------------------------


def component_info_plist():
    """The complete canonical Info.plist object for the component bundle."""
    return {
        "AudioComponents": [
            {
                "description": COMPONENT_DESCRIPTION,
                "factoryFunction": FACTORY_FUNCTION,
                "manufacturer": MANUFACTURER,
                "name": COMPONENT_DISPLAY_NAME,
                "sandboxSafe": True,
                "subtype": COMPONENT_SUBTYPE,
                "tags": list(COMPONENT_TAGS),
                "type": COMPONENT_TYPE,
                "version": COMPONENT_VERSION,
            }
        ],
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": EXECUTABLE_NAME,
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleInfoDictionaryVersion": INFO_DICTIONARY_VERSION,
        "CFBundleName": BUNDLE_DISPLAY_NAME,
        "CFBundlePackageType": PACKAGE_TYPE,
        "CFBundleShortVersionString": SHORT_VERSION,
        "CFBundleVersion": BUNDLE_VERSION,
        "LSMinimumSystemVersion": MIN_MACOS,
    }


def _is_four_char_code(value):
    return isinstance(value, str) and CODE_RE.match(value) is not None


def validate_component_info_plist(plist):
    """Return a list of invariant violations; empty means valid."""
    errors = []

    def err(message):
        errors.append(message)

    if not isinstance(plist, dict):
        err("top level must be a dictionary")
        return errors

    for key in REQUIRED_TOP_KEYS:
        if key not in plist:
            err(f"missing top-level key {key!r}")
    for key in FORBIDDEN_TOP_KEYS:
        if key in plist:
            err(f"forbidden top-level key {key!r} (AUv3 container remnant)")
    if errors:
        return errors

    package_type = plist["CFBundlePackageType"]
    if not _is_four_char_code(package_type):
        err(f"CFBundlePackageType must be a 4-character code, got {package_type!r}")
    elif package_type != PACKAGE_TYPE:
        err(f"CFBundlePackageType must be {PACKAGE_TYPE!r} for a component bundle, "
            f"got {package_type!r}")

    bundle_id = plist["CFBundleIdentifier"]
    if not isinstance(bundle_id, str) or BUNDLE_ID_RE.match(bundle_id) is None:
        err(f"CFBundleIdentifier is not a valid bundle ID: {bundle_id!r}")
    elif bundle_id != BUNDLE_ID:
        err(f"CFBundleIdentifier must be the canonical {BUNDLE_ID!r}, "
            f"got {bundle_id!r}")

    executable = plist["CFBundleExecutable"]
    if not isinstance(executable, str) or EXECUTABLE_RE.match(executable) is None:
        err(f"CFBundleExecutable must be a plain name (letters, digits, "
            f"underscores), got {executable!r}")

    short_version = plist["CFBundleShortVersionString"]
    if not isinstance(short_version, str) or SEMVER_RE.match(short_version) is None:
        err(f"CFBundleShortVersionString must be 'x.y.z', got {short_version!r}")

    bundle_version = plist["CFBundleVersion"]
    if not isinstance(bundle_version, str) or BUILD_NUMBER_RE.match(bundle_version) is None:
        err(f"CFBundleVersion must be a build number, got {bundle_version!r}")

    if plist["CFBundleInfoDictionaryVersion"] != INFO_DICTIONARY_VERSION:
        err(f"CFBundleInfoDictionaryVersion must be {INFO_DICTIONARY_VERSION!r}")

    min_macos = plist["LSMinimumSystemVersion"]
    if not isinstance(min_macos, str) or SYSTEM_VERSION_RE.match(min_macos) is None:
        err(f"LSMinimumSystemVersion must be 'x.y', got {min_macos!r}")

    components = plist["AudioComponents"]
    if not isinstance(components, list) or len(components) != 1:
        err(f"AudioComponents must contain exactly one component, "
            f"got {components!r}")
        return errors

    component = components[0]
    if not isinstance(component, dict):
        err("AudioComponents[0] must be a dictionary")
        return errors
    for key in REQUIRED_COMPONENT_KEYS:
        if key not in component:
            err(f"AudioComponents[0] missing key {key!r}")
    if errors:
        return errors

    for key in ("type", "subtype", "manufacturer"):
        value = component[key]
        if not _is_four_char_code(value):
            err(f"AudioComponents[0][{key!r}] must be a 4-character code, got {value!r}")

    factory = component["factoryFunction"]
    if not isinstance(factory, str) or IDENTIFIER_RE.match(factory) is None:
        err(f"factoryFunction must be a valid C identifier, got {factory!r}")

    version = component["version"]
    if isinstance(version, bool) or not isinstance(version, int) or version <= 0:
        err(f"version must be a positive integer, got {version!r}")

    sandbox_safe = component["sandboxSafe"]
    if sandbox_safe is not True:
        err(f"sandboxSafe must be the boolean true, got {sandbox_safe!r}")

    tags = component["tags"]
    if not isinstance(tags, list) or not tags:
        err("tags must be a non-empty list")
    else:
        for tag in tags:
            if tag not in KNOWN_TAGS:
                err(f"unknown tag {tag!r} (known: {sorted(KNOWN_TAGS)})")

    name = component["name"]
    prefix = f"{COMPONENT_VENDOR_NAME}: "
    if not isinstance(name, str) or not name.startswith(prefix) or name == prefix:
        err(f"name must be '<vendor display name>: <name>' (prefix {prefix!r}), "
            f"got {name!r}")

    description = component["description"]
    if not isinstance(description, str) or not description:
        err("description must be a non-empty string")

    return errors


def validate_pkginfo(data):
    """Return a list of violations for the Contents/PkgInfo bytes."""
    expected = pkginfo_bytes(PACKAGE_TYPE)
    if data != expected:
        return [f"PkgInfo must be exactly {expected!r}, got {data!r}"]
    return []


def canonical_plist_bytes(plist):
    """Deterministic canonical bytes for the structural data."""
    return plistlib.dumps(plist, sort_keys=True)


def pkginfo_bytes(package_type):
    """Canonical Contents/PkgInfo bytes for a bundle package type."""
    return package_type.encode("ascii") + b"????"


# ---------------------------------------------------------------------------
# Atomic structural-data writing with mandatory reread
# ---------------------------------------------------------------------------


def atomic_write_bytes(path, data):
    """Write bytes atomically: temp file in the same directory, fsync, rename."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.")
    temp_path = Path(temp_name)
    try:
        os.fchmod(fd, 0o644)
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp_path, path)
    except BaseException:
        try:
            temp_path.unlink()
        except FileNotFoundError:
            pass
        raise


def read_and_check_plist(path, expected):
    """Reread a written Info.plist and require identical, valid content."""
    with open(path, "rb") as handle:
        reread = plistlib.load(handle)
    if reread != expected:
        raise StructuralDataError(
            f"{path}: re-read content differs from what was written")
    errors = validate_component_info_plist(reread)
    if errors:
        raise StructuralDataError(
            f"{path}: re-read failed validation: " + "; ".join(errors))


def write_plist_structural(path, expected):
    """Validate, write canonical bytes atomically, reread, revalidate."""
    errors = validate_component_info_plist(expected)
    if errors:
        raise StructuralDataError(
            f"refusing to write {path}: invalid model: " + "; ".join(errors))
    atomic_write_bytes(path, canonical_plist_bytes(expected))
    read_and_check_plist(path, expected)


def write_pkginfo_structural(path, package_type):
    """Validate, write the canonical PkgInfo bytes atomically, reread."""
    data = pkginfo_bytes(package_type)
    errors = validate_pkginfo(data)
    if errors:
        raise StructuralDataError(
            f"refusing to write {path}: " + "; ".join(errors))
    atomic_write_bytes(path, data)
    with open(path, "rb") as handle:
        reread = handle.read()
    if reread != data:
        raise StructuralDataError(
            f"{path}: re-read content differs from what was written")


# ---------------------------------------------------------------------------
# subprocess helpers (never shell=True)
# ---------------------------------------------------------------------------


def run_command(command, capture=False, timeout=None, env=None):
    """Run one command from the repo root with a list argv (no shell)."""
    printable = " ".join(shlex.quote(str(part)) for part in command)
    print(f"+ {printable}", flush=True)
    argv = [str(part) for part in command]
    if capture:
        proc = subprocess.run(
            argv, cwd=str(REPO_ROOT), text=True, capture_output=True,
            timeout=timeout, check=False, env=env,
        )
        if proc.stdout:
            print(proc.stdout, end="" if proc.stdout.endswith("\n") else "\n")
        if proc.stderr:
            print(proc.stderr, end="" if proc.stderr.endswith("\n") else "\n",
                  file=sys.stderr)
        if proc.returncode != 0:
            raise BuildError(
                f"command failed with exit status {proc.returncode}: {printable}")
        return proc
    subprocess.run(
        argv, cwd=str(REPO_ROOT), timeout=timeout, check=True, env=env,
    )
    return None


def build_environment():
    env = dict(os.environ)
    env["MACOSX_DEPLOYMENT_TARGET"] = DEPLOYMENT_TARGET
    if not env.get("SDKROOT"):
        proc = subprocess.run(["xcrun", "--show-sdk-path"], text=True,
                              capture_output=True, timeout=SIGN_TIMEOUT_S, check=False)
        if proc.returncode != 0 or not proc.stdout.strip():
            raise BuildError("xcrun --show-sdk-path failed: " + proc.stderr.strip())
        env["SDKROOT"] = proc.stdout.strip()
    return env


def export_manifest_bytes():
    """Only the component factory crosses the dylib's public symbol boundary."""
    if IDENTIFIER_RE.match(FACTORY_FUNCTION) is None:
        raise StructuralDataError(f"invalid factory identifier {FACTORY_FUNCTION!r}")
    return f"_{FACTORY_FUNCTION}\n".encode("ascii")


def write_export_manifest():
    data = export_manifest_bytes()
    atomic_write_bytes(EXPORT_MANIFEST, data)
    with open(EXPORT_MANIFEST, "rb") as handle:
        if handle.read() != data:
            raise StructuralDataError(f"{EXPORT_MANIFEST}: export manifest reread failed")


def build_all():
    """Run the three serial build steps.  Never xcodebuild, never registration."""
    env = build_environment()
    run_command(["zig", "build", "-Doptimize=ReleaseSafe", "-Dmin-macos14=true",
                 "--sysroot", env["SDKROOT"]],
                timeout=BUILD_TIMEOUT_S, env=env)
    run_command(["zig", "build", "plugin-ui", "-Doptimize=ReleaseSafe", "-Dmin-macos14=true",
                 "--sysroot", env["SDKROOT"]],
                timeout=BUILD_TIMEOUT_S, env=env)
    write_export_manifest()
    swift_command = [
        "swift", "build", "-c", "release", "--product", "MiniChimeraAU",
        "--package-path", str(SWIFT_PACKAGE_DIR),
        # Keep the package root and its .build directory in place: the
        # toolchain's default swiftbuild system hoists the manifest to a
        # workspace root (SwiftPackages/) and builds there instead.
        "--build-system", "native",
        "--triple", SWIFT_TRIPLE,
        # Native SwiftPM normalizes the version-suffixed triple to
        # macos12.0 (the package's implicit default); pin the real
        # deployment target on the compiler/linker invocations.
        "-Xswiftc", "-target", "-Xswiftc", SWIFT_TRIPLE,
        # The engine is built with CH_DOUBLE=1 (ch_real is double); the C
        # compiled inside the Swift package must agree.
        "-Xcc", "-DCH_DOUBLE=1",
        # The AU-host static library built by `zig build plugin-ui`.
        "-Xlinker", str(PLUGIN_UI_LIB.resolve()),
        # Hide raylib and all implementation symbols from other host components.
        "-Xlinker", "-exported_symbols_list", "-Xlinker", str(EXPORT_MANIFEST),
        # Framework links used by the custom UI and legacy MIDI packet transport.
        "-Xlinker", "-framework", "-Xlinker", "OpenGL",
        "-Xlinker", "-framework", "-Xlinker", "CoreMIDI",
    ]
    run_command(swift_command, timeout=BUILD_TIMEOUT_S, env=env)


def find_built_dylib():
    """Resolve exactly the current release product, never a debug/stale neighbor."""
    proc = run_command(["swift", "build", "-c", "release", "--show-bin-path",
                        "--package-path", str(SWIFT_PACKAGE_DIR),
                        "--build-system", "native",
                        "--triple", SWIFT_TRIPLE],
                       capture=True, timeout=SIGN_TIMEOUT_S, env=build_environment())
    release_dir = Path(proc.stdout.strip())
    dylib = release_dir / DYLIB_NAME
    if not dylib.is_file():
        raise BuildError(
            f"did not find the release product {dylib}; the SwiftPM package "
            f"must expose MiniChimeraAU as a dynamic-library product")
    return dylib.resolve()


# ---------------------------------------------------------------------------
# Bundle assembly, safe replacement, signing
# ---------------------------------------------------------------------------


def assemble_bundle(staging, dylib_source):
    """Assemble the complete component bundle inside the staging directory."""
    contents = staging / "Contents"
    macos = contents / "MacOS"
    resources = contents / "Resources"
    macos.mkdir(parents=True, exist_ok=True)
    resources.mkdir(parents=True, exist_ok=True)

    executable = macos / EXECUTABLE_NAME
    shutil.copyfile(dylib_source, executable)
    os.chmod(executable, 0o755)

    plist = component_info_plist()
    write_plist_structural(contents / "Info.plist", plist)
    write_pkginfo_structural(contents / "PkgInfo", PACKAGE_TYPE)


def sign_component(bundle):
    """Ad-hoc sign inner executable first, then the bundle.  Local only."""
    inner = bundle / "Contents" / "MacOS" / EXECUTABLE_NAME
    run_command(["codesign", "--force", "--sign", "-", str(inner)],
                capture=True, timeout=SIGN_TIMEOUT_S)
    run_command(["codesign", "--force", "--sign", "-", str(bundle)],
                capture=True, timeout=SIGN_TIMEOUT_S)


def verify_signature(bundle):
    run_command(["codesign", "--verify", "--strict", "--verbose=1", str(bundle)],
                capture=True, timeout=SIGN_TIMEOUT_S)


def safe_replace_component(staging, final):
    """Replace only the script-owned generated bundle, restore on failure."""
    # Hard guards: never remove or replace anything but our own output path.
    if final.parent != AU_OUT_DIR or final.name != COMPONENT_BUNDLE_NAME:
        raise BuildError(
            f"refusing to replace unexpected path {final} "
            f"(expected {AU_OUT_DIR / COMPONENT_BUNDLE_NAME})")
    backup = AU_OUT_DIR / f".{COMPONENT_BUNDLE_NAME}.replaced.{os.getpid()}"
    replaced = False
    if final.exists():
        if not (final / "Contents" / "Info.plist").is_file():
            raise BuildError(
                f"refusing to replace {final}: it has no Contents/Info.plist, "
                f"so it is not a previously generated component bundle")
        os.replace(final, backup)
        replaced = True
    try:
        os.replace(staging, final)
    except OSError:
        if replaced:
            os.replace(backup, final)
        raise
    if replaced:
        try:
            shutil.rmtree(backup)
        except OSError as exc:
            print(f"build_au: warning: the replaced bundle remains at "
                  f"{backup} and must be removed by hand: {exc}",
                  file=sys.stderr)


# ---------------------------------------------------------------------------
# Selftest: proves the model, the refusals and the write/reread cycle.
# No builds, no system changes; writes only inside a temporary directory.
# ---------------------------------------------------------------------------


def _selftest_invalid_cases():
    def set_top(key, value):
        return lambda plist: plist.__setitem__(key, value)

    def pop_top(key):
        return lambda plist: plist.pop(key)

    def set_comp(key, value):
        return lambda plist: plist["AudioComponents"][0].__setitem__(key, value)

    def append_tag(plist):
        plist["AudioComponents"][0]["tags"].append("Effect")

    def empty_components(plist):
        plist["AudioComponents"] = []

    def add_ns_extension(plist):
        plist["NSExtension"] = {
            "NSExtensionPointIdentifier": "com.apple.AudioUnit",
        }

    return [
        ("missing CFBundleExecutable", pop_top("CFBundleExecutable")),
        ("CFBundlePackageType 'BND' (not 4 characters)",
         set_top("CFBundlePackageType", "BND")),
        ("CFBundlePackageType 'APPL' (not a component bundle)",
         set_top("CFBundlePackageType", "APPL")),
        ("bundle ID that is not the canonical BUNDLE_ID",
         set_top("CFBundleIdentifier", "com.example.MiniChimera.AU")),
        ("executable name with a space",
         set_top("CFBundleExecutable", "Mini ChimeraAU")),
        ("subtype 'nrp' (not 4 characters)",
         set_comp("subtype", "nrp")),
        ("factoryFunction '1Factory' (not an identifier)",
         set_comp("factoryFunction", "1Factory")),
        ("component version as a string",
         set_comp("version", "65536")),
        ("component version zero", set_comp("version", 0)),
        ("sandboxSafe as a string", set_comp("sandboxSafe", "true")),
        ("sandboxSafe false", set_comp("sandboxSafe", False)),
        ("unknown tag", append_tag),
        ("empty AudioComponents", empty_components),
        ("component name without the '<vendor display name>: ' prefix",
         set_comp("name", "Mini Chimera")),
        ("component name with the wrong vendor prefix",
         set_comp("name", "MChm: Mini Chimera")),
        ("forbidden NSExtension key", add_ns_extension),
    ]


def run_selftest():
    checks = []

    def check(label, ok, detail=""):
        checks.append(ok)
        mark = "PASS" if ok else "FAIL"
        print(f"{mark} {label}" + (f" -- {detail}" if detail and not ok else ""))

    plist = component_info_plist()

    errors = validate_component_info_plist(plist)
    check("canonical model validates", errors == [], "; ".join(errors))

    canonical = {
        "AudioComponents[0].type": (plist["AudioComponents"][0]["type"], COMPONENT_TYPE),
        "AudioComponents[0].subtype": (plist["AudioComponents"][0]["subtype"], COMPONENT_SUBTYPE),
        "AudioComponents[0].manufacturer": (plist["AudioComponents"][0]["manufacturer"], MANUFACTURER),
        "AudioComponents[0].name": (plist["AudioComponents"][0]["name"], COMPONENT_DISPLAY_NAME),
        "AudioComponents[0].description": (plist["AudioComponents"][0]["description"], COMPONENT_DESCRIPTION),
        "AudioComponents[0].tags": (plist["AudioComponents"][0]["tags"], COMPONENT_TAGS),
        "AudioComponents[0].version": (plist["AudioComponents"][0]["version"], COMPONENT_VERSION),
        "AudioComponents[0].factoryFunction": (plist["AudioComponents"][0]["factoryFunction"], FACTORY_FUNCTION),
        "AudioComponents[0].sandboxSafe": (plist["AudioComponents"][0]["sandboxSafe"], True),
        "CFBundleIdentifier": (plist["CFBundleIdentifier"], BUNDLE_ID),
        "CFBundleExecutable": (plist["CFBundleExecutable"], EXECUTABLE_NAME),
        "CFBundlePackageType": (plist["CFBundlePackageType"], PACKAGE_TYPE),
        "CFBundleShortVersionString": (plist["CFBundleShortVersionString"], SHORT_VERSION),
        "CFBundleVersion": (plist["CFBundleVersion"], BUNDLE_VERSION),
        "LSMinimumSystemVersion": (plist["LSMinimumSystemVersion"], MIN_MACOS),
    }
    for label, (actual, expected) in canonical.items():
        check(f"canonical constant {label}", actual == expected,
              f"expected {expected!r}, got {actual!r}")

    check("COMPONENT_VENDOR_NAME is the canonical vendor display name",
          COMPONENT_VENDOR_NAME == "Vibumaĵo")
    check("manufacturer is a 4-character ASCII code distinct from the display vendor",
          len(MANUFACTURER) == 4 and CODE_RE.match(MANUFACTURER) is not None
          and MANUFACTURER.isascii())
    check("component name is '<vendor display name>: <name>'",
          plist["AudioComponents"][0]["name"]
          == f"{COMPONENT_VENDOR_NAME}: {BUNDLE_DISPLAY_NAME}")
    check("auval triple is 'aumu nrpn vbum'",
          (COMPONENT_TYPE, COMPONENT_SUBTYPE, MANUFACTURER) == ("aumu", "nrpn", "vbum"))

    first = canonical_plist_bytes(plist)
    second = canonical_plist_bytes(component_info_plist())
    check("canonical bytes are deterministic", first == second)
    check("export manifest contains only the component factory",
          export_manifest_bytes() == b"_MiniChimeraComponentFactory\n")

    for label, mutate in _selftest_invalid_cases():
        broken = copy.deepcopy(plist)
        mutate(broken)
        errors = validate_component_info_plist(broken)
        check(f"refuses: {label}", errors != [])

    temp_dir = Path(tempfile.mkdtemp(prefix="minichimera-au-selftest-"))
    try:
        info_plist = temp_dir / "Info.plist"
        write_plist_structural(info_plist, plist)
        with open(info_plist, "rb") as handle:
            check("Info.plist atomic write + reread round-trip",
                  plistlib.load(handle) == plist)

        pkg_info = temp_dir / "PkgInfo"
        write_pkginfo_structural(pkg_info, PACKAGE_TYPE)
        with open(pkg_info, "rb") as handle:
            check("PkgInfo atomic write + reread round-trip",
                  handle.read() == pkginfo_bytes(PACKAGE_TYPE))

        tampered = copy.deepcopy(plist)
        tampered["CFBundleIdentifier"] = "com.example.Tampered"
        atomic_write_bytes(info_plist, canonical_plist_bytes(tampered))
        try:
            read_and_check_plist(info_plist, plist)
            check("reread detects tampered content", False, "no error raised")
        except StructuralDataError:
            check("reread detects tampered content", True)
    finally:
        shutil.rmtree(temp_dir)

    passed = sum(1 for ok in checks if ok)
    total = len(checks)
    print(f"\n{passed}/{total} selftest checks passed")
    return 0 if passed == total else 1


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def usage_error(message):
    print(__doc__.strip(), file=sys.stderr)
    print(f"\nbuild_au: {message}", file=sys.stderr)
    sys.exit(2)


def fail(message):
    print(f"build_au: {message}", file=sys.stderr)
    sys.exit(1)


def main(argv):
    parser = argparse.ArgumentParser(
        description="Build and package the standalone AUv2 component bundle.")
    parser.add_argument(
        "--skip-build", action="store_true",
        help="skip the zig/swift build steps and repackage the existing "
             "dynamic-library product")
    parser.add_argument(
        "--selftest", action="store_true",
        help="prove the structural-data model, refusals and atomic write/"
             "reread without building anything")
    args = parser.parse_args(argv[1:])

    if args.selftest:
        sys.exit(run_selftest())

    AU_OUT_DIR.mkdir(parents=True, exist_ok=True)
    staging = AU_OUT_DIR / f".{COMPONENT_BUNDLE_NAME}.staging.{os.getpid()}"
    try:
        if not args.skip_build:
            build_all()
        dylib = find_built_dylib()
        if staging.exists():
            shutil.rmtree(staging)
        staging.mkdir(parents=True)
        try:
            assemble_bundle(staging, dylib)
            sign_component(staging)
            verify_signature(staging)
            safe_replace_component(staging, COMPONENT_BUNDLE)
        finally:
            if staging.exists():
                shutil.rmtree(staging)
    except (BuildError, StructuralDataError) as exc:
        fail(str(exc))
    except subprocess.TimeoutExpired as exc:
        fail(f"command timed out after {exc.timeout:g}s: {exc.cmd}")
    except subprocess.CalledProcessError as exc:
        fail(f"command failed with exit status {exc.returncode}: "
             f"{' '.join(shlex.quote(part) for part in exc.cmd)}")

    print()
    print(f"component: {COMPONENT_BUNDLE}")
    print(f"component triple: {COMPONENT_TYPE} {COMPONENT_SUBTYPE} {MANUFACTURER}")
    print("ad-hoc signed for local use only; the component is NOT registered "
          "with the system (see Scripts/register_au.py).")


if __name__ == "__main__":
    main(sys.argv)
