// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SPLIT_MARK_H_
#define MOZC_MAC_SPLIT_MARK_H_

#import <Foundation/Foundation.h>
#include <string.h>

// These exclusions predate the Swift controller. An unknown bundle (failed
// query) is not an application with restricted access. Stop preparation.
static inline BOOL TitiqCanSelect(const char *bundle) {
  // selectedRange can crash Office.
  return strcmp(bundle, "com.microsoft.Excel") && strcmp(bundle, "com.microsoft.Powerpoint") &&
         strcmp(bundle, "com.microsoft.Word");
}

static inline BOOL TitiqCanRead(const char *bundle) {
  // attributedSubstringFromRange can stall Evernote.
  return strcmp(bundle, "com.evernote.Evernote") != 0;
}

static inline BOOL TitiqCanSwitchMode(const char *bundle) {
  // Word can enter direct input when asked for half-width ASCII.
  return strcmp(bundle, "com.microsoft.Word") != 0;
}

// Match the exact tool IDs generated with MACOS_BUNDLE_ID_PREFIX.
static inline BOOL TitiqSuppressesLiveConversion(const char *bundle, const char *prefix) {
  const size_t n = strlen(prefix);
  if (strncmp(bundle, prefix, n) != 0) return NO;
  const char *suffix = bundle + n;
  return strcmp(suffix, ".Tool.DictionaryCostInspector") == 0 ||
         strcmp(suffix, ".Tool.DictionaryTool") == 0 ||
         strcmp(suffix, ".Tool.WordRegisterDialog") == 0;
}

typedef struct {
  BOOL secure;
  BOOL canSelect;
  BOOL canRead;
} TitiqSplitAccess;

static inline TitiqSplitAccess TitiqSplitAccessForField(BOOL secure, BOOL canSelect, BOOL canRead) {
  const TitiqSplitAccess access = {secure, canSelect, canRead};
  return access;
}

typedef NS_ENUM(NSInteger, TitiqSplitPath) {
  TitiqSplitPathBlocked,
  TitiqSplitPathLocated,
  TitiqSplitPathCaret,
  TitiqSplitPathImplicit,
};

// The reply determines edit identity. Only the original field and current
// protection determine which evidence is available for the second write.
static inline TitiqSplitPath TitiqSplitPathForWrite(TitiqSplitAccess access, BOOL currentSecure) {
  if (access.secure != currentSecure) return TitiqSplitPathBlocked;
  if (access.secure || !access.canSelect) return TitiqSplitPathImplicit;
  return access.canRead ? TitiqSplitPathLocated : TitiqSplitPathCaret;
}

static inline BOOL TitiqSplitUsesImmediate(TitiqSplitPath path) {
  return path == TitiqSplitPathImplicit || path == TitiqSplitPathCaret;
}

typedef NS_ENUM(NSInteger, TitiqMarkReport) {
  TitiqMarkReportEnded,
  TitiqMarkReportHidden,
  TitiqMarkReportOther,
};

static inline TitiqMarkReport TitiqSplitReport(NSRange raw) {
  if (raw.length == 0 && raw.location <= NSNotFound) return TitiqMarkReportEnded;
  if (raw.location == NSNotFound && raw.length == NSNotFound) return TitiqMarkReportHidden;
  return TitiqMarkReportOther;
}

// Hidden is not proof that a mark ended. Only the immediate continuation
// in an originally restricted field can proceed without such proof.
static inline BOOL TitiqSplitAllowsImmediate(TitiqSplitPath path, NSRange reportedMark,
                                            NSRange expectedCaret, NSRange actualSelection) {
  if (TitiqSplitReport(reportedMark) == TitiqMarkReportOther) return NO;
  if (path == TitiqSplitPathImplicit) return YES;
  return path == TitiqSplitPathCaret && expectedCaret.location < NSNotFound &&
         expectedCaret.length == 0 && NSEqualRanges(expectedCaret, actualSelection);
}

// A visible mark that moved or shrank cannot be replaced implicitly.
// A report at the old end needs independent evidence to locate the suffix.
typedef NS_ENUM(NSInteger, TitiqSplitPosition) {
  TitiqSplitPositionConflict,
  TitiqSplitPositionAtStart,
  TitiqSplitPositionAtEnd,
};

static inline TitiqSplitPosition TitiqSplitPositionOfMark(NSRange original, NSRange reported) {
  if (original.location >= NSNotFound || !original.length ||
      original.length >= NSNotFound - original.location ||
      original.length != reported.length || reported.location >= NSNotFound ||
      reported.length >= NSNotFound - reported.location) return TitiqSplitPositionConflict;
  if (reported.location == original.location) return TitiqSplitPositionAtStart;
  return reported.location == NSMaxRange(original) ? TitiqSplitPositionAtEnd
                                                  : TitiqSplitPositionConflict;
}

static inline BOOL TitiqSplitCanLocateMark(NSRange original, NSRange reported, BOOL canVerifyEnd) {
  const TitiqSplitPosition position = TitiqSplitPositionOfMark(original, reported);
  return position == TitiqSplitPositionAtStart || (canVerifyEnd && position == TitiqSplitPositionAtEnd);
}

typedef NS_ENUM(NSInteger, TitiqSplitOrigin) {
  TitiqSplitOriginUnknown,
  TitiqSplitOriginExact,
  TitiqSplitOriginVerifiedEnd,
};

static inline TitiqSplitOrigin TitiqSplitOriginForWrite(NSRange original, NSRange reported,
                                                       NSRange replacement, BOOL verifiedAnchor) {
  const BOOL explicitMark = verifiedAnchor && NSEqualRanges(original, replacement);
  if (!explicitMark && (replacement.location != NSNotFound || replacement.length != 0)) {
    return TitiqSplitOriginUnknown;
  }
  if (!TitiqSplitCanLocateMark(original, reported, explicitMark)) return TitiqSplitOriginUnknown;
  return reported.location == original.location ? TitiqSplitOriginExact : TitiqSplitOriginVerifiedEnd;
}

static inline BOOL TitiqSplitMarkEnded(NSRange reported, TitiqSplitOrigin origin) {
  const TitiqMarkReport report = TitiqSplitReport(reported);
  return report == TitiqMarkReportEnded ||
         (report == TitiqMarkReportHidden && origin != TitiqSplitOriginUnknown);
}

#endif  // MOZC_MAC_SPLIT_MARK_H_
