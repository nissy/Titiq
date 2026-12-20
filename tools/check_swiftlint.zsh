#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs SwiftLint with its default rules on every Swift file of the repository
# in the current directory, tracked or not, and fails on any violation (#360).
#
#   check_swiftlint.zsh [swiftlint]
#
# The only exceptions are the `swiftlint:` commands listed in
# tools/swiftlint_exceptions.txt, each with its reason in the source. A command
# that is not listed, gives no reason or stands at another declaration fails,
# and so do a listed one that is gone and any .swiftlint.yml. SwiftLint itself
# fails a command that no longer hides anything.
emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly swiftlint=${1:-swiftlint}
cd "$(git rev-parse --show-toplevel)"

listing=$(git ls-files -z --cached --others --exclude-standard) || exit 1
files=() configs=()
for f in ${(0)listing}; do
  [[ -e $f ]] || continue   # deleted in the work tree
  case ${(L)f} in
    *.swift) files+=$f ;;
    .swiftlint*.yml|*/.swiftlint*.yml) configs+=$f ;;
  esac
done
if (( ${#configs} )); then
  print -u2 -- "check_swiftlint: the default rules apply, without a configuration: $configs"
  exit 1
fi
if (( ! ${#files} )); then
  print -u2 -- 'check_swiftlint: no Swift files'
  exit 1
fi

# One line per command: the file, the command and, for `next`, its declaration.
found=$(awk '
  function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
  FNR == 1 { if (held != "") print held; held = "" }
  held != "" { print held " | " trim($0); held = "" }
  tolower($0) ~ /swiftlint:/ {
    command = $0
    sub(/^.*[sS][wW][iI][fF][tT][lL][iI][nN][tT]:/, "", command)
    reason = index(command, " - ")
    if (reason == 0 || trim(substr(command, reason + 3)) == "") command = command " (no reason)"
    else command = substr(command, 1, reason - 1)
    line = FILENAME " | " trim(command)
    if (command ~ /^disable:next /) held = line; else print line
  }
  END { if (held != "") print held }
' "${(@)files/#/./}" | sed 's|^\./||' | LC_ALL=C sort) || exit 1
listed=$(sed -e '/^#/d' -e '/^$/d' tools/swiftlint_exceptions.txt | LC_ALL=C sort) || exit 1
if [[ $found != $listed ]]; then
  print -u2 -- 'check_swiftlint: the swiftlint: commands differ from tools/swiftlint_exceptions.txt (<: listed, >: in the source)'
  diff <(print -r -- $listed) <(print -r -- $found) >&2 || true
  exit 1
fi

$swiftlint lint --strict --quiet --no-cache -- $files
