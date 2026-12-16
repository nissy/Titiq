"""Inspect the packaging-only ZIP with macOS tools. Neither Mach-O is run."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import stat
import subprocess
import tempfile
from zipfile import ZipFile

CONTAINER = "TitiqSwiftCandidateIPC"
HELPER = "TitiqSwiftCandidateIPCConverter"
NO_START = (
    "_xpc_main", "_xpc_connection_create", "_xpc_connection_activate",
    "_xpc_connection_resume", "_xpc_connection_send_message",
    "bootstrap_look_up", "launch_activate_socket",
    "TISRegisterInputSource", "TISEnableInputSource", "OBJC_CLASS_$_IMKServer",
    "MozcImkInputController", "RendererReceiver", "SessionHandler",
    "MakeProductPort", "OpenPreparedEdit", "LocalHarnessProof", "SecCodeCheckValidity",
)


def demand(condition, message):
    if not condition:
        raise ValueError(message)


def inspect_macho(archive, name, directory, expect_swift, release_inspector=False):
    payload = archive.read(name)
    path = directory / ("container-mach" if expect_swift else "helper-mach")
    with path.open("xb") as f:
        f.write(payload)
    path.chmod(stat.S_IRUSR)
    symbols = subprocess.check_output(
        ["/usr/bin/nm", "-m", str(path)], text=True, timeout=10)
    loads = subprocess.check_output(
        ["/usr/bin/otool", "-l", str(path)], text=True, timeout=10)
    if release_inspector:
        demand(expect_swift, "release inspection is outer-only")
        demand(all(token in symbols for token in (
            "InspectClosedCandidateRelease", "SecCodeCopySelf", "SecCodeCheckValidity",
            "SecStaticCodeCheckValidity", "SecCodeCopySigningInformation",
        )), "missing linked read-only release inspection")
    bad = [token for token in NO_START if token in symbols and
           not (release_inspector and token == "SecCodeCheckValidity")]
    demand(not bad, f"{name}: unexpected linked symbols {bad}")
    if not expect_swift:
        demand(not any(token in symbols for token in ("_xpc_", "NSXPC", "SecCode", "Engine")),
               "closed helper links runtime service code")
        demand(not any(token in loads for token in ("__mod_init_func", "__init_offsets", "LC_ROUTINES")),
               "closed helper links an automatic initializer")
        dylibs = subprocess.check_output(
            ["/usr/bin/otool", "-L", str(path)], text=True, timeout=10)
        runtime = {line.strip().split(" ", 1)[0] for line in dylibs.splitlines()[1:] if line.strip()}
        allowed = {"/usr/lib/libSystem.B.dylib", "/usr/lib/libc++.1.dylib", "/usr/lib/libobjc.A.dylib"}
        demand("/usr/lib/libSystem.B.dylib" in runtime and runtime <= allowed,
               f"unexpected helper runtime dependencies {sorted(runtime - allowed)}")
    demand(" _main" in symbols and "LC_MAIN" in loads, f"{name}: missing main")
    demand(("OBJC_CLASS_$_TQSwiftInputController" in symbols) == expect_swift,
           f"{name}: wrong controller linkage")
    demand(("TQLifecycleTrial" in symbols) == expect_swift,
           f"{name}: wrong Swift linkage")
    return {
        "binary_sha256": hashlib.sha256(payload).hexdigest(),
        "swift_controller_linked": expect_swift,
        **({"release_inspector_linked": True} if release_inspector else {}),
        "has_macho_code_signature_command": "LC_CODE_SIGNATURE" in loads,
    }


def inspect(path, prefix, release_inspector=False):
    app = f"{CONTAINER}.app/Contents"
    xpc = f"{app}/XPCServices/{HELPER}.xpc/Contents"
    container_id = prefix + ".SwiftCandidateIPC"
    with ZipFile(path) as archive, tempfile.TemporaryDirectory(
            prefix="titiq-closed-xpc-inspect-") as directory:
        entries = archive.infolist()
        names = set(archive.namelist())
        demand(len(entries) == len(names) and len(entries) <= 200, "unexpected ZIP entries")
        demand(sum(item.file_size for item in entries) <= 64 * 1024 * 1024, "ZIP payload too large")
        payloads = {
            f"{app}/Info.plist", f"{app}/MacOS/{CONTAINER}", f"{app}/PkgInfo",
            f"{xpc}/Info.plist", f"{xpc}/MacOS/{HELPER}", f"{xpc}/PkgInfo",
        }
        for item in entries:
            file = PurePosixPath(item.filename)
            demand(not file.is_absolute() and ".." not in file.parts and
                   not stat.S_ISLNK(item.external_attr >> 16), "unexpected ZIP member type")
            demand(file.parts and file.parts[0] == f"{CONTAINER}.app", "unexpected bundle root")
            if not item.is_dir():
                demand(item.filename in payloads, f"unexpected resource {item.filename}")
        plist = plistlib.loads(archive.read(f"{app}/Info.plist"))
        helper = plistlib.loads(archive.read(f"{xpc}/Info.plist"))
        for role, exe, identifier, kind in (
            (plist, CONTAINER, container_id, "APPL"),
            (helper, HELPER, container_id + ".Converter", "XPC!"),
        ):
            demand(role.get("CFBundleIdentifier") == identifier, f"{exe}: wrong role ID")
            demand(role.get("CFBundleExecutable") == exe, f"{exe}: wrong executable")
            demand(role.get("CFBundlePackageType") == kind, f"{exe}: wrong package type")
            demand(not any(key.startswith(("InputMethod", "TIS")) or key == "ComponentInputModeDict"
                           for key in role), f"{exe}: input-source registration declarations")
        demand(plist.get("LSBackgroundOnly") is True and "XPCService" not in plist,
               "container is not the closed background app")
        demand(helper.get("XPCService") == {"ServiceType": "Application"},
               "unexpected XPC service declaration")
        owner_link = inspect_macho(archive, f"{app}/MacOS/{CONTAINER}", Path(directory), True,
                                   release_inspector)
        helper_link = inspect_macho(archive, f"{xpc}/MacOS/{HELPER}", Path(directory), False)
    with path.open("rb") as f:
        bundle_sha = hashlib.file_digest(f, "sha256").hexdigest()
    return {
        "scope": "packaging and link inspection, not launch or peer admission",
        "bundle_sha256": bundle_sha,
        "container": {"id": container_id, **owner_link},
        "helper": {"id": container_id + ".Converter", **helper_link},
        "inspector_executed_candidate": False,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--product-id-prefix", required=True,
                        help="MACOS_BUNDLE_ID_PREFIX from this build")
    parser.add_argument("--expect-release-inspector", action="store_true",
                        help="check linkage only; do not run or authenticate either executable")
    args = parser.parse_args()
    demand(os.uname().sysname == "Darwin", "macOS Mach-O inspection is required")
    print(json.dumps(inspect(args.archive, args.product_id_prefix,
                             args.expect_release_inspector), indent=2))


if __name__ == "__main__":
    main()
