// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <stdbool.h>
#include <string.h>
#include <sys/sysctl.h>

// A local accidental-launch tripwire, not authentication of a guest.
static inline bool TQNativeFieldIsVirtualMac(void) {
  char model[128] = {0};
  const char prefix[] = "VirtualMac";
  size_t size = sizeof(model);
  return sysctlbyname("hw.model", model, &size, NULL, 0) == 0 &&
         size >= sizeof(prefix) - 1 && size <= sizeof(model) &&
         memcmp(model, prefix, sizeof(prefix) - 1) == 0;
}
