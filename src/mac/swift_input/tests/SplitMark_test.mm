// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// The rules of split_mark.h that the Swift input calls, as a truth table.

#import "mac/split_mark.h"

#include "testing/gunit.h"

namespace {

TEST(SplitMarkTest, ImmediatePermissionDependsOnOriginalCapabilities) {
  const NSRange none = NSMakeRange(NSNotFound, 0);
  const NSRange hidden = NSMakeRange(NSNotFound, NSNotFound);
  const NSRange caret = NSMakeRange(4, 0);
  const NSRange old = NSMakeRange(1, 3);
  for (BOOL canSelect : {YES, NO}) {
    for (BOOL canRead : {YES, NO}) {
      const TitiqSplitAccess normal{NO, canSelect, canRead};
      const TitiqSplitAccess secure{YES, canSelect, canRead};
      EXPECT_EQ(TitiqSplitPathForWrite(normal, NO),
                !canSelect ? TitiqSplitPathImplicit
                           : canRead ? TitiqSplitPathLocated : TitiqSplitPathCaret);
      EXPECT_EQ(TitiqSplitPathForWrite(secure, YES), TitiqSplitPathImplicit);
      EXPECT_EQ(TitiqSplitPathForWrite(normal, YES), TitiqSplitPathBlocked);
      EXPECT_EQ(TitiqSplitPathForWrite(secure, NO), TitiqSplitPathBlocked);
    }
  }
  for (BOOL canRead : {YES, NO}) {
    EXPECT_TRUE(TitiqSplitCanLocateMark(old, old, canRead));
    EXPECT_FALSE(TitiqSplitCanLocateMark(old, NSMakeRange(1, 2), canRead));
    EXPECT_FALSE(TitiqSplitCanLocateMark(old, NSMakeRange(2, 3), canRead));
    EXPECT_EQ(TitiqSplitCanLocateMark(old, NSMakeRange(4, 3), canRead), canRead);
  }
  for (NSRange ended : {none, hidden, caret}) {
    EXPECT_TRUE(TitiqSplitAllowsImmediate(TitiqSplitPathImplicit, ended, none, none));
    EXPECT_TRUE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, ended, caret, caret));
    EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathLocated, ended, caret, caret));
    EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathBlocked, ended, caret, caret));
  }
  for (TitiqSplitPath path : {TitiqSplitPathImplicit, TitiqSplitPathCaret}) {
    EXPECT_FALSE(TitiqSplitAllowsImmediate(path, old, caret, caret));
    EXPECT_FALSE(TitiqSplitAllowsImmediate(path, NSMakeRange(NSNotFound, 1), caret, caret));
  }
  for (NSRange invalid : {none, hidden, NSMakeRange(4, 1), NSMakeRange(5, 0)}) {
    EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, none, caret, invalid));
  }
  EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, none, none, none));
  EXPECT_FALSE(TitiqSplitAllowsImmediate(TitiqSplitPathCaret, none, old, old));
}

}  // namespace
