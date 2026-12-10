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

#ifndef MOZC_SESSION_ZENZ_PROPER_NOUN_PROTECTION_H_
#define MOZC_SESSION_ZENZ_PROPER_NOUN_PROTECTION_H_

#include <string>
#include <vector>

#include "absl/strings/string_view.h"

namespace mozc::session {

// Whether Zenz's check keeps the system dictionary's place names as Mozc
// chose them. A verified personal full name is kept either way.
inline constexpr bool kProtectSystemGeographicNames = false;

// Whether a proper noun made of `token_readings` is kept: false when every
// token is an ambiguous common reading.
bool ShouldProtectSystemProperNounReadings(
    const std::vector<std::string>& token_readings);

// Whether Zenz's check keeps the system proper noun `surface` (`reading`)
// that Mozc selected.
bool ShouldProtectSelectedSystemProperNoun(
    absl::string_view reading, absl::string_view surface,
    const std::vector<std::string>& token_readings,
    bool verified_personal_full_name);

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_PROPER_NOUN_PROTECTION_H_
