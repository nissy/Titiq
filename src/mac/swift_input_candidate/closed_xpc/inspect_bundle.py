"""Inspect the packaging-only ZIP with macOS tools. Neither Mach-O is run."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import struct
import subprocess
import tempfile
from zipfile import ZipFile

CONTAINER = "TitiqSwiftCandidateIPC"
HELPER = "TitiqSwiftCandidateIPCConverter"
APP_MACH = f"{CONTAINER}.app/Contents/MacOS/{CONTAINER}"
HELPER_MACH = f"{CONTAINER}.app/Contents/XPCServices/{HELPER}.xpc/Contents/MacOS/{HELPER}"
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


SECURITY_IMPORTS = {
    "_SecCodeCopySelf", "_SecCodeCheckValidity", "_SecStaticCodeCheckValidity",
    "_SecCodeCopySigningInformation", "_SecStaticCodeCreateWithPath", "_SecRequirementCreateWithString",
}
NO_INSPECTION_IMPORT = {
    "_socket", "_socketpair", "_connect", "_accept", "_bind", "_listen", "_getpeername",
    "_getsockopt", "_bootstrap_check_in", "_bootstrap_look_up", "_NSApplicationMain",
    "_CFRunLoopRun", "_dispatch_main", "_OBJC_CLASS_$_IMKServer", "_SecCodeCopyGuestWithAttributes",
}
NO_INSPECTION_ARCHIVE = {
    "libipc.a", "libclient.a", "libswift_input_candidate_os_admission.a",
    "libswift_input_candidate_product_port.a",
    "libswift_input_candidate_prepared_session_eval.a", "libsession_handler.a", "libengine.a",
}
SECURITY_DYLIB = "/System/Library/Frameworks/Security.framework/Versions/A/Security"
CORE_FOUNDATION_DYLIB = "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"


def dynlibs(path):
    text = subprocess.check_output(["/usr/bin/otool", "-L", str(path)], text=True, timeout=10)
    return {line.strip().split(" ", 1)[0] for line in text.splitlines()[1:] if line.strip()}


def initializers(payload, path):
    # Inspect thin native Mach-O only. Fail closed rather than interpreting a
    # chained pointer format, a foreign format, or an unresolved init slot.
    demand(len(payload) >= 32, "short Mach-O")
    magic, cpu, _, role, count, size, _, _ = struct.unpack_from("<8I", payload)
    arch = {0x0100000C: "arm64", 0x01000007: "x86_64"}.get(cpu)
    demand(magic == 0xFEEDFACF and role == 2 and arch and
           0 < count <= size // 8 and 32 + size <= len(payload), "unknown Mach-O initializer layout")
    pos, text, offsets = 32, None, []
    for _ in range(count):
        demand(pos + 8 <= 32 + size, "missing load command")
        command, length = struct.unpack_from("<II", payload, pos)
        demand(8 <= length <= 32 + size - pos, "bad Mach-O load command")
        demand(command not in (0x11, 0x1A), "LC_ROUTINES initializer present")
        if command == 0x19:  # LC_SEGMENT_64
            demand(length >= 72, "short segment")
            segment, address, _, _, _, _, _, sections, _ = struct.unpack_from("<16s4Q4I", payload, pos + 8)
            if segment.rstrip(b"\0") == b"__TEXT":
                demand(text is None, "duplicate __TEXT segment")
                text = address
            demand(sections <= (length - 72) // 80, "out-of-bounds Mach-O sections")
            for i in range(sections):
                name, _, _, nbytes, offset, _, _, _, flags, *_ = struct.unpack_from(
                    "<16s16sQQ8I", payload, pos + 72 + 80 * i)
                name = name.rstrip(b"\0")
                kind = flags & 0xFF
                if not nbytes:
                    continue
                demand(kind not in (0x09, 0x0A, 0x15) and name not in
                       (b"__mod_init_func", b"__mod_term_func", b"__objc_nlclslist", b"__objc_nlcatlist"),
                       "pointer, terminator, TLS or Objective-C load initializer")
                if kind == 0x16 or name == b"__init_offsets":
                    demand(kind == 0x16 and name == b"__init_offsets" and
                           nbytes <= 1024 and nbytes % 4 == 0 and offset + nbytes <= len(payload),
                           "bad Mach-O initializer offsets")
                    offsets.extend(struct.unpack_from(f"<{nbytes // 4}I", payload, offset))
        pos += length
    demand(pos == 32 + size and text is not None, "incomplete Mach-O initializer inspection")
    if not offsets:
        return arch, []
    symbols = subprocess.check_output(["/usr/bin/nm", "-an", str(path)], text=True, timeout=10)
    targets = {text + offset: [] for offset in offsets}
    for row in symbols.splitlines():
        match = re.fullmatch(r"([0-9a-fA-F]+) ([Tt]) (.+)", row.strip())
        if match and (address := int(match[1], 16)) in targets:
            targets[address].append(match[3])
    demand(all(names for names in targets.values()), "unnamed automatic initializer")
    return arch, sorted(tuple(sorted(targets[text + offset])) for offset in offsets)


def link_inputs(output, name, payload, arch, required):
    # Check the actual native linker binary and its own materialized inputs,
    # never BUILD declarations or a console-only list.
    target = "swift_input_candidate_closed_xpc_" + name
    binary = output / (target + "_bin")
    params = binary.with_name(binary.name + "-0.params")
    objlist = output / (target + "-intermediates-darwin_" + arch) / (target + "-linker.objlist")
    for path, maximum in ((binary, 64 * 1024 * 1024), (params, 1024 * 1024), (objlist, 1024 * 1024)):
        demand(path.resolve(strict=True) == path and path.is_file() and
               0 < path.stat().st_size <= maximum, "missing actual bounded link input")
    demand(binary.read_bytes() == payload, "ZIP executable is not the observed linker output")
    execroot = next((p.parent for p in output.parents if p.name == "bazel-out"), None)
    demand(execroot is not None and execroot.parent.name == "execroot",
           "link inputs are not in a native Bazel execroot")

    def references_exactly(arguments, expected):
        exact_paths = {os.fsencode(expected), os.fsencode(expected.relative_to(execroot))}
        return bool(arguments) and all(argument in exact_paths for argument in arguments)

    args = params.read_bytes()
    files = objlist.read_bytes()
    lines = args.splitlines()
    linked = [line.split(b"=", 1)[1] for line in lines if line.startswith(b"LINKED_BINARY=")]
    outputs = [lines[i + 1] for i, line in enumerate(lines[:-1]) if line == b"-o"]
    filelists = [lines[i + 1] for i, line in enumerate(lines[:-1]) if line == b"-filelist"]
    demand(references_exactly(linked, binary) and references_exactly(outputs, binary) and
           len(filelists) == 1 and references_exactly(filelists, objlist), "link output or filelist path mismatch")
    names = {match.decode("ascii") for match in
             re.findall(rb"(?<![0-9A-Za-z_])lib[0-9A-Za-z_]+\.(?:a|lo)\b", args + b"\n" + files)}
    if name == "bundle":
        demand(bool({"libswift_input_candidate_controller.lo", "libswift_input_candidate_controller.a"} & names),
               "missing linked Swift controller archive")
    aliases = {name.rsplit(".", 1)[0] + ".a" for name in names}
    demand(required <= names and not (aliases & NO_INSPECTION_ARCHIVE), "native link closure mismatch")
    return {"params_sha256": hashlib.sha256(args).hexdigest(),
            "filelist_sha256": hashlib.sha256(files).hexdigest()}


def inspect_macho(archive, name, directory, expect_swift, release=None):
    payload = archive.read(name)
    path = directory / ("container-mach" if expect_swift else "helper-mach")
    with path.open("xb") as f:
        f.write(payload)
    path.chmod(stat.S_IRUSR)
    symbols = subprocess.check_output(
        ["/usr/bin/nm", "-m", str(path)], text=True, timeout=10)
    loads = subprocess.check_output(
        ["/usr/bin/otool", "-l", str(path)], text=True, timeout=10)
    release_outer = release is not None and expect_swift
    bad = [token for token in NO_START if token in symbols and
           not (release_outer and token == "SecCodeCheckValidity")]
    demand(not bad, f"{name}: unexpected linked symbols {bad}")
    if not expect_swift:
        demand(not any(token in symbols for token in ("_xpc_", "NSXPC", "SecCode", "Engine")),
               "closed helper links runtime service code")
        demand(not any(token in loads for token in ("__mod_init_func", "__init_offsets", "LC_ROUTINES")),
               "closed helper links an automatic initializer")
        runtime = dynlibs(path)
        allowed = {"/usr/lib/libSystem.B.dylib", "/usr/lib/libc++.1.dylib", "/usr/lib/libobjc.A.dylib"}
        demand("/usr/lib/libSystem.B.dylib" in runtime and runtime <= allowed,
               f"unexpected helper runtime dependencies {sorted(runtime - allowed)}")
    demand(" _main" in symbols and "LC_MAIN" in loads, f"{name}: missing main")
    demand(("OBJC_CLASS_$_TQSwiftInputController" in symbols) == expect_swift,
           f"{name}: wrong controller linkage")
    demand(("TQLifecycleTrial" in symbols) == expect_swift,
           f"{name}: wrong Swift linkage")
    result = {"binary_sha256": hashlib.sha256(payload).hexdigest(),
              "swift_controller_linked": expect_swift,
              "has_macho_code_signature_command": "LC_CODE_SIGNATURE" in loads}
    if release is not None:
        names = set(subprocess.check_output(["/usr/bin/nm", "-j", str(path)], text=True, timeout=10).splitlines())
        demand(not (NO_INSPECTION_IMPORT & names) and not any(
            n.startswith(("_xpc_", "_NSXPC", "_OBJC_CLASS_$_NSXPC", "_OBJC_METACLASS_$_NSXPC")) or
            n.endswith(" load]") for n in names), "unexpected runtime startup or transport")
        arch, routines = initializers(payload, path)
        if expect_swift:
            defined = subprocess.check_output(["/usr/bin/nm", "-j", "-U", str(path)],
                                              text=True, timeout=10).splitlines()
            demand(any(name.startswith("__ZN4mozc6client29InspectClosedCandidateReleaseE") for name in defined)
                   and SECURITY_IMPORTS <= names, "missing defined read-only release verifier")
            demand((arch, routines) == release["outer_initializers"], "outer initializer set changed")
            libs = dynlibs(path)
            demand(SECURITY_DYLIB in libs and
                   libs - release["outer_dylibs"] <= {SECURITY_DYLIB, CORE_FOUNDATION_DYLIB},
                   "unreviewed outer dynamic-library dependency")
            required = {"libswift_input_candidate_closed_xpc_main.a",
                        "libswift_input_candidate_release_inspection.a"}
            role = "bundle"
            result["release_inspector_linked"] = True
        else:
            demand(not routines and not (SECURITY_IMPORTS & names), "inner startup or admission present")
            required = {"libswift_input_candidate_closed_xpc_helper_main.a"}
            role = "helper"
        result["automatic_initializers"] = routines
        result["native_link"] = link_inputs(release["link_output"], role, payload, arch, required)
    return result


def baseline_facts(path, digest, directory):
    demand(re.fullmatch(r"[0-9a-f]{64}", digest) and
           0 < path.stat().st_size <= 64 * 1024 * 1024, "missing bounded pinned baseline ZIP")
    with path.open("rb") as stream:
        demand(hashlib.file_digest(stream, "sha256").hexdigest() == digest, "baseline ZIP SHA mismatch")
        stream.seek(0)
        with ZipFile(stream) as baseline:
            member = baseline.getinfo(APP_MACH)
            demand(0 < member.file_size <= 32 * 1024 * 1024, "bad baseline executable size")
            payload = baseline.read(member)
    binary = directory / "prior-outer-mach"
    with binary.open("xb") as stream:
        stream.write(payload)
    binary.chmod(stat.S_IRUSR)
    return {"outer_initializers": initializers(payload, binary), "outer_dylibs": dynlibs(binary)}


def inspect(path, prefix, release_inputs=None):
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
        release = None
        if release_inputs is not None:
            baseline, baseline_sha, link_output = release_inputs
            release = baseline_facts(baseline, baseline_sha, Path(directory))
            release["link_output"] = link_output.resolve(strict=True)
            demand(release["link_output"].is_dir(), "missing physical link-output directory")
        owner_link = inspect_macho(archive, APP_MACH, Path(directory), True, release)
        helper_link = inspect_macho(archive, HELPER_MACH, Path(directory), False, release)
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
    parser.add_argument("--baseline-archive", type=Path)
    parser.add_argument("--baseline-sha")
    parser.add_argument("--link-output", type=Path)
    args = parser.parse_args()
    demand(os.uname().sysname == "Darwin", "macOS Mach-O inspection is required")
    inputs = (args.baseline_archive, args.baseline_sha, args.link_output)
    demand(all(inputs) if args.expect_release_inspector else not any(inputs),
           "release linkage requires baseline and actual native link inputs")
    result = inspect(args.archive, args.product_id_prefix, inputs if args.expect_release_inspector else None)
    if args.expect_release_inspector:
        result["initializer_reference_zip_sha256"] = args.baseline_sha
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
