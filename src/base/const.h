// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#ifndef MOZC_BASE_CONST_H_
#define MOZC_BASE_CONST_H_

#include "base/mac_branding.h"  // IWYU pragma: export

namespace mozc {
#ifdef GOOGLE_JAPANESE_INPUT_BUILD
inline constexpr char kProductNameInEnglish[] = "Google Japanese Input";
#define kProductPrefix "GoogleJapaneseInput"
#else  // GOOGLE_JAPANESE_INPUT_BUILD
// Mozcot's name, from config.bzl (MACOS_PRODUCT_NAME). On macOS it names the
// app, its helpers and the profile, log and cache folders, so that Mozcot
// shares none of them with Mozc or Mozkey.
inline constexpr char kProductNameInEnglish[] = MOZCOT_MAC_PRODUCT_NAME;
#define kProductPrefix MOZCOT_MAC_PRODUCT_NAME
#endif  // GOOGLE_JAPANESE_INPUT_BUILD

#ifdef GOOGLE_JAPANESE_INPUT_BUILD
inline constexpr char kVersionRewriterVersionPrefix[] = kProductPrefix "-";
#else   // GOOGLE_JAPANESE_INPUT_BUILD
// The version candidate of "ばーじょん" keeps its "Mozc-" for now: renaming
// it is a change of what is shown, decided apart from the product names.
inline constexpr char kVersionRewriterVersionPrefix[] = "Mozc-";
#endif  // GOOGLE_JAPANESE_INPUT_BUILD

// MOZCOT_VERIFY_INSTANCE (--define=MOZCOT_VERIFY_INSTANCE=1) is set only for
// the pre-install checkers in tools/mozcot_verify.  On macOS the profile and
// log folders take kMacInstanceName instead of "Mozcot", and the Zenz and
// dictionary cost sockets move too, so the checkers share nothing with the
// installed IME.  See docs/mozcot_verification.md.
#if defined(__APPLE__) && defined(MOZCOT_VERIFY_INSTANCE)
#ifdef GOOGLE_JAPANESE_INPUT_BUILD
#error MOZCOT_VERIFY_INSTANCE is only for the OSS Mozcot build.
#endif  // GOOGLE_JAPANESE_INPUT_BUILD
#define kMacInstanceName "MozcVerify"
#else  // __APPLE__ && MOZCOT_VERIFY_INSTANCE
#define kMacInstanceName kProductPrefix
#endif  // __APPLE__ && MOZCOT_VERIFY_INSTANCE

#if defined(__APPLE__)
inline constexpr char kMozcServerName[] = kProductPrefix "Converter.app";
inline constexpr char kMozcRenderer[] = kProductPrefix "Renderer.app";
inline constexpr char kMozcTool[] = kProductPrefix "Tool.app";
#ifdef GOOGLE_JAPANESE_INPUT_BUILD
inline constexpr char kEventPathPrefix[] = "GoogleJapaneseInput.event.";
#else   // GOOGLE_JAPANESE_INPUT_BUILD
inline constexpr char kEventPathPrefix[] = MOZCOT_MAC_PRODUCT_NAME ".event.";
#endif  // GOOGLE_JAPANESE_INPUT_BUILD
#else   // __linux__ including __ANDROID__
inline constexpr char kMozcServerName[] = "mozc_server";
inline constexpr char kMozcRenderer[] = "mozc_renderer";
// Keep Android/ChromeOS and the other platforms' event names unchanged.
#if defined(__linux__) && !defined(__ANDROID__) && !defined(OS_CHROMEOS)
inline constexpr char kEventPathPrefix[] = "mozcot.event.";
#else
inline constexpr char kEventPathPrefix[] = "mozc.event.";
#endif  // Linux Mozcot
inline constexpr char kMozcTool[] = "mozc_tool";
#endif  // __APPLE__, or else

inline constexpr char kWordRegisterEnvironmentName[] =
    "default_entry_of_word_register";
inline constexpr char kWordRegisterEnvironmentReadingName[] =
    "default_reading_entry_of_word_register";
}  // namespace mozc

#endif  // MOZC_BASE_CONST_H_
