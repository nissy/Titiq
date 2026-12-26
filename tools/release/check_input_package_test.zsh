#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Tests check_input_package.zsh, and that everything that takes a Titiq.pkg
# refuses the input from before Swift (#226). The packages hold a small
# program with the names that the check looks for. Nothing is installed,
# signed or sent.

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly HERE=${0:A:h}
readonly ROOT=${HERE:h:h}
readonly CHECK=$HERE/check_input_package.zsh
tmp=$(mktemp -d -t titiq_input_test)
trap 'rm -rf -- $tmp' EXIT

readonly SWIFT=TitiqInputDriver OLD=setMozcClient TRACE=TitiqSwiftInputTrace.log

# Builds slice $2 of program $1, holding the names $3...
slice() {
  local out=$tmp/$1.$2 arch=$2 text="${(j: :)@[3,-1]}"
  print -r -- "const char *names(void) { return \"plain $text\"; }
int main(void) { return names()[0] == 0; }" > $out.c
  /usr/bin/xcrun clang -arch $arch -o $out $out.c
}
# Makes $tmp/$1/Titiq.pkg from the slices $2..., or without the executable.
package() {
  local dir=$tmp/$1 app
  app="$dir/root/Library/Input Methods/Titiq.app/Contents/MacOS"
  mkdir -p $app
  if (( $# > 1 )); then
    /usr/bin/lipo -create $tmp/${^@[2,-1]} -output $app/Titiq
  else
    print none > $app/Other
  fi
  /usr/bin/pkgbuild --quiet --root $dir/root --identifier test.titiq.input \
    --version 1 $dir/Titiq-component.pkg
  mkdir $dir/parts
  mv $dir/Titiq-component.pkg $dir/parts/Titiq.pkg
  /usr/bin/productbuild --quiet --package $dir/parts/Titiq.pkg $dir/Titiq.pkg
}

for arch in arm64 x86_64; do
  slice swift $arch $SWIFT
  slice old $arch $OLD
  slice both $arch $SWIFT $OLD
  slice none $arch
  slice trace $arch $SWIFT $TRACE
done
package swift swift.arm64 swift.x86_64
package old old.arm64 old.x86_64
package old_arm64 old.arm64 swift.x86_64
package old_x86_64 swift.arm64 old.x86_64
package both both.arm64 both.x86_64
package none none.arm64 none.x86_64
package none_x86_64 swift.arm64 none.x86_64
package trace trace.arm64 trace.x86_64
package trace_x86_64 swift.arm64 trace.x86_64
package only_arm64 swift.arm64
package only_x86_64 swift.x86_64
package old_only_arm64 old.arm64
package no_program
mkdir $tmp/broken $tmp/not_program
mkdir -p "$tmp/other/root/Library/Input Methods/Mozc.app"
print other > "$tmp/other/root/Library/Input Methods/Mozc.app/Mozc"
/usr/bin/pkgbuild --quiet --root $tmp/other/root --identifier test.other.input \
  --version 1 $tmp/other/other.pkg
print 'not a package' > $tmp/broken/Titiq.pkg
print 'TitiqInputDriver' > $tmp/text.arm64
app="$tmp/not_program/root/Library/Input Methods/Titiq.app/Contents/MacOS"
mkdir -p $app $tmp/not_program/parts
cp $tmp/text.arm64 $app/Titiq
/usr/bin/pkgbuild --quiet --root $tmp/not_program/root --identifier test.titiq.input \
  --version 1 $tmp/not_program/parts/Titiq.pkg
/usr/bin/productbuild --quiet --package $tmp/not_program/parts/Titiq.pkg $tmp/not_program/Titiq.pkg

count=0 failures=0
# expect <status> <text in the output> <command>...
expect() {
  local want=$1 text=$2 out rc=0
  shift 2
  out=$("$@" 2>&1) || rc=$?
  (( ++count ))
  if (( rc != want )) || [[ $out != *$text* ]]; then
    print -u2 -- "FAIL ${*//$tmp\//}: status $rc, expected $want with \"$text\""
    print -u2 -- "$out"
    (( ++failures ))
  fi
}
readonly BEFORE='has the input from before Swift'

expect 0 'Swift input (' $CHECK $tmp/swift/Titiq.pkg
expect 0 'Swift input (' $CHECK --universal $tmp/swift/Titiq.pkg
expect 2 $BEFORE $CHECK $tmp/old/Titiq.pkg
expect 2 "the arm64 input executable $BEFORE" $CHECK $tmp/old_arm64/Titiq.pkg
expect 2 "the x86_64 input executable $BEFORE" $CHECK $tmp/old_x86_64/Titiq.pkg
expect 2 $BEFORE $CHECK $tmp/both/Titiq.pkg
expect 2 'is not the Swift input' $CHECK $tmp/none/Titiq.pkg
expect 2 'the x86_64 input executable is not the Swift input' $CHECK $tmp/none_x86_64/Titiq.pkg
expect 2 'could not expand' $CHECK $tmp/broken/Titiq.pkg
expect 2 'no Titiq executable' $CHECK $tmp/no_program/Titiq.pkg
expect 2 'could not read the slices' $CHECK $tmp/not_program/Titiq.pkg
expect 2 'no package:' $CHECK $tmp/missing.pkg
expect 2 'no package named' $CHECK
expect 2 'unknown option' $CHECK --trace=maybe $tmp/swift/Titiq.pkg
# A package for one kind of Mac, as the VM check and CI build.
expect 0 '(arm64)' $CHECK $tmp/only_arm64/Titiq.pkg
expect 0 '(x86_64)' $CHECK $tmp/only_x86_64/Titiq.pkg
expect 2 $BEFORE $CHECK $tmp/old_only_arm64/Titiq.pkg
expect 2 'no x86_64 slice' $CHECK --universal $tmp/only_arm64/Titiq.pkg
expect 2 'no arm64 slice' $CHECK --universal $tmp/only_x86_64/Titiq.pkg
# The recording.
expect 2 'records input' $CHECK $tmp/trace/Titiq.pkg
expect 2 'the x86_64 input executable records input' $CHECK $tmp/trace_x86_64/Titiq.pkg
expect 0 'Swift input (' $CHECK --trace=yes $tmp/trace/Titiq.pkg
expect 2 'does not record input' $CHECK --trace=yes $tmp/swift/Titiq.pkg
expect 2 'does not record input' $CHECK --trace=yes $tmp/trace_x86_64/Titiq.pkg
expect 0 'Swift input (' $CHECK --trace=any $tmp/trace/Titiq.pkg
expect 2 $BEFORE $CHECK --trace=any $tmp/old/Titiq.pkg

# Everything that takes a package. With no password in the environment the
# signing script cannot send anything, and the stub of tart starts no VM.
readonly RELEASE=$HERE/macos_sign_notarize.zsh
readonly -a CLEAN=(/usr/bin/env -i HOME=$tmp TMPDIR=$tmp PATH=$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin
                   APPLE_ID=none)
mkdir $tmp/bin
print '#!/bin/sh\nexit 1' > $tmp/bin/tart
chmod +x $tmp/bin/tart
main_commit=$(git -C $ROOT rev-parse --short=9 origin/main)
named=$tmp/Titiq_v0.0.0_${main_commit}_signed_macos_universal.pkg
cp $tmp/old/Titiq.pkg $named
expect 2 $BEFORE $CLEAN $RELEASE notarize $tmp/old/Titiq.pkg
expect 2 $BEFORE $CLEAN $RELEASE staple $tmp/old/Titiq.pkg
expect 2 $BEFORE $CLEAN $RELEASE staple --vm-trace $tmp/old/Titiq.pkg
expect 2 $BEFORE $CLEAN $RELEASE check $named
expect 2 $BEFORE $CLEAN $ROOT/src/mac/installer/zenz_runtime/verify_release_package.zsh \
  $tmp/old/Titiq.pkg $tmp/audit
expect 2 $BEFORE $CLEAN $ROOT/tools/titiq_vm/run.zsh --put=$tmp/old/Titiq.pkg \
  $ROOT/tools/titiq_vm/guest/uninstall.zsh
cp $tmp/old/Titiq.pkg $tmp/Fix.pkg
expect 2 $BEFORE $CLEAN $ROOT/tools/titiq_vm/run.zsh --put=$tmp/Fix.pkg \
  $ROOT/tools/titiq_vm/guest/uninstall.zsh
# Another input method's package goes on, a file that is no package does not.
expect 2 'no key' $CLEAN $ROOT/tools/titiq_vm/run.zsh --put=$tmp/swift/Titiq.pkg \
  --put=$tmp/other/other.pkg $ROOT/tools/titiq_vm/guest/uninstall.zsh
expect 2 'could not read the package' $CLEAN $ROOT/tools/titiq_vm/run.zsh \
  --put=$tmp/broken/Titiq.pkg $ROOT/tools/titiq_vm/guest/uninstall.zsh
expect 2 $BEFORE $CLEAN $ROOT/tools/titiq_vm/e2e_textedit.zsh --pkg=$tmp/old/Titiq.pkg
# The Swift input goes on to the next check of each.
expect 2 'not signed by a Developer ID' $CLEAN $RELEASE staple $tmp/swift/Titiq.pkg
expect 2 'does not record input' $CLEAN $RELEASE staple --vm-trace $tmp/swift/Titiq.pkg
expect 2 'no key' $CLEAN $ROOT/tools/titiq_vm/run.zsh --put=$tmp/swift/Titiq.pkg \
  $ROOT/tools/titiq_vm/guest/uninstall.zsh

# What `check` asks of the name, before it reads the package.
for name in Titiq.pkg Titiq_v0.0.0_${main_commit}_dirty_signed_macos_universal.pkg; do
  [[ -f $tmp/$name ]] || cp $tmp/swift/Titiq.pkg $tmp/$name
  expect 2 'the name has no commit' $CLEAN $RELEASE check $tmp/$name
done
cp $tmp/swift/Titiq.pkg $tmp/Titiq_v0.0.0_000000000_signed_macos_universal.pkg
expect 2 'is not in origin/main' $CLEAN $RELEASE check \
  $tmp/Titiq_v0.0.0_000000000_signed_macos_universal.pkg
expect 2 'never published' $CLEAN $RELEASE check --vm-trace $named

# The workflows that make a package check it: one call for each build.
workflow=$ROOT/.github/workflows/macos.yaml
builds=$(grep -c 'bazelisk build package' $workflow)
checks=$(grep -c 'tools/release/check_input_package.zsh' $workflow)
(( ++count ))
if (( builds == 0 || builds != checks )); then
  print -u2 -- "FAIL ${workflow:t}: $builds package builds, $checks checks"
  (( ++failures ))
fi

(( ! failures )) || { print -u2 -- "check_input_package_test: $failures of $count failed"; exit 1; }
print -- "check_input_package_test: $count passed"
