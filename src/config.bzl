# Copyright 2010-2021, Google Inc.
# All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are
# met:
#
#     * Redistributions of source code must retain the above copyright
# notice, this list of conditions and the following disclaimer.
#     * Redistributions in binary form must reproduce the above
# copyright notice, this list of conditions and the following disclaimer
# in the documentation and/or other materials provided with the
# distribution.
#     * Neither the name of Google Inc. nor the names of its
# contributors may be used to endorse or promote products derived from
# this software without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
# "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
# LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
# A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
# OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
# SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
# LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
# DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
# THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
# (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
# OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

# Tips: the following git command makes git assume this file unchanged.
# % git update-index --assume-unchanged config.bzl
#
# The following command reverts it.
# % git update-index --no-assume-unchanged config.bzl

BRANDING = "Mozc"

BAZEL_TOOLS_PREFIX = "@bazel_tools"

# Mozcot's own macOS names. Everything that names the installed product (the
# app and its helpers, bundle and input source IDs, launchd and Mach service
# names, the profile and log folders, the package and its receipt, the
# uninstaller) is made from these three, so that Mozcot never shares a name
# with Mozc, Mozkey or Google Japanese Input. BRANDING above stays "Mozc": it
# selects the OSS build, not the name of the product.
MACOS_PRODUCT_NAME = "Mozcot"
MACOS_BUNDLE_ID_PREFIX = "io.github.nissy.inputmethod.Mozcot"
MACOS_PKG_ID = "io.github.nissy.pkg.Mozcot"
MACOS_MIN_OS_VER = "12.0"

# identity for codesign. The value passed to the --sign option of the codesign command.
#
# pseudo identity for local development
# '-' means pseudo identity.
# https://github.com/bazelbuild/rules_apple/blob/3.5.1/apple/internal/codesigning_support.bzl#L42
# https://developer.apple.com/documentation/security/seccodesignatureflags/1397793-adhoc
MACOS_CODESIGN_IDENTITY_PSEUDO = "-"

# identity for continuous testing build
MACOS_CODESIGN_IDENTITY_TESTING = MACOS_CODESIGN_IDENTITY_PSEUDO

# identity for external release build
# Not written here: `--define MOZCOT_CODESIGN_IDENTITY=...` gives it, together
# with `--define CODESIGN=release` (see tools/release/macos_sign_notarize.zsh).
MACOS_CODESIGN_IDENTITY_RELEASE = "$(MOZCOT_CODESIGN_IDENTITY)"

# identity for installer codesign
MACOS_CODESIGN_IDENTITY_INSTALLER_TESTING = MACOS_CODESIGN_IDENTITY_PSEUDO

# `--define MOZCOT_INSTALLER_IDENTITY=...`, as above.
MACOS_CODESIGN_IDENTITY_INSTALLER_RELEASE = "$(MOZCOT_INSTALLER_IDENTITY)"

# keychain for installer codesign
MACOS_KEYCHAIN_INSTALLER_TESTING = ""
MACOS_KEYCHAIN_INSTALLER_RELEASE = "login.keychain-db"
