// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "renderer/mac/live_reading.h"

#include <utility>

namespace mozc::renderer::mac {
NSString* const kReadingFocusAttributeName = @"TitiqReadingFocus";
NSString* const kReadingCorrectionAttributeName = @"TitiqReadingCorrection";
NSString* const kCorrectionChangeAttributeName = @"TitiqCorrectionChange";
NSString* const kReadingDividerAttributeName = @"TitiqReadingDivider";

void EnumerateReadingDividers(NSAttributedString* text,
                              void (^visit)(id color, NSUInteger offset)) {
  // Foundation groups adjacent marks of the same color. Each composed
  // character in that run starts a segment, even when it spans several units.
  [text enumerateAttribute:kReadingDividerAttributeName
                   inRange:NSMakeRange(0, text.length)
                   options:0
                usingBlock:^(id color, NSRange range, BOOL*) {
                  if (!color) return;
                  for (NSUInteger i = range.location; i < NSMaxRange(range);) {
                    const NSRange unit = [text.string rangeOfComposedCharacterSequenceAtIndex:i];
                    if (unit.location == i && i > 0) visit(color, i);
                    i = NSMaxRange(unit);
                  }
                }];
}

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

void AddHighlights(NSString* input, NSRange a, NSString* corrected, NSRange b, NSUInteger offset,
                   std::vector<NSRange>& highlights) {
  const NSUInteger base = offset + a.location;
  if (!b.length || a.length == 1) {
    highlights.push_back(NSMakeRange(base, a.length));
    return;
  }
  NSArray<NSString*>* from = Graphemes(input, a);
  NSArray<NSString*>* to = Graphemes(corrected, b);
  NSMutableIndexSet* changed = [NSMutableIndexSet indexSet];
  if (from.count == to.count) {
    for (NSUInteger i = 0; i < from.count; ++i) {
      if (![from[i] isEqualToString:to[i]]) [changed addIndex:i];
    }
  } else {
    for (NSOrderedCollectionChange<NSString*>* removal in [to differenceFromArray:from].removals) {
      [changed addIndex:removal.index];
    }
  }
  NSUInteger location = base;
  for (NSUInteger i = 0; i < from.count; ++i) {
    const NSUInteger length = from[i].length;
    if ([changed containsIndex:i]) {
      if (!highlights.empty() && NSMaxRange(highlights.back()) == location) {
        highlights.back().length += length;
      } else {
        highlights.push_back(NSMakeRange(location, length));
      }
    }
    location += length;
  }
}

}  // namespace

const Segment* ActiveLiveCorrection(const commands::Output& output) {
  const int count = output.preedit().segment_size();
  if (!count || !ShowCorrections(output)) return nullptr;
  const auto& last = output.preedit().segment(count - 1);
  return IsCorrected(last) && !last.shows_corrected_reading() ? &last : nullptr;
}

LiveReading BuildLiveReading(const commands::Output& output) {
  LiveReading result;
  if (!output.live_conversion() && !output.pre_live_conversion_reading()) return result;
  const bool show = ShowCorrections(output);
  const auto* active = ActiveLiveCorrection(output);
  size_t counted_bytes = 0;
  NSUInteger counted_units = 0;
  // The segments of live conversion are divided as they are after Space,
  // except the last one, which is still being typed: the next key may extend
  // it or split it, so no line is drawn before it. Unresolved roman at the
  // end ("k") and what was typed after the last conversion
  // (live_conversion_pending: the last segment before that roman) are not
  // segments yet: they belong to that last one. Lines are only added behind
  // what is being typed.
  const int count = output.preedit().segment_size();
  int tail = count;
  while (tail > 0 && output.preedit().segment(tail - 1).is_pending_roman()) --tail;
  if (output.live_conversion_pending() && tail > 0) --tail;
  const int last = tail - 1;
  std::vector<NSUInteger> starts;
  NSUInteger units = 0;
  int index = 0;
  for (const auto& segment : output.preedit().segment()) {
    const bool corrected_shown = show && segment.shows_corrected_reading() && IsCorrected(segment);
    const auto& key = corrected_shown         ? segment.corrected_reading()
                      : segment.key().empty() ? segment.value()
                                              : segment.key();
    const NSUInteger length = ToNSString(key).length;
    if (units != 0 && length != 0 && index < last) starts.push_back(units);
    units += length;
    ++index;
    if (show && IsCorrected(segment)) {
      NSString* input = ToNSString(key);
      // What it is compared with: the one of the two readings not shown.
      NSString* corrected =
          ToNSString(corrected_shown ? segment.key() : segment.corrected_reading());
      NSRange a = NSMakeRange(0, input.length);
      NSRange b = NSMakeRange(0, corrected.length);
      TrimMatchingEnds(input, corrected, a, b);
      if (a.length != 0) {
        // Convert only prefixes preceding a highlight, once per byte.
        NSString* prefix = [[NSString alloc] initWithBytes:result.text.data() + counted_bytes
                                                    length:result.text.size() - counted_bytes
                                                  encoding:NSUTF8StringEncoding];
        counted_units += prefix.length;
        counted_bytes = result.text.size();
        AddHighlights(input, a, corrected, b, counted_units, result.highlights);
      }
      if (&segment == active) {
        // "もしかして ふんいき": the word as corrected, as the candidates name
        // it without live conversion, with the changed kana marked.
        NSString* kind = segment.reading_correction_type() == commands::TYPING_CORRECTION
                             ? @"打ち間違い"
                             : @"もしかして";
        NSMutableAttributedString* detail = [[NSMutableAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@ %@", kind, corrected]];
        if (b.length != 0) {
          std::vector<NSRange> changes;
          AddHighlights(corrected, b, input, a, kind.length + 1, changes);
          for (const NSRange& change : changes) {
            [detail addAttribute:kCorrectionChangeAttributeName value:@YES range:change];
          }
        }
        result.detail = detail;
      }
    }
    result.text.append(key);
  }
  if (output.live_conversion() && !output.retry_whole_text()) {
    result.boundaries = std::move(starts);
  }
  return result;
}

LiveReading BuildConversionReading(const commands::Output& output) {
  LiveReading result;
  const bool segmented = output.preedit().segment_size() > 1;
  std::vector<NSUInteger> starts;
  NSUInteger units = 0;
  for (const auto& segment : output.preedit().segment()) {
    const auto& key = segment.key().empty() ? segment.value() : segment.key();
    const NSUInteger length = ToNSString(key).length;
    if (segmented && segment.annotation() == commands::Preedit::Segment::HIGHLIGHT) {
      result.focus = NSMakeRange(units, length);
    }
    if (units != 0 && length != 0) starts.push_back(units);
    units += length;
    result.text.append(key);
  }
  if (result.focus.location != NSNotFound) result.boundaries = std::move(starts);
  return result;
}
}  // namespace mozc::renderer::mac
