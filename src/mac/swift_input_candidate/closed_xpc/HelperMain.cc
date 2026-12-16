// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include <sysexits.h>

#if defined(TITIQ_CLOSED_HELPER_LISTENER) && defined(TITIQ_CLOSED_RELEASE_TEAM)
#include <string_view>

namespace mozc::client {
__attribute__((visibility("hidden")))
int RunClosedHelperListener(std::string_view outer_id, std::string_view pinned_team);
}  // namespace mozc::client

#define TITIQ_QUOTE_VALUE_IMPL(value) #value
#define TITIQ_QUOTE_VALUE(value) TITIQ_QUOTE_VALUE_IMPL(value)
#endif

int main() {
#if defined(TITIQ_CLOSED_HELPER_LISTENER) && defined(TITIQ_CLOSED_RELEASE_TEAM)
  return mozc::client::RunClosedHelperListener(
      TITIQ_QUOTE_VALUE(TITIQ_CLOSED_CONTAINER_ID),
      TITIQ_QUOTE_VALUE(TITIQ_CLOSED_RELEASE_TEAM));
#else
  return EX_UNAVAILABLE;
#endif
}
