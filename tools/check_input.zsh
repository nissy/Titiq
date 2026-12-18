#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

emulate -L zsh
setopt err_exit no_unset pipe_fail extended_glob
readonly here=${0:A:h}
cd "$here/../src/mac/swift_input"

# Use the parser shipped with the active Xcode. No package resolution.
compiler=$(xcrun --find swiftc)
host=${compiler:h:h}/lib/swift/host
xcrun swift -I "$host" -L "$host" -lSwiftSyntax -lSwiftParser \
  "$here/check_input.swift" **/*.swift~tests/*

# Clang's raw tokens include inactive branches but exclude identifiers
# inside comments and strings. Do not preprocess the SDK or generated headers.
xcrun clang -x objective-c++ -Xclang -dump-raw-tokens -fsyntax-only \
  **/*.(h|hpp|m|mm|c|cc|cpp)~tests/* 2>&1 | awk -F"'" '
  BEGIN {
    split("TitiqInsertText TitiqSetMarkedText TitiqReadText", bridge, " ")
    split("insertText setMarkedText stringFromRange", sdk, " ")
    for (i in bridge) {
      check[bridge[i]] = 1
      expected[bridge[i], "HostCalls.h"] = expected[bridge[i], "HostCalls.mm"] = 1
    }
    for (i in sdk) {
      check[sdk[i]] = 1
      expected[sdk[i], "HostCalls.mm"] = 1
    }
    check["unmarkText"] = check["attributedSubstringFromRange"] = 1
  }
  /^raw_identifier / && $2 in check {
    split($NF, loc, /Loc=<|:/)
    if (--expected[$2, loc[2]] < 0) {
      print loc[2] ":" loc[3] ": error: extra document access via " $2
      failed = 1
    }
  }
  END {
    for (key in expected) if (expected[key] > 0) {
      split(key, parts, SUBSEP)
      print parts[2] ": error: missing checked entry point for " parts[1]
      failed = 1
    }
    exit failed
  }'
