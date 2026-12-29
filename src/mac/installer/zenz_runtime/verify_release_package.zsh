#!/bin/zsh
# Verifies a final macOS package (Titiq.pkg) on the machine it runs on:
# Distribution, payload, model and license identities, Universal executables,
# code signatures, and one real request to the packaged scorer, which runs the
# model in its own process, with a sampled socket audit.
#
#   verify_release_package.zsh /path/to/Titiq.pkg [/path/to/audit-output]

set -eu
setopt pipe_fail
setopt null_glob

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:${PATH:-}"

EXPECTED_MODEL_SHA="29c223d4c23327b80fd13ebb5ab2555057a46317997d5da391584ffbef0db673"
EXPECTED_MINIMUM_MACOS="12.0"

script_dir="${0:A:h}"
src_root="${script_dir:h:h:h}"
source "$script_dir/rinna_model.zsh"

pkg="${1:-}"
output_root="${2:-}"

if [[ -z "$pkg" ]]; then
  print -u2 -- "Usage:"
  print -u2 -- "  $0 /path/to/Titiq.pkg [/path/to/audit-output]"
  exit 2
fi

pkg="${pkg:A}"

if [[ ! -f "$pkg" ]]; then
  print -u2 -- "ERROR: Package missing: $pkg"
  exit 1
fi

if [[ -z "$output_root" ]]; then
  output_root="${pkg:h}/verify-$(date '+%Y%m%d_%H%M%S')"
fi

output_root="${output_root:A}"

if [[ -e "$output_root" ]]; then
  print -u2 -- "ERROR: Verification output already exists: $output_root"
  exit 1
fi

/bin/mkdir -p "$output_root"

expanded="$output_root/expanded"
audit="$output_root/audit.txt"
scorer_log="$output_root/packaged-scorer.log"

die() {
  print -u2 -- "ERROR: $*"
  exit 1
}

sha256_file() {
  /usr/bin/shasum -a 256 "$1" |
    /usr/bin/awk '{print $1}'
}

extract_minos() {
  local binary="$1"
  local arch="$2"

  /usr/bin/otool \
    -arch "$arch" \
    -l "$binary" |
    /usr/bin/awk '
      /LC_BUILD_VERSION/ {
        found = 1
        next
      }

      found && $1 == "minos" {
        print $2
        exit
      }
    '
}

verify_universal() {
  local binary="$1"
  local label="$2"

  [[ -f "$binary" ]] ||
    die "$label missing: $binary"

  local archs
  archs="$(/usr/bin/lipo -archs "$binary")"

  echo "$label architectures = $archs"

  print -- "$archs" |
    /usr/bin/grep -qw arm64 ||
    die "$label has no arm64 slice"

  print -- "$archs" |
    /usr/bin/grep -qw x86_64 ||
    die "$label has no x86_64 slice"

  for arch in arm64 x86_64; do
    local minos
    minos="$(extract_minos "$binary" "$arch")"

    echo "$label $arch minimum macOS = $minos"

    [[ "$minos" == "$EXPECTED_MINIMUM_MACOS" ]] ||
      die "$label $arch minimum macOS mismatch"
  done
}

verify_system_only() {
  local binary="$1"
  local label="$2"

  for arch in arm64 x86_64; do
    local unexpected
    unexpected="$(
      /usr/bin/otool \
        -arch "$arch" \
        -L "$binary" |
        /usr/bin/awk 'NR > 1 {print $1}' |
        /usr/bin/grep -Ev '^(/System/Library/|/usr/lib/)' ||
        true
    )"

    [[ -z "$unexpected" ]] || {
      print -u2 -- "Unexpected non-system dylibs in $label ($arch):"
      print -u2 -- "$unexpected"
      exit 1
    }
  done
}

echo "===== PACKAGE IDENTITY ====="

pkg_sha="$(sha256_file "$pkg")"
pkg_size="$(/usr/bin/stat -f '%z' "$pkg")"

echo "Package = $pkg"
echo "Size    = $pkg_size"
echo "SHA256  = $pkg_sha"

/usr/sbin/pkgutil --check-signature "$pkg" || true

echo
echo "===== VERIFY INPUT ====="
# The Swift input in both slices, and no diagnostic recording.
"${src_root:h}/tools/release/check_input_package.zsh" --universal "$pkg"

echo
echo "===== EXPAND PACKAGE ====="

/usr/sbin/pkgutil \
  --expand-full \
  "$pkg" \
  "$expanded"

distribution_candidates=(
  "$expanded"/**/Distribution(N)
)

(( ${#distribution_candidates[@]} == 1 )) ||
  die "Expected exactly one Distribution"

distribution="${distribution_candidates[1]}"

app_candidates=(
  "$expanded"/**/Titiq.app(N/)
)

(( ${#app_candidates[@]} == 1 )) ||
  die "Expected exactly one Titiq.app"

app="${app_candidates[1]%/}"
app_exec="$app/Contents/MacOS/Titiq"
runtime="$app/Contents/Resources/ZenzRuntime"
scorer="$runtime/titiq_zenz_scorer"
model="$runtime/models/zenz-v3.2-small-Q5_K_M.gguf"
license_dir="$runtime/licenses"

echo "Distribution = $distribution"
echo "Titiq.app   = $app"
echo "ZenzRuntime  = $runtime"

echo
echo "===== VERIFY NAMES ====="
# Only Titiq's own names, none of Mozc's or Mozkey's (see the script).
/usr/bin/python3 -I "$src_root/mac/check_package_names.py" "$pkg"

echo
echo "===== VERIFY DISTRIBUTION ====="

/usr/bin/python3 - "$distribution" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()

mins = [
    node.attrib.get("min")
    for node in root.findall(".//allowed-os-versions/os-version")
]

if "12.0" not in mins:
    raise SystemExit(f"minimum macOS 12.0 not found: {mins}")

titles = [
    (node.text or "").strip()
    for node in root.findall("./title")
]

if titles != ["Titiq"]:
    raise SystemExit(f"unexpected installer title: {titles}")

host_architectures = [
    node.attrib["hostArchitectures"]
    for node in root.findall(".//options")
    if "hostArchitectures" in node.attrib
]

if len(host_architectures) != 1:
    raise SystemExit(
        "expected exactly one hostArchitectures declaration: "
        f"{host_architectures}"
    )

architectures = [
    value.strip()
    for value in host_architectures[0].split(",")
    if value.strip()
]

if len(architectures) != 2 or set(architectures) != {"arm64", "x86_64"}:
    raise SystemExit(
        "unexpected hostArchitectures declaration: "
        f"{host_architectures[0]!r}"
    )

print("Minimum macOS     = 12.0")
print("Installer title   = Titiq")
print("hostArchitectures = arm64,x86_64")
PY

echo
echo "===== VERIFY RUNTIME PAYLOAD ====="

required_payload=(
  "$app_exec"
  "$scorer"
  "$model"
  "$runtime/models/$RINNA_FILE"
  "$license_dir/rinna-MIT.txt"
  "$app/Contents/Resources/DICTIONARY_NOTICES.md"
  "$app/Contents/Resources/SudachiDict-LEGAL.txt"
  "$license_dir/Apache-2.0.txt"
  "$license_dir/llama.cpp-MIT.txt"
  "$license_dir/THIRD_PARTY_NOTICES.md"
  "$license_dir/zenz-v3.2-small-gguf.txt"
)

for payload_file in "${required_payload[@]}"; do
  [[ -f "$payload_file" && ! -L "$payload_file" ]] ||
    die "Required final payload missing: $payload_file"
  echo "$payload_file"
done

# The scorer runs the model in its own process: nothing else may be in the
# runtime besides the model and the licenses.
runtime_files=("${(@f)$(cd "$runtime" && /usr/bin/find . -type f -o -type l | LC_ALL=C /usr/bin/sort)}")
expected_files=(
  ./licenses/Apache-2.0.txt
  ./licenses/THIRD_PARTY_NOTICES.md
  ./licenses/llama.cpp-MIT.txt
  ./licenses/rinna-MIT.txt
  ./licenses/zenz-v3.2-small-gguf.txt
  "./models/$RINNA_FILE"
  ./models/zenz-v3.2-small-Q5_K_M.gguf
  ./titiq_zenz_scorer
)
[[ "${runtime_files[*]}" == "${expected_files[*]}" ]] ||
  die "Unexpected ZenzRuntime contents: ${runtime_files[*]}"

echo "ZenzRuntime contents = EXACT"

echo
echo "===== VERIFY MODEL / LICENSE IDENTITIES ====="

verify_rinna_payload "$runtime" "$script_dir/licenses"
actual_model_sha="$(sha256_file "$model")"

echo "Model SHA256 = $actual_model_sha"

[[ "$actual_model_sha" == "$EXPECTED_MODEL_SHA" ]] ||
  die "Final model identity mismatch"

for license_name in \
  Apache-2.0.txt \
  llama.cpp-MIT.txt \
  THIRD_PARTY_NOTICES.md \
  zenz-v3.2-small-gguf.txt; do

  source_license="$script_dir/licenses/$license_name"
  payload_license="$license_dir/$license_name"

  [[ "$(sha256_file "$source_license")" == "$(sha256_file "$payload_license")" ]] ||
    die "License/notice identity mismatch: $license_name"
done

for dictionary_notice in DICTIONARY_NOTICES.md SudachiDict-LEGAL.txt; do
  source_notice="$src_root/data/installer/$dictionary_notice"
  packaged_notice="$app/Contents/Resources/$dictionary_notice"
  [[ "$(sha256_file "$source_notice")" == "$(sha256_file "$packaged_notice")" ]] ||
    die "Dictionary license notice mismatch: $dictionary_notice"
done
echo "Dictionary notice identities = EXACT"

echo "Model / license identity = EXACT"

echo
echo "===== VERIFY UNIVERSAL EXECUTABLES ====="

# Inspect nested tools and installer plugins as well as the main app.
# Check both slices of every Mach-O, including embedded dylibs.
/usr/bin/python3 - "$expanded" <<'PYTOOLS'
from pathlib import Path
import re
import subprocess
import sys

magics = {bytes.fromhex(m) for m in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe",
    "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}
qt = re.compile(r"(?:^|/)(?:libQt[56]?[A-Z][^/]*|Qt[A-Z][^/]*\.framework)(?:/|$)")
count = 0
for path in Path(sys.argv[1]).rglob("*"):
    if qt.search(path.name) or path.name in {"qt.conf", "libqcocoa.dylib", "libqmacstyle.dylib"}:
        raise SystemExit(f"Unexpected Qt component: {path}")
    if path.is_symlink() or not path.is_file():
        continue
    with path.open("rb") as binary:
        if binary.read(4) not in magics:
            continue
    loads = subprocess.check_output(["/usr/bin/otool", "-arch", "all", "-L", str(path)], text=True)
    for line in loads.splitlines():
        if line.startswith("\t") and qt.search(line.strip().split(" (compatibility")[0]):
            raise SystemExit(f"Qt dependency in {path}: {line.strip()}")
    count += 1
if not count:
    raise SystemExit("No Mach-O files in installer")
print(f"Verified {count} Mach-O files without Qt")
PYTOOLS

verify_universal "$app_exec" "Titiq"
verify_universal "$scorer" "titiq_zenz_scorer"
verify_system_only "$scorer" "titiq_zenz_scorer"

echo "Scorer dynamic libraries = SYSTEM ONLY"

echo
echo "===== VERIFY TOKENIZER MARKER ====="

# The scorer's llama.cpp carries the Zenz tokenizer patch in both slices.
for arch in arm64 x86_64; do
  /usr/bin/lipo "$scorer" -thin "$arch" -output "$output_root/scorer.$arch"
  /usr/bin/strings "$output_root/scorer.$arch" |
    /usr/bin/grep -F 'gpt2-small-japanese-char' >/dev/null ||
    die "Tokenizer marker missing: $arch"
  /bin/rm -f "$output_root/scorer.$arch"
done

echo "Tokenizer marker = PRESENT BOTH SLICES"

echo
echo "===== VERIFY NESTED CODESIGN ====="

/usr/bin/codesign --verify --strict --verbose=4 "$scorer"
/usr/bin/codesign --verify --deep --strict --verbose=4 "$app"

echo "Nested codesign = PASS"

echo
echo "===== BUILD NATIVE PACKAGE PROBE ====="

cd "$src_root"

bazelisk \
  --output_user_root="${TITIQ_ZENZ_VERIFY_BAZEL_ROOT:-$HOME/.cache/bazel_titiq_macos_zenz_pkg_verify}" \
  build \
  --config=oss_macos \
  --config=release_build \
  //zenz_scorer:zenz_runtime_package_probe \
  --verbose_failures

probe="$src_root/bazel-bin/zenz_scorer/zenz_runtime_package_probe"

[[ -x "$probe" ]] ||
  die "Package probe binary missing: $probe"

echo "Probe architectures = $(/usr/bin/lipo -archs "$probe")"
echo "Native host         = $(/usr/bin/uname -m)"

echo
echo "===== NATIVE PACKAGED SCORER END-TO-END ====="

"$probe" --assert-unavailable

scorer_pid=""

cleanup_scorer() {
  if [[ -n "$scorer_pid" ]] && /bin/kill -0 "$scorer_pid" 2>/dev/null; then
    /bin/kill -TERM "$scorer_pid" 2>/dev/null || true

    local i
    for i in {1..100}; do
      if ! /bin/kill -0 "$scorer_pid" 2>/dev/null; then
        break
      fi
      /bin/sleep 0.1
    done

    if /bin/kill -0 "$scorer_pid" 2>/dev/null; then
      /bin/kill -KILL "$scorer_pid" 2>/dev/null || true
    fi

    wait "$scorer_pid" 2>/dev/null || true
  fi
}

trap cleanup_scorer EXIT INT TERM

host_arch="$(/usr/bin/uname -m)"

if [[ "$host_arch" == "arm64" ]]; then
  /usr/bin/arch \
    -arm64 \
    "$scorer" \
    >"$scorer_log" \
    2>&1 &
else
  "$scorer" \
    >"$scorer_log" \
    2>&1 &
fi

scorer_pid="$!"

echo "Packaged scorer PID = $scorer_pid"

# This is a sampled egress audit, not a firewall. Run it while the exact
# packaged scorer performs a native inference request (on arm64 and x86_64).
if ! /usr/bin/python3 "$src_root/../tools/macos_offline_socket_audit.py" \
  --scorer-pid "$scorer_pid" \
  --report "$output_root/offline-sockets.json" \
  -- "$probe" --request; then
  echo
  echo "===== PACKAGED SCORER LOG ====="
  /usr/bin/tail -n 300 "$scorer_log" 2>/dev/null || true
  die "Native packaged scorer end-to-end request failed"
fi

cleanup_scorer
scorer_pid=""
trap - EXIT INT TERM

echo "Native packaged scorer end-to-end = PASS"
echo "macOS sampled socket audit = PASS"

echo
echo "===== WRITE VERIFIER AUDIT ====="

{
  echo "===== TITIQ macOS ZENZ FINAL PACKAGE VERIFICATION ====="
  echo "Timestamp = $(date '+%Y-%m-%d %H:%M:%S %z')"
  echo "Package = $pkg"
  echo "Package SHA256 = $pkg_sha"
  echo "Package size = $pkg_size"
  echo "Native host = $host_arch"
  echo "Final signed scorer SHA256 = $(sha256_file "$scorer")"
  echo "Model SHA256 = $actual_model_sha"
  echo "Titiq architectures = $(/usr/bin/lipo -archs "$app_exec")"
  echo "Scorer architectures = $(/usr/bin/lipo -archs "$scorer")"
  echo
  echo "===== RESULT ====="
  echo "PKG expansion                    = PASS"
  echo "Distribution                     = PASS"
  echo "ZenzRuntime contents             = EXACT"
  echo "Model / licenses                 = EXACT"
  echo "Titiq Universal                 = PASS"
  echo "titiq_zenz_scorer Universal       = PASS"
  echo "All deployment targets           = 12.0"
  echo "Scorer dylibs                    = SYSTEM ONLY"
  echo "Tokenizer marker                 = PRESENT BOTH SLICES"
  echo "Nested codesign                  = PASS"
  echo "Native packaged scorer E2E       = PASS"
} > "$audit"

audit_sha="$(sha256_file "$audit")"

echo
echo "===== RESULT ====="
echo "Package                    = $pkg"
echo "Package SHA256             = $pkg_sha"
echo "Audit                      = $audit"
echo "Audit SHA256               = $audit_sha"
echo "Native host                = $host_arch"
echo "Distribution               = PASS"
echo "ZenzRuntime contents       = EXACT"
echo "Model / licenses           = EXACT"
echo "Titiq arches              = $(/usr/bin/lipo -archs "$app_exec")"
echo "Scorer arches              = $(/usr/bin/lipo -archs "$scorer")"
echo "Nested codesign            = PASS"
echo "Native packaged scorer E2E = PASS"
