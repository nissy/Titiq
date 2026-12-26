#!/usr/bin/env python3
"""Conservative macOS runtime network-source gate for Titiq.

This is a regression gate, not a proof that third-party / linked code cannot
connect to the Internet. Build-time utilities are intentionally not scanned.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

ROOTS = (
    "src/mac",
    "src/renderer/mac",
    "src/zenz_scorer",
    "src/zenz",
    "src/session",
    "src/config",
    "src/base/mac",
)
EXTENSIONS = {".c", ".cc", ".cpp", ".h", ".m", ".mm"}
# Disallow direct network client APIs. Core/renderer communication uses local
# IPC. Generic NSURL / CFURL strings are NOT prohibited: apps may provide
# user-clicked documentation/help URLs, which are not IME text exfiltration.
FORBIDDEN = {
    "network session": re.compile(
        r"\b(?:NSURLSession|NSURLConnection|NSURLDownload|NSURLRequest|"
        r"CFReadStreamCreateForHTTPRequest|CFHTTPMessageCreateRequest|"
        r"QNetworkAccessManager|QNetworkRequest|QTcpSocket|QUdpSocket|"
        r"QWebSocket|curl_easy_init|curl_easy_perform|"
        r"getaddrinfo|gethostbyname)\b"
    ),
    "nonloopback binding": re.compile(
        r"\b(?:INADDR_ANY|INADDR_BROADCAST|IN6ADDR_ANY_INIT|"
        r"AF_INET6|AI_PASSIVE)\b"
    ),
}
REQUIRED = {
    "src/session/zenz_client_factory.cc": (
        ("mac Unix socket client", r'std::make_unique<ZenzUnixSocketClient>'),
        ("mac socket path", r'GetZenzUnixSocketPath\('),
    ),
    "src/zenz_scorer/posix_server.cc": (
        ("Unix socket server", r'::socket\(AF_UNIX,\s*SOCK_STREAM'),
        ("private socket file", r'::chmod\(socket_path_\.c_str\(\),\s*0600\)'),
    ),
    "src/config/stats_config_util.cc": (
        ("null statistics implementation", r'typedef\s+NullStatsConfigUtilImpl\s+DefaultConfigUtilImpl\s*;'),
    ),
    "src/mac/swift_input/MozcBridge.mm": (
        # One rule for each place, so that losing one of them is noticed.
        ("protection probe of the client",
         r'SetProtectionProbe\(\[\] \{ return IsSecureEventInputEnabled\(\)'),
        ("password context of a protected field",
         r'if \(secure\) \{\s*context_\.set_input_field_type\(Context::PASSWORD\);'),
        ("secure event input read before sending",
         r'const bool secure = IsSecureEventInputEnabled\(\);\s*'
         r'if \(command && command->type\(\) == SessionCommand::CONVERT_REVERSE &&'
         r' secure != protectedRequest\) \{\s*return nil;'),
        ("no text and a password context while protected",
         r'if \(secure \|\| protectedRequest\) \{\s*if \(test\) return nil;\s*'
         r'context\.clear_preceding_text\(\);\s*context\.clear_zenz_preceding_text\(\);\s*'
         r'context\.set_input_field_type\(Context::PASSWORD\);'),
        ("password context of a server callback",
         r'input_field_type\(\) == Context::PASSWORD\) \{\s*'
         r'context\.set_input_field_type\(Context::PASSWORD\);'),
    ),
}


def is_runtime_file(path: Path) -> bool:
    return (
        path.suffix in EXTENSIONS
        and not path.stem.endswith("_test")
        and "testdata" not in path.parts
        and not path.stem.endswith("_test_helper")
        and "testing" not in path.parts
    )


def check_source(root: Path) -> tuple[list[str], int]:
    violations: list[str] = []
    files = 0
    for directory in ROOTS:
        base = root / directory
        if not base.is_dir():
            violations.append(f"missing source directory: {directory}")
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file() or not is_runtime_file(path):
                continue
            rel = path.relative_to(root).as_posix()
            files += 1
            source = path.read_text(encoding="utf-8", errors="replace")
            for label, rule in FORBIDDEN.items():
                for match in rule.finditer(source):
                    line = source.count("\n", 0, match.start()) + 1
                    violations.append(f"{rel}:{line}: forbidden {label}: {match.group(0)}")
            for match in re.finditer(r"\b(?:AF_INET|sockaddr_in)\b", source):
                line = source.count("\n", 0, match.start()) + 1
                violations.append(f"{rel}:{line}: IP networking is not allowed")
    if files == 0:
        violations.append("no runtime sources inspected")
    for rel, checks in REQUIRED.items():
        file = root / rel
        if not file.is_file():
            violations.append(f"missing critical source: {rel}")
            continue
        source = file.read_text(encoding="utf-8", errors="replace")
        for description, pattern in checks:
            if not re.search(pattern, source, flags=re.MULTILINE):
                violations.append(f"{rel}: security contract missing: {description}")
    return violations, files


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    problems, count = check_source(args.root.resolve())
    print(f"MACOS_OFFLINE_SOURCE_FILES={count}")
    for line in problems:
        print(f"MACOS_OFFLINE_SOURCE_VIOLATION={line}")
    print("MACOS_OFFLINE_SOURCE_AUDIT=" + ("FAIL" if problems else "PASS"))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
