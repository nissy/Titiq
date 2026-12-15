// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include <sysexits.h>

int main() {
  // This manual packaging candidate has no release peer policy, XPC listener,
  // conversion engine, or data channel. Do not start service or profile work.
  return EX_UNAVAILABLE;
}
