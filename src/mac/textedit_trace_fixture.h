// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_TEXTEDIT_TRACE_FIXTURE_H_
#define MOZC_MAC_TEXTEDIT_TRACE_FIXTURE_H_

#import <Foundation/Foundation.h>

#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

// TextEdit, 2026-12-17. The SDK traces contain ranges in UTF-16, not
// strings. The text below is synthetic input for the four VM scenarios.
typedef struct {
  const char *converted;
  const char *prefix;
  const char *suffix;
  const char *finalSuffix;
  bool live;
  bool restored;
  bool newInput;
  NSRange markBefore;
  NSRange selectionBefore;
  NSRange replacement;
  NSRange markAfter;
  NSRange selectionAfter;
} TitiqTextEditTrace;

static inline TitiqTextEditTrace TitiqSegmentTrace(void) {
  const TitiqTextEditTrace row = {
      "今日はいい天気", "今日は", "いい天気", "いい天気", true, false, false,
      {0, 7}, {0, 3}, {NSNotFound, 0}, {NSNotFound, NSNotFound}, {3, 0}};
  return row;
}

static inline TitiqTextEditTrace TitiqContinueTrace(void) {
  const TitiqTextEditTrace row = {
      "今日は", "今日は", "い", "い", false, false, true,
      {0, 3}, {0, 3}, {NSNotFound, 0}, {NSNotFound, NSNotFound}, {3, 0}};
  return row;
}

static inline TitiqTextEditTrace TitiqUndoTrace(void) {
  const TitiqTextEditTrace row = {
      "日本", "日本", "h", "は", false, true, true,
      {2, 2}, {0, 2}, {0, 2}, {NSNotFound, NSNotFound}, {2, 0}};
  return row;
}

static inline TitiqTextEditTrace TitiqReturnFieldTrace(void) {
  const TitiqTextEditTrace row = {
      "日本", "日本", "い", "い", false, false, true,
      {0, 2}, {0, 2}, {0, 2}, {NSNotFound, NSNotFound}, {2, 0}};
  return row;
}

// The control changes only the SDK's report, not the document's mark.
static inline TitiqTextEditTrace TitiqControlTrace(TitiqTextEditTrace row) {
  row.markAfter = NSMakeRange(NSNotFound, 0);
  return row;
}

NS_ASSUME_NONNULL_END

#endif  // MOZC_MAC_TEXTEDIT_TRACE_FIXTURE_H_
