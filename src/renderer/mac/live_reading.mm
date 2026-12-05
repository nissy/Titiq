// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "renderer/mac/live_reading.h"

namespace mozc::renderer::mac {
namespace {
using Segment = commands::Preedit::Segment;

bool IsCorrected(const Segment& segment) {
  return segment.has_corrected_reading() && !segment.is_pending_roman() && !segment.key().empty() &&
         !segment.corrected_reading().empty() && segment.key() != segment.corrected_reading() &&
         (segment.reading_correction_type() == commands::TYPING_CORRECTION ||
          segment.reading_correction_type() == commands::SPELLING_CORRECTION);
}

// A Zenz result carries a correction only where it kept the corrected surface.
bool ShowCorrections(const commands::Output& output) {
  return output.live_conversion() && !output.candidate_window().has_focused_index();
}

NSString* ToNSString(const std::string& text) {
  return [[NSString alloc] initWithBytes:text.data()
                                  length:text.size()
                                encoding:NSUTF8StringEncoding];
}

// Work in composed characters so that a shared half of a surrogate pair or a
// combining mark can never become a displayed difference.
void TrimMatchingEnds(NSString* input, NSString* corrected, NSRange& a, NSRange& b) {
  for (const bool backwards : {false, true}) {
    while (a.length && b.length) {
      const auto x = [input
          rangeOfComposedCharacterSequenceAtIndex:backwards ? NSMaxRange(a) - 1 : a.location];
      const auto y = [corrected
          rangeOfComposedCharacterSequenceAtIndex:backwards ? NSMaxRange(b) - 1 : b.location];
      if (![[input substringWithRange:x] isEqualToString:[corrected substringWithRange:y]]) break;
      a.length -= x.length;
      b.length -= y.length;
      if (!backwards) {
        a.location += x.length;
        b.location += y.length;
      }
    }
  }
}

// Preserve equal characters inside separated edits (e.g. ばんか / まんげ).
// Common prefixes and suffixes have already been removed. A transposition
// changes both positions, even when the same two kana occur on both sides.
NSArray<NSString*>* Graphemes(NSString* text, NSRange range) {
  NSMutableArray<NSString*>* result = [NSMutableArray array];
  [text enumerateSubstringsInRange:range
                           options:NSStringEnumerationByComposedCharacterSequences
                        usingBlock:^(NSString* part, NSRange, NSRange, BOOL*) {
                          [result addObject:part];
                        }];
  return result;
}

// Appends `input` to `ruby` with each edit shown in proofreading style: the
// mistyped kana are struck out and the corrected kana follow them.
void AppendCorrection(NSString* input, NSRange a, NSString* corrected, NSRange b,
                      NSMutableString* ruby, LiveReading& result) {
  const auto strike = [&](NSString* text) {
    if (!text.length) return;
    result.highlights.push_back(NSMakeRange(ruby.length, text.length));
    [ruby appendString:text];
  };
  const auto insert = [&](NSString* text) {
    if (!text.length) return;
    result.insertions.push_back(NSMakeRange(ruby.length, text.length));
    [ruby appendString:text];
  };
  [ruby appendString:[input substringToIndex:a.location]];
  NSArray<NSString*>* from = Graphemes(input, a);
  NSArray<NSString*>* to = Graphemes(corrected, b);
  if (from.count > 1 && from.count == to.count) {
    // Keep equal kana between separated edits (ばんか / まんげ).
    NSMutableString* struck = [NSMutableString string];
    NSMutableString* fixed = [NSMutableString string];
    for (NSUInteger i = 0; i <= from.count; ++i) {
      if (i < from.count && ![from[i] isEqualToString:to[i]]) {
        [struck appendString:from[i]];
        [fixed appendString:to[i]];
        continue;
      }
      strike(struck);
      insert(fixed);
      [struck setString:@""];
      [fixed setString:@""];
      if (i < from.count) [ruby appendString:from[i]];
    }
  } else {
    strike([input substringWithRange:a]);
    insert([corrected substringWithRange:b]);
  }
  [ruby appendString:[input substringFromIndex:NSMaxRange(a)]];
}
}  // namespace

LiveReading BuildLiveReading(const commands::Output& output) {
  LiveReading result;
  if (!output.live_conversion() && !output.pre_live_conversion_reading()) return result;
  const bool show = ShowCorrections(output);
  NSMutableString* ruby = [NSMutableString string];
  for (const auto& segment : output.preedit().segment()) {
    const auto& key = segment.key().empty() ? segment.value() : segment.key();
    NSString* input = ToNSString(key);
    if (!show || !IsCorrected(segment)) {
      [ruby appendString:input];
      continue;
    }
    NSString* corrected = ToNSString(segment.corrected_reading());
    NSRange a = NSMakeRange(0, input.length);
    NSRange b = NSMakeRange(0, corrected.length);
    TrimMatchingEnds(input, corrected, a, b);
    AppendCorrection(input, a, corrected, b, ruby, result);
  }
  result.text = ruby.UTF8String;
  return result;
}
}  // namespace mozc::renderer::mac
