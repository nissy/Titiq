// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SPLIT_MARK_H_
#define MOZC_MAC_SPLIT_MARK_H_

#import <Foundation/Foundation.h>

// A receipt for one located insertion. Never infer the original span from
// the report at the end caret. That case requires an independently checked,
// explicit replacement at the recorded start.
typedef NS_ENUM(NSInteger, TitiqSplitOrigin) {
  TitiqSplitOriginUnknown,
  TitiqSplitOriginExact,
  TitiqSplitOriginVerifiedEnd,
};

static inline TitiqSplitOrigin TitiqSplitOriginForWrite(NSRange original, NSRange reported,
                                                      NSRange replacement, BOOL verifiedAnchor) {
  if (original.location >= NSNotFound || !original.length ||
      original.length >= NSNotFound - original.location ||
      original.length != reported.length || reported.location >= NSNotFound ||
      reported.length >= NSNotFound - reported.location) return TitiqSplitOriginUnknown;
  const BOOL explicitMark = verifiedAnchor && NSEqualRanges(original, replacement);
  if (!explicitMark && (replacement.location != NSNotFound || replacement.length != 0)) {
    return TitiqSplitOriginUnknown;
  }
  if (reported.location == original.location) return TitiqSplitOriginExact;
  if (explicitMark && reported.location == NSMaxRange(original)) return TitiqSplitOriginVerifiedEnd;
  return TitiqSplitOriginUnknown;
}

// Only the immediate suffix can use the transition. The caller also checks
// ownership, protection, the committed text, length and final caret.
static inline BOOL TitiqSplitMarkEnded(NSRange reported, TitiqSplitOrigin origin) {
  if (reported.length == 0) return reported.location <= NSNotFound;
  return origin != TitiqSplitOriginUnknown &&
         reported.location == NSNotFound && reported.length == NSNotFound;
}

#endif  // MOZC_MAC_SPLIT_MARK_H_
