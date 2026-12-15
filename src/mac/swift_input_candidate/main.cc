// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include <sysexits.h>

int main() {
  // The artifact proves linking and packaging only. It never creates an
  // IMKServer, registers an input source, or contacts a converter.
  return EX_UNAVAILABLE;
}
