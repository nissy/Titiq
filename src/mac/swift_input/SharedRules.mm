// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/SharedRules.h"

#include <string>

#include "base/mac/mac_util.h"
#include "base/mac_branding.h"
#include "mac/zenz_context_acquisition.h"

NSString *TitiqBundlePrefix(void) { return @TITIQ_MAC_BUNDLE_ID_PREFIX; }

BOOL TitiqSuppressSuggestion(void) {
#ifdef TITIQ_VERIFY_INSTANCE
  // The offscreen editor owns the field, never the foreground app.
  return NO;
#else
  std::string name, owner;
  return mozc::MacUtil::GetFrontmostWindowNameAndOwner(&name, &owner) &&
         mozc::MacUtil::IsSuppressSuggestionWindow(name, owner);
#endif
}

NSArray<NSValue *> *TitiqPrecedingReads(NSUInteger position, uint32_t correctionLength) {
  NSMutableArray<NSValue *> *reads = [NSMutableArray array];
  const size_t limit = mozc::mac::GetPrecedingReadUtf16Units(correctionLength);
  for (const auto &read : mozc::mac::PlanPrecedingReads(position, limit)) {
    [reads addObject:[NSValue valueWithRange:NSMakeRange(read.location, read.length)]];
  }
  return [reads copy];
}

NSUInteger TitiqOrdinaryContextLimit(void) { return mozc::mac::kMozcPrecedingUtf16Units; }
