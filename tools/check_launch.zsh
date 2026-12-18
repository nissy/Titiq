#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #282: in the IME, the settings app, the LiveEditor and their tests, only the
# launcher in base/mac/mac_process.mm opens anything through Launch Services.
# A direct call elsewhere would bypass "nothing opens until the process
# enables it" and could open the installed Titiq's tools from a test. The tool
# apps (gui/mac_tools) and the uninstaller open their own windows and links;
# their opens are outside this check.
#
# Only product entry points may enable launching: a test that enabled it
# would open the real thing for its whole process.

emulate -L zsh
setopt err_exit no_unset pipe_fail extended_glob
readonly here=${0:A:h}
cd "$here/../src"

readonly scope=(mac base/mac renderer/mac client)
files=() swift=()
for dir in $scope; do
  files+=($dir/**/*.(h|hpp|inc|m|mm|c|cc|cpp)~mac/Uninstaller/*(N))
  swift+=($dir/**/*.swift~mac/Uninstaller/*(N))
done
(( $#files > 100 && $#swift > 10 )) || { print -u2 "check_launch: too few files in scope"; exit 1; }

failed=0
# Swift has no raw token dump here. Any NSWorkspace in scope stops, on the
# strict side: it can be held in a variable and opened through later. SwiftUI
# opens without naming it, through Link and the openURL environment value.
for f in $swift; do
  if grep -nE '(^|[^A-Za-z_])(NSWorkspace|Link|OpenURLAction)([^A-Za-z_]|$)|\.openURL([^A-Za-z_]|$)' $f; then
    print -u2 "$f: error: open things through MacProcess (#282)"
    failed=1
  fi
done

# The entry points that enable launching, and who may call them.
allowed() {
  local name=$1; shift
  local include=(--include='*.'{h,hpp,inc,m,mm,c,cc,cpp,swift})
  local hits=(${(f)"$(cd .. && grep -rlE $include "(^|[^A-Za-z_])$name([^A-Za-z_]|$)" src || true)"})
  hits=(${hits:#})
  local extra=(${hits:|argv})
  if (( $#extra )); then
    print -u2 "error: only ${(j:, :)argv} may name $name (#282): ${(j:, :)extra}"
    failed=1
  fi
}
allowed EnableMacLaunching src/base/mac/mac_process.h src/base/mac/mac_process.mm \
  src/mac/main.mm src/mac/settings/SettingsBridge.mm src/gui/mac_tools/ToolRuntime.mm
allowed MKInitialize src/mac/settings/SettingsBridge.h src/mac/settings/SettingsBridge.mm \
  src/mac/settings/SettingsApp.swift
allowed MKStartTool src/gui/mac_tools/ToolRuntime.h src/gui/mac_tools/ToolRuntime.mm \
  src/gui/mac_tools/ToolUI.swift
# The Swift wrappers that call them: only the apps' own main.
allowed runTool src/gui/mac_tools/{ToolUI,About,Cost,Dictionary,PostInstall,Register}.swift
allowed SettingsApplication src/mac/settings/SettingsApp.swift

# Clang's raw tokens exclude identifiers inside comments and strings.
xcrun clang -x objective-c++ -Xclang -dump-raw-tokens -fsyntax-only $files 2>&1 | awk -F"'" '
  BEGIN {
    split("openURL openURLs openApplicationAtURL launchApplication launchApplicationAtURL launchAppWithBundleIdentifier openFile activateFileViewerSelectingURLs selectFile LSOpenCFURLRef LSOpenFromURLSpec LSOpenURLsWithRole LSOpenApplication", api, " ")
    for (i in api) check[api[i]] = 1
    expected["openURL", "base/mac/mac_process.mm"] = 1
    expected["openApplicationAtURL", "base/mac/mac_process.mm"] = 1
  }
  /^raw_identifier / && $2 in check {
    split($NF, loc, /Loc=<|:/)
    if (--expected[$2, loc[2]] < 0) {
      print loc[2] ":" loc[3] ": error: opens outside the process via " $2 " (use MacProcess, #282)"
      failed = 1
    }
  }
  END {
    for (key in expected) if (expected[key] > 0) {
      split(key, parts, SUBSEP)
      print parts[2] ": error: missing the launcher call " parts[1]
      failed = 1
    }
    exit failed
  }' || failed=1
exit $failed
