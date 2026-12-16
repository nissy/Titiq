// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SPLIT_MARK_H_
#define MOZC_MAC_SPLIT_MARK_H_

#import <Foundation/Foundation.h>

// Check the original SDK report before correcting an end-caret offset.
static inline BOOL TitiqExactSplitMark(NSRange reported, NSRange original) {
  return original.location < NSNotFound && original.length > 0 &&
         original.length < NSNotFound - original.location && NSEqualRanges(reported, original);
}

// Only for the unwritten suffix. A double sentinel is usable immediately
// after replacing that exact mark, never by itself or on a later retry.
// Callers still verify ownership, protection, text, length and the final caret.
static inline BOOL TitiqSplitMarkEnded(NSRange reported, BOOL replacedExactMark) {
  if (reported.length == 0) return reported.location <= NSNotFound;
  return replacedExactMark && reported.location == NSNotFound && reported.length == NSNotFound;
}

#endif  // MOZC_MAC_SPLIT_MARK_H_
