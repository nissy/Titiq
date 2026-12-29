#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Builds the macOS installer signed with Developer ID, has Apple notarize it
# and staples the ticket to it. See docs/titiq_macos_signing.md.
#
#   macos_sign_notarize.zsh build [--vm-trace [--secure-probe]] [--name=<word>]
#   macos_sign_notarize.zsh notarize [--vm-trace] [--wait] [<pkg>]
#   macos_sign_notarize.zsh status [--vm-trace] [<submission id>]
#   macos_sign_notarize.zsh staple [--vm-trace] [<pkg>]
#   macos_sign_notarize.zsh check <pkg> [<copy>...]
#   --vm-trace selects a diagnostic package and state in dist/vm-trace/.
#   Only use it with the disposable guest described in docs/titiq_vm.md.
#   --secure-probe adds the measurement of #285, which crashes Chrome at a
#   password field.
#
#   build     Builds the Universal package with the apps signed by the
#             "Developer ID Application" certificate and the package by the
#             "Developer ID Installer" one, checks the signatures and copies
#             it to dist/Titiq_v<version>[_<word>]_<commit>_signed_macos_universal.pkg.
#             Nothing is sent anywhere.
#   notarize  Sends the package to Apple's notary service. With --wait it
#             waits for the answer (minutes); otherwise ask later with
#             `status`.
#   status    Asks for the state of a submission, and prints Apple's log when
#             it was rejected.
#   staple    Staples the ticket of an accepted package to it and checks it
#             as Gatekeeper does.
#   check     The last check before and after publishing; changes and sends
#             nothing. <pkg> is a file of `build`, under its own name, whose
#             commit must be in origin/main (fetch it first). Checks the
#             input, the signatures, the ticket and Gatekeeper's answer, and
#             that every <copy> (the renamed file to upload, the asset
#             downloaded again) is byte for byte the same. Prints the SHA-256.
#             Says that a file may be published only when given a <copy>.
#
# <pkg> and <submission id> default to the last `build` and `notarize`
# (remembered in dist/.macos_release_state, git-ignored like all of dist/).
#
# Environment, as in a git-ignored .envrc at the top of the repository (read
# by this script when APPLE_ID is not set; never commit it):
#   APPLE_ID, APPLE_PASSWORD   For notarize and status: the Apple ID and an
#                              app-specific password (not the account's).
#   DEVELOPMENT_TEAM           The team ID.
#   TITIQ_CODESIGN_IDENTITY   Default "Developer ID Application".
#   TITIQ_INSTALLER_IDENTITY  Default "Developer ID Installer".
#   BAZEL, BAZEL_STARTUP_ARGS  As in tools/check.zsh.

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly ROOT=${0:A:h:h:h}
readonly SRC_DIR=$ROOT/src
(( $# )) || { sed -n '2,49p' $0; exit 2; }
cmd=$1; shift
if [[ ${1:-} == --vm-trace ]]; then
  shift
  readonly VM_TRACE=1 DIST=$ROOT/dist/vm-trace
else
  readonly VM_TRACE=0 DIST=$ROOT/dist
fi
readonly STATE=$DIST/.macos_release_state

die() { print -u2 -- "${ZSH_ARGZERO:t:r}: $*"; exit 2; }
note() { print -- "${ZSH_ARGZERO:t:r}: $*"; }

# The values may hold a password: read them, never print them.
if [[ -z ${APPLE_ID:-} && -f $ROOT/.envrc ]]; then
  source $ROOT/.envrc
fi
readonly APP_IDENTITY=${TITIQ_CODESIGN_IDENTITY:-Developer ID Application}
readonly PKG_IDENTITY=${TITIQ_INSTALLER_IDENTITY:-Developer ID Installer}

state_get() {
  [[ -f $STATE ]] || return 0
  sed -n "s/^$1=//p" $STATE | tail -1
}
state_set() {
  mkdir -p $DIST
  { [[ -f $STATE ]] && grep -v "^$1=" $STATE || true; print -- "$1=$2"; } > $STATE.new
  mv $STATE.new $STATE
}

# Sets the array notary_auth, or fails with what is missing.
notary_credentials() {
  local missing=()
  [[ -n ${APPLE_ID:-} ]] || missing+=APPLE_ID
  [[ -n ${APPLE_PASSWORD:-} ]] || missing+=APPLE_PASSWORD
  [[ -n ${DEVELOPMENT_TEAM:-} ]] || missing+=DEVELOPMENT_TEAM
  (( ! ${#missing} )) || die "not set: $missing (see the head of this script)"
  notary_auth=(--apple-id $APPLE_ID --password $APPLE_PASSWORD --team-id $DEVELOPMENT_TEAM)
}

# Fails unless package $1 has the Swift input in both slices, recording input
# exactly when --vm-trace was given. The package can have been renamed between
# signing, submission and stapling, or come from an older checkout.
check_input() {
  local trace=no
  if (( VM_TRACE )); then trace=yes; fi
  "$ROOT/tools/release/check_input_package.zsh" --universal --trace=$trace "$1"
}

# Fails unless every Mach-O file of package $1 is signed by the Developer ID
# Application certificate with the hardened runtime and a secure timestamp,
# and the package itself by the Developer ID Installer certificate: what the
# notary service will ask for.
check_signatures() {
  local pkg=$1 tmp file info bad=0
  check_input "$pkg"
  note "checking the signatures"
  info=$(pkgutil --check-signature $pkg) || info=
  [[ $info == *'Developer ID Installer'* ]] ||
    die "the package is not signed by a Developer ID Installer certificate"
  tmp=$(mktemp -d -t titiq_release)
  {
    pkgutil --expand-full $pkg $tmp/expanded
    local assets=$ROOT/src/mac/installer/zenz_runtime
    (
      source "$assets/rinna_model.zsh"
      verify_rinna_payload \
        "$tmp/expanded/Titiq.pkg/Payload/Library/Input Methods/Titiq.app/Contents/Resources/ZenzRuntime" \
        "$assets/licenses"
    ) || die "invalid rinna payload"
    while IFS= read -r -d '' file; do
      [[ $(file -b $file) == *Mach-O* ]] || continue
      info=$(codesign -dvv $file 2>&1) || info=
      if [[ $info != *'Authority=Developer ID Application'* ||
            $info != *'Timestamp='* || $info != *'runtime'* ]]; then
        print -u2 -- "not signed for notarization: ${file#$tmp/expanded/}"
        bad=1
      fi
    done < <(find $tmp/expanded -type f -print0)
    # The seals of the bundles, with what is nested in them.
    while IFS= read -r -d '' file; do
      codesign --verify --deep --strict $file 2>&1 || bad=1
    done < <(find $tmp/expanded -type d \( -name '*.app' -o -name '*.bundle' \) -prune -print0)
  } always {
    rm -rf $tmp
  }
  (( ! bad )) || die "the package would not pass notarization"
}

cmd_build() {
  local word= arg
  local -a input_flags=(--define=TITIQ_DISPOSABLE_VM=$VM_TRACE)
  if (( VM_TRACE )); then
    input_flags+=(--define=TITIQ_SWIFT_TRACE=1)
  fi
  for arg in "$@"; do
    case $arg in
      --name=*) word=${arg#--name=} ;;
      --secure-probe)
        (( VM_TRACE )) || die "--secure-probe needs --vm-trace"
        input_flags+=(--define=TITIQ_SECURE_PROBE=1) ;;
      *) die "unknown argument: $arg" ;;
    esac
  done
  [[ $word =~ '^[A-Za-z0-9_]*$' ]] || die "--name takes letters, digits and _"
  local bazel=${BAZEL:-${commands[bazelisk]:-${commands[bazel]:-}}}
  [[ -n $bazel ]] || die "bazelisk not found; set BAZEL"
  local identities
  identities=$(security find-identity -v)
  [[ $identities == *"\"$APP_IDENTITY"* ]] || die "no certificate \"$APP_IDENTITY\" in the keychain"
  [[ $identities == *"\"$PKG_IDENTITY"* ]] || die "no certificate \"$PKG_IDENTITY\" in the keychain"

  note "building the signed package"
  (cd $SRC_DIR && "$bazel" ${=BAZEL_STARTUP_ARGS:-} build package \
    --config oss_macos --config release_build \
    --define=TITIQ_INSTALLABLE=1 --define=macos_zenz_runtime=1 \
    --macos_cpus=x86_64,arm64 \
    --define=CODESIGN=release \
    "${input_flags[@]}" \
    --define="TITIQ_CODESIGN_IDENTITY=$APP_IDENTITY" \
    --define="TITIQ_INSTALLER_IDENTITY=$PKG_IDENTITY")
  local built=$SRC_DIR/bazel-bin/mac/Titiq.pkg
  [[ -f $built ]] || die "no package: $built"
  # Not `| grep -q`: it would end the pipe early and fail it (pipe_fail).
  local payload
  payload=$(pkgutil --payload-files $built)
  [[ $payload == *ZenzRuntime/titiq_zenz_scorer* &&
     $payload == *ZenzRuntime/models/zenz-v3.2-small-Q5_K_M.gguf* ]] ||
    die "the package has no Zenz runtime"
  # The scorer runs the model in its own process.
  [[ $payload != *ZenzRuntime/llama-server* && $payload != *ZenzRuntime/mozc_zenz_guard* ]] ||
    die "the package still has llama-server or mozc_zenz_guard"
  # Only Titiq's own names, so that it installs next to Mozc and Mozkey.
  /usr/bin/python3 -I $SRC_DIR/mac/check_package_names.py $built ||
    die "the package has a name of Mozc or Mozkey"
  # The postinstall removes from Titiq.app what this list does not name: it
  # must name exactly the app's files in the payload.
  local app_prefix='./Library/Input Methods/Titiq.app/' expanded_dir
  expanded_dir=$(mktemp -d -t titiq_pkg)
  {
    pkgutil --expand $built $expanded_dir/expanded
    [[ -f $expanded_dir/expanded/Titiq.pkg/Scripts/Titiq_app_files.txt ]] ||
      die "the package has no list of the app's files"
    [[ $(LC_ALL=C sort $expanded_dir/expanded/Titiq.pkg/Scripts/Titiq_app_files.txt) == \
       $(print -r -- $payload | sed -n "s|^${app_prefix}|./|p" | grep -v '/\._' |
         LC_ALL=C sort) ]] ||
      die "the list of the app's files does not match the payload"
  } always {
    rm -rf $expanded_dir
  }
  check_signatures $built

  local version commit out
  version=$(python3 -c '
import re, sys
s = open(sys.argv[1]).read()
print(".".join(re.search(r"^TITIQ_RELEASE_VERSION_%s = (\d+)" % k, s, re.M).group(1)
               for k in ("MAJOR", "MINOR", "PATCH")))' $SRC_DIR/version.bzl)
  commit=$(git -C $ROOT rev-parse --short=9 HEAD)
  [[ -z $(git -C $ROOT status --porcelain --untracked-files=no) ]] || commit+=_dirty
  out=$DIST/Titiq_v${version}${word:+_$word}_${commit}_signed_macos_universal.pkg
  if (( VM_TRACE )); then
    out=$DIST/VM_ONLY_${out:t}
  fi
  mkdir -p $DIST
  [[ ! -e $out ]] || die "exists already: $out"
  cp $built $out
  # Bazel's outputs are read-only; `staple` writes the ticket into the file.
  chmod 644 $out
  state_set pkg $out
  note "signed, not notarized yet: $out"
}

cmd_notarize() {
  local wait=0 pkg= arg
  for arg in "$@"; do
    case $arg in
      --wait) wait=1 ;;
      -*) die "unknown option: $arg" ;;
      *) pkg=${arg:A} ;;
    esac
  done
  [[ -n $pkg ]] || pkg=$(state_get pkg)
  [[ -f $pkg ]] || die "no package; run build first or name one"
  check_signatures "$pkg"
  local -a notary_auth
  notary_credentials
  note "sending ${pkg:t} to Apple's notary service"
  local result id
  result=$(xcrun notarytool submit $pkg $notary_auth --output-format json)
  id=$(print -r -- $result | python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])')
  state_set pkg $pkg
  state_set submission $id
  note "submission $id"
  if (( wait )); then
    xcrun notarytool wait $id $notary_auth
    cmd_status $id
  else
    note "ask for the answer with: ${ZSH_ARGZERO:t} status${mode_option}"
  fi
}

cmd_status() {
  local id=${1:-$(state_get submission)}
  [[ -n $id ]] || die "no submission; run notarize first or give an id"
  local -a notary_auth
  notary_credentials
  local st
  st=$(xcrun notarytool info $id $notary_auth --output-format json |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["status"])')
  note "submission $id: $st"
  case $st in
    Accepted) note "now run: ${ZSH_ARGZERO:t} staple${mode_option}" ;;
    "In Progress") ;;
    *) xcrun notarytool log $id $notary_auth; return 1 ;;
  esac
}

# Checks the ticket on package $1, and what Gatekeeper decides when the
# package is opened.
check_ticket() {
  xcrun stapler validate $1
  spctl --assess -vv --type install $1
}

cmd_staple() {
  local pkg=${1:+${1:A}}
  [[ -n $pkg ]] || pkg=$(state_get pkg)
  [[ -f $pkg ]] || die "no package; run build first or name one"
  check_signatures "$pkg"
  xcrun stapler staple $pkg
  check_ticket $pkg
  if (( VM_TRACE )); then
    note "for disposable VM use only: $pkg"
  else
    note "ready to hand out: $pkg"
  fi
}

cmd_check() {
  (( ! VM_TRACE )) || die "a --vm-trace package is never published"
  (( $# )) || die "name the package to publish"
  local pkg=${1:A} commit copy
  shift
  [[ -f $pkg ]] || die "no package: $pkg"
  [[ ${pkg:t} =~ '_([0-9a-f]{9,40})_signed_macos_universal\.pkg$' ]] ||
    die "the name has no commit, or a commit with local changes: ${pkg:t}"
  commit=$match[1]
  git -C $ROOT merge-base --is-ancestor $commit origin/main ||
    die "commit $commit is not in origin/main"
  check_signatures $pkg
  check_ticket $pkg
  for copy in "$@"; do
    cmp -- $pkg $copy || die "not the same file as ${pkg:t}: $copy"
  done
  local sha
  sha=$(shasum -a 256 $pkg | cut -d ' ' -f 1)
  if (( $# )); then
    note "may be published: commit $commit, SHA-256 $sha: $*"
  else
    note "good, but no copy was compared: name the file to upload too. commit $commit, SHA-256 $sha"
  fi
}

mode_option=
if (( VM_TRACE )); then mode_option=" --vm-trace"; fi
case $cmd in
  build|notarize|status|staple|check) cmd_$cmd "$@" ;;
  -h|--help) sed -n '2,49p' $0 ;;
  *) die "unknown command: $cmd" ;;
esac
