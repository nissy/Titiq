// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#import "mac/mozc_imk_input_controller.h"

#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <InputMethodKit/IMKInputController.h>
#import <InputMethodKit/IMKServer.h>

#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <functional>
#include <map>
#include <memory>
#include <new>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

#import "mac/KeyCodeMap.h"
#import "mac/renderer_receiver.h"
#import "mac/split_mark.h"
#import "mac/word_register_initial-Swift.h"
#include "mac/zenz_context_acquisition.h"

#include "absl/log/log.h"
#include "absl/strings/string_view.h"
#include "base/const.h"
#include "base/mac/mac_process.h"
#include "base/mac/mac_util.h"
#include "base/process.h"
#include "base/util.h"
#include "client/client.h"
#include "ipc/ipc.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "renderer/mac/live_reading.h"
#include "renderer/renderer_client.h"
#include "session/zenz_context_request.h"

using mozc::kProductNameInEnglish;
using mozc::MacProcess;
using mozc::commands::Capability;
using mozc::commands::CompositionMode;
using mozc::commands::KeyEvent;
using mozc::commands::Output;
using mozc::commands::Preedit;
using mozc::commands::RendererCommand;
using mozc::commands::SessionCommand;
using mozc::config::Config;
// less<> is necessary to compare between std::string and absl::string_view.
using SetOfString = std::set<std::string, std::less<>>;

@interface MozcImkInputController ()
- (void)cancelDelayedSessionCommand;
- (void)delayedInvokeSessionCommandFromTimer:(NSTimer *)timer;
- (void)dispatchSessionCommand:(const SessionCommand *)command client:(id)sender;
- (void)updatePresentation:(const Output *)output client:(id)sender;
- (uint64_t)updateComposedString:(const Preedit *)preedit
                  liveConversion:(bool)live_conversion
                       replacing:(NSRange)replacement
                      candidates:(const Output *)output
                    originalKeys:(NSString *)keys;
- (void)resetWritingDirection;
- (void)suspendRendererDiscardingUnwritten:(BOOL)discard;
- (void)cancelCandidateUpdate;
- (void)prepareCandidates:(const Output *)output;
- (void)scheduleCandidateUpdate;
@end

namespace {

// markForStyle gives fixed near-black underline colors, which vanish on a
// dark background. System colors follow the app's light or dark look where
// the app draws them.
NSDictionary *WithUnderlineColor(NSDictionary *attributes, NSColor *color) {
  NSMutableDictionary *result = [attributes mutableCopy];
  result[NSUnderlineColorAttributeName] = color;
  return result;
}
// Global object used as a singleton used as a proxy to receive messages from
// the renderer process.
RendererReceiver *gRendererReceiver = nil;

struct KeyPress {
  uint16_t code;
  NSTimeInterval timestamp;

  bool Follows(const KeyPress &first) const {
    constexpr NSTimeInterval kDoubleTapInterval = 0.5;
    const NSTimeInterval elapsed = timestamp - first.timestamp;
    return code == first.code && elapsed >= 0 && elapsed < kDoubleTapInterval;
  }
};

constexpr absl::string_view kRomanModeId = "com.apple.inputmethod.Roman";
constexpr absl::string_view kKatakanaModeId = "com.apple.inputmethod.Japanese.Katakana";
constexpr absl::string_view kHalfWidthKanaModeId = "com.apple.inputmethod.Japanese.HalfWidthKana";
constexpr absl::string_view kFullWidthRomanModeId = "com.apple.inputmethod.Japanese.FullWidthRoman";
constexpr absl::string_view kHiraganaModeId = "com.apple.inputmethod.Japanese";

CompositionMode GetCompositionMode(absl::string_view mode_id) {
  if (mode_id.empty()) {
    LOG(ERROR) << "mode_id is initialized.";
    return mozc::commands::DIRECT;
  }
  DLOG(INFO) << mode_id;

  // The information for ID names was available at
  // /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/System/Library/Frameworks/
  // Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/Headers/TextServices.h
  // These IDs are also defined in Info.plist.
  if (mode_id == kRomanModeId) {
    return mozc::commands::HALF_ASCII;
  }
  if (mode_id == kKatakanaModeId) {
    return mozc::commands::FULL_KATAKANA;
  }
  if (mode_id == kHalfWidthKanaModeId) {
    return mozc::commands::HALF_KATAKANA;
  }
  if (mode_id == kFullWidthRomanModeId) {
    return mozc::commands::FULL_ASCII;
  }
  if (mode_id == kHiraganaModeId) {
    return mozc::commands::HIRAGANA;
  }

  LOG(ERROR) << "The code should not reach here.";
  return mozc::commands::DIRECT;
}

absl::string_view GetModeId(CompositionMode mode) {
  switch (mode) {
    case mozc::commands::DIRECT:
    case mozc::commands::HALF_ASCII:
      return kRomanModeId;
    case mozc::commands::FULL_KATAKANA:
      return kKatakanaModeId;
    case mozc::commands::HALF_KATAKANA:
      return kHalfWidthKanaModeId;
    case mozc::commands::FULL_ASCII:
      return kFullWidthRomanModeId;
    case mozc::commands::HIRAGANA:
      return kHiraganaModeId;
    default:
      LOG(ERROR) << "The code should not reach here.";
      return kRomanModeId;
  }
}

bool CanOpenLink(absl::string_view bundle_id) {
  // Should not open links during screensaver.
  return bundle_id != "com.apple.securityagent";
}

// AppKit replaces the current marked text or selection unless a particular
// response explicitly names the text it is replacing.
constexpr NSRange kImplicitReplacement = {NSNotFound, 0};

bool SupportsExplicitReplacement(id<IMKTextInput> client) {
  @try {
    return [client supportsProperty:kTSMDocumentSupportDocumentAccessPropertyTag];
  } @catch (NSException *) {
    return false;
  }
}

// The immediate split check distinguishes a reported {NSNotFound,
// NSNotFound} from an exception. Neither is a usable document range.
std::optional<NSRange> ReportedClientRange(id<IMKTextInput> client, bool marked) {
  @try {
    return marked ? [client markedRange] : [client selectedRange];
  } @catch (NSException *) {
    return std::nullopt;
  }
}

std::optional<NSRange> QueryClientRange(id<IMKTextInput> client, bool marked) {
  const auto range = ReportedClientRange(client, marked);
  if (!range) return std::nullopt;
  if (marked && range->location == NSNotFound && range->length == 0) return range;
  if (range->location < NSNotFound && range->length < NSNotFound - range->location) return range;
  return std::nullopt;
}

NSRange ReadClientRange(id<IMKTextInput> client, bool marked = false) {
  return QueryClientRange(client, marked).value_or(kImplicitReplacement);
}

std::optional<NSUInteger> QueryClientLength(id<IMKTextInput> client) {
  @try {
    const NSUInteger length = [client length];
    if (length < NSNotFound) return length;
  } @catch (NSException *) {
  }
  return std::nullopt;
}

NSString *ReadClientText(id<IMKTextInput> client, NSRange range) {
  @try {
    NSString *text = [[client attributedSubstringFromRange:range] string];
    return text.length == range.length ? [text copy] : nil;
  } @catch (NSException *) {
    return nil;
  }
}

bool HasPreeditText(const Preedit &preedit) {
  return std::any_of(preedit.segment().begin(), preedit.segment().end(),
                     [](const Preedit::Segment &segment) { return !segment.value().empty(); });
}

bool HasLiveConversionReading(const Output &output) {
  return output.has_preedit() &&
         (output.live_conversion() || output.pre_live_conversion_reading());
}

bool ShouldDisplayRendererForOutput(const Output &output,
                                    bool show_preedit_panel) {
  const bool panel_visible = show_preedit_panel &&
      output.has_preedit() && output.preedit().segment_size() > 0;
  return (output.has_candidate_window() &&
          output.candidate_window().candidate_size() > 0) ||
         HasLiveConversionReading(output) || panel_visible;
}

bool ShouldSuppressCandidateWindowForLiveConversion(
    const Output &output, bool use_live_conversion) {
  if (!use_live_conversion ||
      !output.has_candidate_window() ||
      output.candidate_window().candidate_size() == 0 ||
      output.live_conversion()) {
    return false;
  }

  const mozc::commands::CandidateWindow &candidate_window =
      output.candidate_window();

  // focused_index is the protocol-level distinction between an actual
  // candidate-selection state and a passive suggestion state.  Do not infer
  // this state from the physical key or require a particular category.
  return !candidate_window.has_focused_index();
}

bool ShouldRecalculateRendererPosition(const RendererCommand &command,
                                       bool show_preedit_panel) {
  return !command.visible() || (command.has_output() &&
      (HasLiveConversionReading(command.output()) ||
       (show_preedit_panel &&
        command.output().has_preedit())));
}

int32_t GetRendererAnchorPosition(const Output &output) {
  // CandidateWindow::position is the protocol-defined position within the
  // composition.  Live conversion must not replace it with cursor - 1,
  // because doing so moves a suggestion toward the end of a multi-character
  // preedit.
  if (output.has_candidate_window()) {
    return output.candidate_window().position();
  }

  // A live-conversion ruby window can be displayed without a candidate
  // window.  Such a window is anchored to the start of the composition.
  return 0;
}

// Some clients provide the line rect without IMKBaseline. Its origin is
// in Cocoa screen coordinates, while the renderer measures from the top.
std::optional<NSPoint> RendererBaseline(NSDictionary *attributes, NSRect line) {
  NSPoint point;
  if (NSValue *baseline = attributes[@"IMKBaseline"]) {
    point = baseline.pointValue;
  } else {
    NSScreen *primary = NSScreen.screens.firstObject;
    if (!primary || NSIsEmptyRect(line)) return std::nullopt;
    point = NSMakePoint(NSMinX(line), NSMaxY(primary.frame) - NSMinY(line));
  }
  if (!std::isfinite(point.x) || !std::isfinite(point.y) ||
      !std::isfinite(NSWidth(line)) || !std::isfinite(NSHeight(line)) ||
      NSWidth(line) < 0 || NSHeight(line) < 0 ||
      NSWidth(line) > INT32_MAX || NSHeight(line) > INT32_MAX ||
      point.x < INT32_MIN || point.x + NSWidth(line) > INT32_MAX ||
      point.y - NSHeight(line) < INT32_MIN || point.y > INT32_MAX) {
    return std::nullopt;
  }
  return point;
}

void SetRendererRectangle(
    const NSRect &line_rect, const NSPoint &baseline,
    RendererCommand::Rectangle *rectangle) {
  const int right_offset = line_rect.size.width;
  const int top_offset = -line_rect.size.height;

  rectangle->set_left(baseline.x);
  rectangle->set_right(baseline.x + right_offset);
  rectangle->set_top(baseline.y + top_offset);
  rectangle->set_bottom(baseline.y);
}

NSUInteger CodePointOffsetToUtf16Offset(NSString *text, uint32_t code_point_offset) {
  const NSUInteger length = [text length];
  NSUInteger utf16_offset = 0;
  uint32_t current_code_point = 0;
  while (utf16_offset < length && current_code_point < code_point_offset) {
    const unichar first = [text characterAtIndex:utf16_offset];
    ++utf16_offset;
    if (first >= 0xD800 && first <= 0xDBFF && utf16_offset < length) {
      const unichar second = [text characterAtIndex:utf16_offset];
      if (second >= 0xDC00 && second <= 0xDFFF) {
        ++utf16_offset;
      }
    }
    ++current_code_point;
  }
  return utf16_offset;
}

// For reconversion, the text span is selected. For Undo, the selection is a
// caret inside or at the end of the committed span.
struct ClientText {
  NSString *text;
  NSRange range;
  NSRange selection;
  BOOL secure = NO;

  // Reading the text can run application code. Recheck the same anchor
  // (selection or marked range) even in clients that send no change event.
  template <class IsCurrent>
  NSString *ReadAtAnchor(id<IMKTextInput> client, const IsCurrent &current,
                         bool marked = false, NSUInteger knownLength = 0) const {
    if (!current()) return nil;
    const auto stable = [&] {
      return current() && NSEqualRanges(ReadClientRange(client, marked), selection) && current();
    };
    NSString *value = ReadClientText(client, range);
    if (!stable()) return nil;
    if (value || !knownLength || range.length <= knownLength) return value;

    // A reading can exceed the client's per-read limit even when the
    // committed spelling fitted. Reuse the length it already returned.
    NSMutableString *parts = [NSMutableString string];
    while (parts.length < range.length) {
      const NSUInteger start = parts.length;
      NSUInteger count = std::min(knownLength, range.length - start);
      if (start + count < range.length &&
          CFStringIsSurrogateHighCharacter([text characterAtIndex:start + count - 1])) {
        --count;
      }
      if (count == 0) return nil;
      NSString *part = ReadClientText(client, NSMakeRange(range.location + start, count));
      if (!part || !stable()) return nil;
      [parts appendString:part];
    }
    return parts;
  }
};

// The only place the rest of a combined commit and preedit may be written.
// A matching prefix alone is not proof if the old mark also began with it.
struct PostCommitTarget {
  ClientText prefix;
  std::optional<NSUInteger> documentLength;
};

class RequestAccess {
 public:
  explicit RequestAccess(TitiqSplitAccess access) : access_(access) {}

  TitiqSplitPath Observe(BOOL secure) {
    if (!access_) return TitiqSplitPathBlocked;
    const auto path = TitiqSplitPathForWrite(*access_, secure);
    if (path == TitiqSplitPathBlocked) access_.reset();
    return path;
  }

  bool RequiresProtection() const { return !access_ || access_->secure; }

 private:
  std::optional<TitiqSplitAccess> access_;
};

struct SplitInsertion {
  TitiqSplitPath path;
  std::optional<uint64_t> edit;
  TitiqSplitOrigin origin = TitiqSplitOriginUnknown;
  std::optional<PostCommitTarget> target;
  NSRange caretOnly = kImplicitReplacement;
};

enum class RemainderWrite { kWritten, kCaretUnavailable, kFailed };

// Server state may contain this preedit before the application does. Do not
// treat it as a marked range, reuse its candidate list or replay its commit.
struct UnwrittenPreedit {
  std::optional<PostCommitTarget> target;
  Output remaining;
  NSString *keys;
};

// A reply belongs only to the edit that sent it, including after a reconnect.
struct ActiveEdit {
  uint64_t edit;
  int32_t revision;
  BOOL secure;
  NSRange selection;
  NSUInteger protectedMarkStart = NSNotFound;
};

// A utility result has no originating key event. It cannot acquire a
// different edit or client during a synchronous application callback.
struct ToolResultTarget {
  id client;
  uint64_t edit;
  int32_t context;
};

// An interrupted edit must prove it still owns its original UTF-16 span.
// Undo can also leave the old insertion point inside a longer reading.
struct AnchoredMark {
  NSRange origin;
  std::optional<NSRange> undoReport;
  // Only a preview declined before UNDO can be rolled back on a later read.
  NSString *declinedSpelling = nil;
};

// A controller can serve several clients. Each can still have one mark
// after its server session has abandoned the edit.
struct InterruptedMark {
  __weak id client;
  NSUInteger start;
  NSString *displayed;
  std::optional<AnchoredMark> anchor;
  // A split can leave a submitted clause inside the application's mark.
  // Until it ends, a native edit could erase it even on the next key.
  bool protectsSplit;
};

// The IMK proxy can keep reporting a mark after the application ended
// it. Only the new selection is ever written. A change to either range
// while the key is being processed invalidates that destination.
struct TypingTarget {
  ClientText selection;
  std::optional<NSRange> reportedMark;

  bool SameMark(const std::optional<NSRange> &mark) const {
    if (!mark || !reportedMark) return !mark && !reportedMark;
    return NSEqualRanges(*mark, *reportedMark);
  }
};

// Lives only across the call publishing the remainder and its recovery.
struct SplitKey {
  ActiveEdit edit;
  NSString *literal = nil;
  std::optional<TypingTarget> target;
  bool interrupted = false;
  bool cancelled = false;
};

struct CompositionToFinish {
  NSString *text = nil;
  NSRange replacement = kImplicitReplacement;
};

// Protection permits checking our mark, never the selection or text.
// Distinguish a finished mark from one the application cannot identify.
std::optional<CompositionToFinish> ResolveProtectedMark(std::optional<NSRange> mark,
                                                       NSUInteger start, NSString *shown) {
  if (!mark) return std::nullopt;
  if (!mark->length) return CompositionToFinish{};
  if (mark->location != start || mark->length != shown.length) return std::nullopt;
  return CompositionToFinish{shown, *mark};
}

// A client can report the caret as the location of a nonempty mark.
// This identifies a possible end caret only. The caller must verify the
// original span and actual selection before using it.
bool ReportsMarkAtEnd(NSRange mark, NSUInteger start, NSUInteger length) {
  return mark.location < NSNotFound && mark.location > start && mark.length == length &&
         mark.location - start == length;
}

// During conversion the client can select the mark itself. Keep the
// selection independent of the reported start of the mark.
bool SelectsAnchoredMark(NSRange selection, NSRange range, NSUInteger caret) {
  return NSEqualRanges(selection, range) || NSEqualRanges(selection, NSMakeRange(caret, 0));
}

// What the client answered for the text of our mark. Chrome answers from a
// copy without marked text, so other text can be what follows the mark. Its
// document length is 0; where there is a length, the app changed our text.
template <class IsCurrent>
NSString *KnownMarkText(id<IMKTextInput> client, NSString *answer, NSString *own,
                        const IsCurrent &current) {
  if (!answer || [answer isEqualToString:own]) return answer;
  if (!current()) return nil;
  const auto length = QueryClientLength(client);
  return length && *length == 0 ? nil : answer;
}

enum class MarkStatus { kCurrent, kUnavailable, kChanged };

template <class IsCurrent>
MarkStatus CheckAnchoredMark(id<IMKTextInput> client, AnchoredMark span, NSString *text,
                             ActiveEdit &edit, const IsCurrent &readable) {
  if (!readable()) return MarkStatus::kUnavailable;
  const auto mark = QueryClientRange(client, true);
  if (!mark || !readable()) return MarkStatus::kUnavailable;
  if (!text.length || span.origin.location >= NSNotFound - text.length) {
    return MarkStatus::kUnavailable;
  }
  const NSRange range = NSMakeRange(span.origin.location, text.length);
  const bool exact = NSEqualRanges(*mark, range);
  if (!exact && !(span.undoReport ? NSEqualRanges(*mark, *span.undoReport)
                                 : ReportsMarkAtEnd(*mark, range.location, range.length))) {
    return MarkStatus::kChanged;
  }
  const auto selection = QueryClientRange(client, false);
  if (!selection || !readable()) return MarkStatus::kUnavailable;
  if (span.undoReport) {
    // The app may have caught up since reporting the old insertion point.
    const bool settled = exact && NSEqualRanges(*selection, NSMakeRange(NSMaxRange(range), 0));
    if (!settled && !SelectsAnchoredMark(*selection, range, span.undoReport->location)) {
      return MarkStatus::kChanged;
    }
  } else if (exact) {
    if (selection->location < range.location || NSMaxRange(*selection) > NSMaxRange(range)) {
      return MarkStatus::kChanged;
    }
  } else if (!SelectsAnchoredMark(*selection, range, mark->location)) {
    return MarkStatus::kChanged;
  }
  const ClientText expected{text, range, *selection};
  NSString *answer = expected.ReadAtAnchor(client, readable, /*marked=*/false, span.origin.length);
  NSString *actual = KnownMarkText(client, answer, text, readable);
  if (!actual || !NSEqualRanges(ReadClientRange(client, true), *mark) || !readable()) {
    return MarkStatus::kUnavailable;
  }
  edit.selection = *selection;
  return [actual isEqualToString:text] ? MarkStatus::kCurrent : MarkStatus::kChanged;
}

// TextEdit can report the caret as the start of a mark, even when it
// ignored our requested cursor. Read at the original edit, never past it.
template <class IsCurrent>
CompositionToFinish ResolveComposition(id<IMKTextInput> client, const ActiveEdit &edit,
                                       NSUInteger start, NSString *displayed,
                                       const IsCurrent &current, bool requireText = false) {
  const NSRange mark = ReadClientRange(client, true);
  const auto stable = [&] {
    return current() && NSEqualRanges(ReadClientRange(client), edit.selection) && current() &&
           NSEqualRanges(ReadClientRange(client, true), mark) && current();
  };
  if (!stable()) return {};
  const NSRange caret = edit.selection;
  // After an interruption, even matching text and a caret inside it
  // cannot tell a hidden mark from text that the app already committed.
  if (!mark.length && (caret.length || requireText)) return {};
  // The app can move the mark while a request is in flight. Only an
  // independently reported selection inside it identifies a new origin.
  // TextEdit can instead return the insertion point as the mark location.
  const bool located = mark.length && caret.location != NSNotFound &&
                       mark.location < caret.location && NSMaxRange(caret) <= NSMaxRange(mark);
  if (located && start != mark.location) {
    // An explicit replacement (Undo) can leave the old insertion point
    // inside the word. Keep the original span if it still holds our text.
    if (start < NSNotFound - displayed.length && mark.length == displayed.length &&
        start < mark.location && mark.location < start + displayed.length) {
      NSString *original = ReadClientText(client, NSMakeRange(start, displayed.length));
      if (!stable()) return {};
      if ([original isEqualToString:displayed]) {
        return {original, NSMakeRange(start, displayed.length)};
      }
    }
    start = mark.location;
  }
  if (start == NSNotFound) {
    if (requireText) return {};
    return mark.length && mark.length != displayed.length ? CompositionToFinish{}
                                                        : CompositionToFinish{displayed};
  }
  const NSUInteger length = mark.length ?: displayed.length;
  if (length >= NSNotFound - start) return {};
  const NSRange range = NSMakeRange(start, length);
  // A mark starting at the caret may be TextEdit reporting the insertion
  // point, or the app may have moved the mark and placed the caret at its
  // start. After an interruption the old caret cannot settle that question.
  const bool offsetMark = mark.length && mark.location != start;
  if (offsetMark && requireText) {
    if (mark.location != caret.location || caret.length || length != displayed.length) return {};
    NSString *original = ReadClientText(client, range);
    if (!stable()) return {};
    if ([original isEqualToString:displayed]) return {original, range};
    NSString *moved = ReadClientText(client, mark);
    if (!stable() || ![moved isEqualToString:displayed]) return {};
    return {moved, mark};
  }
  const auto within = [&](NSUInteger index) {
    return start <= index && index <= NSMaxRange(range);
  };
  if (mark.length && !within(mark.location)) return {};
  if (caret.location != NSNotFound &&
      (!within(caret.location) || !within(NSMaxRange(caret)))) return {};
  NSString *actual = KnownMarkText(client, ReadClientText(client, range), displayed, current);
  if (!stable()) return {};
  if (!actual) {
    if (requireText || length != displayed.length) return {};
    return {displayed};
  }
  // A missing or offset mark must not redirect an implicit replacement
  // to another span. Replace the verified text only where we read it.
  return {actual, mark.length && !offsetMark ? kImplicitReplacement : range};
}

// Session::Undo describes the entire last commit in code points relative to
// its requested caret. Keep the exact inserted span in the client's UTF-16
// coordinates, since a client may leave the caret at the end instead.
struct UndoTarget {
  uint64_t undo_id;
  ClientText committed;
  int32_t code_points;
  int32_t before_caret;

  bool Matches(const Output &output) const {
    const auto &deletion = output.deletion_range();
    return output.consumed() && !output.has_result() && HasPreeditText(output.preedit()) &&
           deletion.has_offset() && deletion.offset() == -before_caret &&
           deletion.length() == code_points;
  }
};

// setMarkedText has no return value. An unchanged spelling without a
// reported mark cannot distinguish an accepted edit from a refused edit.
struct UndoMark {
  bool accepted = false;
  // A verified mark must be finalized on failure, or the next key replaces it.
  NSString *on_failure = nil;
  std::optional<AnchoredMark> inferred;
};

// A client ignoring replacementRange can insert the preview anywhere inside
// the commit, even at its start where an ordinary replacement looks identical.
// A length increase alone must never authorize deleting an adjacent word.
template <class IsCurrent>
bool HasInsertedUndoPreview(id<IMKTextInput> client, const ClientText &committed,
                            NSString *text, int cursor, NSUInteger length,
                            const IsCurrent &current) {
  const NSUInteger start = committed.selection.location;
  const NSUInteger offset = cursor < 0 ? text.length : static_cast<NSUInteger>(cursor);
  if (!text.length || offset > text.length || start < committed.range.location ||
      start > NSMaxRange(committed.range)) return false;
  const NSRange mark = NSMakeRange(start, text.length);
  const NSRange caret = NSMakeRange(start + offset, 0);
  const auto stable = [&] {
    return current() && NSEqualRanges(ReadClientRange(client), caret) && current() &&
           NSEqualRanges(ReadClientRange(client, true), mark) && current();
  };
  if (!current() || QueryClientLength(client) != length || !stable()) return false;
  const NSRange insertion = NSMakeRange(start - committed.range.location, 0);
  NSString *expected = [committed.text stringByReplacingCharactersInRange:insertion withString:text];
  const NSRange span = NSMakeRange(committed.range.location, expected.length);
  const ClientText combined{expected, span, mark};
  NSString *actual = combined.ReadAtAnchor(client, stable, /*marked=*/true, committed.range.length);
  return [actual isEqualToString:expected];
}

template <class IsCurrent>
UndoMark CheckUndoMark(id<IMKTextInput> client, const ClientText &committed,
                       NSRange previousMark, NSString *text, int cursor,
                       const IsCurrent &current) {
  const NSRange range = NSMakeRange(committed.range.location, text.length);
  if (!current() || range.length >= NSNotFound - range.location) return {};
  const NSRange mark = ReadClientRange(client, true);
  if (!current()) return {};
  const bool marked = mark.length != 0;
  const NSRange anchor = marked ? mark : ReadClientRange(client);
  const bool offsetMark = marked && mark.location != range.location;
  NSRange selection = kImplicitReplacement;
  if (marked) {
    if (mark.length != range.length) return {};
    // Some clients report no range at all before the first mark. After
    // setMarkedText the caret must identify either the old insertion
    // point or the end of the new mark, even when the spelling changed.
    if (offsetMark) {
      const bool oldCaret = NSEqualRanges(previousMark, committed.selection) &&
                            mark.location == previousMark.location;
      if (!oldCaret && !ReportsMarkAtEnd(mark, range.location, range.length)) return {};
      const auto caret = QueryClientRange(client, false);
      if (!caret || !current()) return {.inferred = AnchoredMark{committed.range, mark}};
      selection = *caret;
      if (!SelectsAnchoredMark(selection, range, mark.location)) return {};
    }
  } else {
    // Some clients report only the selection, at the requested caret or
    // the end of the inserted text.
    const NSUInteger offset = cursor < 0 ? range.length : static_cast<NSUInteger>(cursor);
    if (anchor.length != 0 || offset > range.length ||
        (anchor.location != NSMaxRange(range) && anchor.location != range.location + offset)) {
      return {};
    }
  }
  const ClientText expected{text, range, anchor};
  NSString *actual = expected.ReadAtAnchor(client, current, marked, committed.range.length);
  // A caret and the start of the following word can coincide. A stable
  // caret report alone cannot acknowledge the requested replacement.
  if (offsetMark && (!actual || !current() ||
                     !NSEqualRanges(ReadClientRange(client), selection) || !current() ||
                     !NSEqualRanges(ReadClientRange(client, true), mark) || !current())) {
    return {.inferred = AnchoredMark{committed.range, mark}};
  }
  if (!actual) {
    // Some clients hide the marked substring. A newly reported, stable
    // mark still acknowledges the edit. Never write back unreadable text.
    return {.accepted = marked && current() &&
                        NSEqualRanges(ReadClientRange(client, true), mark) && current()};
  }
  if (![actual isEqualToString:text]) {
    // The app may have edited our mark itself. Keep its current contents.
    return {.on_failure = marked ? actual : nil};
  }
  if (!marked && NSEqualRanges(anchor, committed.selection)) {
    if ([text isEqualToString:committed.text]) return {.on_failure = actual};
    // A matching prefix could have been in the document before the edit.
    if ([text hasPrefix:committed.text] || [committed.text hasPrefix:text]) {
      return {};
    }
  }
  UndoMark accepted{.accepted = true, .on_failure = committed.text};
  if (offsetMark) accepted.inferred = AnchoredMark{committed.range, mark};
  return accepted;
}

bool IsHighSurrogate(unichar value) {
  return value >= 0xD800 && value <= 0xDBFF;
}

bool IsLowSurrogate(unichar value) {
  return value >= 0xDC00 && value <= 0xDFFF;
}

NSString *TrimIncompleteZenzSurrogateEdges(NSString *text) {
  if (text == nil) {
    return nil;
  }

  NSUInteger begin = 0;
  NSUInteger end = [text length];

  if (begin < end && IsLowSurrogate([text characterAtIndex:begin])) {
    ++begin;
  }
  if (begin < end && IsHighSurrogate([text characterAtIndex:end - 1])) {
    --end;
  }

  if (begin == 0 && end == [text length]) {
    return text;
  }
  return [text substringWithRange:NSMakeRange(begin, end - begin)];
}

// IMK queries can reenter the controller. Check the original request before
// each read (including a shorter retry) and before using an answer.
template <class CanRead>
bool FillPrecedingContext(mozc::commands::Context *context, id<IMKTextInput> client,
                          uint32_t zenzLength, const CanRead &canRead,
                          NSUInteger position = NSNotFound) {
  if (!context) return false;
  context->clear_preceding_text();
  context->clear_zenz_preceding_text();
  if (!client || !canRead()) return false;

  // Some web views report a document length of zero. Trust only the cursor
  // position and the text actually read.
  if (position == NSNotFound) {
    position = ReadClientRange(client).location;
    if (position == NSNotFound || !canRead()) return false;
  }
  const auto reads = mozc::mac::PlanPrecedingReads(
      position, mozc::mac::GetPrecedingReadUtf16Units(zenzLength));
  // At position zero the application says nothing precedes the cursor.
  NSString *text = reads.empty() ? @"" : nil;
  @try {
    for (const auto &range : reads) {
      if (!canRead()) return false;
      NSAttributedString *answer =
          [client attributedSubstringFromRange:NSMakeRange(range.location, range.length)];
      if (!canRead()) return false;
      text = TrimIncompleteZenzSurrogateEdges(answer.string);
      if (text.length) break;
      text = nil;
    }
  } @catch (NSException *) {
    return false;
  }
  if (!text || !canRead()) return false;

  // Mozc's own conversion reads the last few units.
  NSString *mozcText = text;
  if ([text length] > mozc::mac::kMozcPrecedingUtf16Units) {
    mozcText = TrimIncompleteZenzSurrogateEdges([text
        substringFromIndex:[text length] - mozc::mac::kMozcPrecedingUtf16Units]);
  }
  const char *mozcUtf8 = [mozcText UTF8String];
  const char *zenzUtf8 = [text UTF8String];
  if (mozcUtf8 == nullptr || zenzUtf8 == nullptr) {
    return false;
  }
  context->set_preceding_text(mozcUtf8);
  if (zenzLength > 0) {
    context->set_zenz_preceding_text(
        mozc::mac::TakeTrailingZenzContextCharacters(zenzUtf8, zenzLength));
  }
  return true;
}

}  // namespace

@implementation MozcImkInputController {
  // IMK can switch input sessions or deliver a newer output while the client
  // is answering a geometry query. Only the latest request may publish it.
  uint64_t candidateRevision_;
  // The client owns both the composition and the candidates. IMK can
  // reassign this controller before the old client finishes its mark.
  __weak id inputClient_;
  bool clientPolicyPending_;
  std::optional<CompositionMode> modeAfterComposition_;
  std::optional<int> liveConversionAnchorLeft_;
  std::optional<KeyPress> pendingTap_;
  std::optional<UndoTarget> undoTarget_;
  // The start of this edit, before setMarkedText moves the caret. A client
  // may ignore the requested cursor or report the caret as its mark.
  std::optional<NSUInteger> compositionStart_;
  // Set by suspension or an ambiguous Undo. Keep checking through the
  // first actual write: displaying a list does not establish ownership.
  std::optional<AnchoredMark> anchoredMark_;
  // A range query can synchronously reactivate this very edit. A real
  // suspension still invalidates the caller's presentation and context.
  std::optional<uint64_t> checkingMark_;
  std::vector<InterruptedMark> interruptedMarks_;
  std::optional<UnwrittenPreedit> unwrittenPreedit_;
  // IMK can reenter during an Undo. A new edit supersedes the response,
  // whereas a focus change alone still requires discarding the server's
  // restored composition if it can no longer be displayed.
  uint64_t editRevision_;
  // A synchronous request to commit the very edit insertText is already
  // accepting is redundant. A different edit must remain independently usable.
  std::optional<uint64_t> insertingEdit_;
  // A combined reply owns the old server edit even while the Mac is still
  // querying its first write, before insertText can be called.
  std::optional<uint64_t> splittingEdit_;
  SplitKey *splitKey_;
  // UTF-16 units at the start of the native mark already submitted by the
  // converter. Only the remaining clauses are still editable (#214).
  NSUInteger heldPrefixLength_;
}
#pragma mark accessors for testing
@synthesize keyCodeMap = keyCodeMap_;
@synthesize yenSignCharacter = yenSignCharacter_;
@synthesize mode = mode_;
@synthesize rendererCommand = rendererCommand_;
@synthesize imkClientForTest = imkClientForTest_;
@synthesize useLiveConversionForTest = useLiveConversion_;
@synthesize useZenzContextAcquisitionForTest = useZenzContextAcquisition_;
@synthesize contextRevision = contextRevision_;
@synthesize secureEventInputStateForTest = secureEventInputStateForTest_;
- (mozc::client::ClientInterface *)mozcClient {
  return mozcClient_.get();
}
- (void)setMozcClient:(std::unique_ptr<mozc::client::ClientInterface>)newMozcClient {
  mozcClient_ = std::move(newMozcClient);
  if (!mozcClient_) return;
  // The controller owns the client, so the client never outlives it.
  __unsafe_unretained MozcImkInputController *controller = self;
  mozcClient_->SetProtectionProbe(
      [controller] { return static_cast<bool>([controller isSecureEventInputEnabledForContext]); });
}
- (mozc::renderer::RendererInterface *)renderer {
  return mozcRenderer_.get();
}
- (void)setRenderer:(std::unique_ptr<mozc::renderer::RendererInterface>)newRenderer {
  mozcRenderer_ = std::move(newRenderer);
}

#pragma mark object init/dealloc
// Initializer designated in IMKInputController. see:
// https://developer.apple.com/documentation/inputmethodkit/imkinputcontroller?language=objc

- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)inputClient {
  // If server is nil, we are in the unit test environment.
  if (server == nil) {
    self = [super init];
    imkClientForTest_ = inputClient;
    // Unit tests and LiveEditor share the same ownership rules without IPC.
    if (!gRendererReceiver) gRendererReceiver = [[RendererReceiver alloc] init];
  } else {
    self = [super initWithServer:server delegate:delegate client:inputClient];
    imkClientForTest_ = nil;
  }
  if (!self) {
    return self;
  }
  inputClient_ = inputClient;
  keyCodeMap_ = [[KeyCodeMap alloc] init];
  originalString_ = @"";
  composedString_ = [[NSMutableAttributedString alloc] init];
  cursorPosition_ = -1;
  useUnspecifiedSelectionRange_ = false;
  mode_ = mozc::commands::DIRECT;
  suppressSuggestion_ = false;
  yenSignCharacter_ = mozc::config::Config::YEN_SIGN;
  suppressLiveConversion_ = false;
  useLiveConversion_ = false;
  showPreeditPanel_ = false;
  useZenzContextAcquisition_ = false;
  contextRevision_ = 0;
  zenzReconversionPrecedingLength_ = 0;
  secureEventInputStateForTest_ = (server == nil) ? 0 : -1;
  // Unit tests inject mock renderer/client objects immediately after
  // construction. Avoid creating production process/IPC dependencies in the
  // server == nil test environment.
  if (server != nil) {
    mozcRenderer_ = mozc::renderer::RendererClient::Create();
    [self setMozcClient:mozc::client::ClientFactory::NewClient()];
  }
  // We don't check the return value of NSBundle because it fails during tests.
  [[NSBundle mainBundle] loadNibNamed:@"Config" owner:self topLevelObjects:nil];
  const bool hasRuntimeDependencies =
      server == nil || (mozcRenderer_ != nullptr && mozcClient_ != nullptr);
  if (!composedString_ || !hasRuntimeDependencies) {
    self = nil;
  } else {
    DLOG(INFO) << [[NSString
        stringWithFormat:@"initWithServer: %@ %@ %@", server, delegate, inputClient] UTF8String];
    if (mozcRenderer_ && !mozcRenderer_->Activate()) {
      LOG(ERROR) << "Cannot activate renderer";
      mozcRenderer_.reset();
    }
    if ([self setupClientBundle:inputClient] && mozcClient_) {
      [self setupCapability];
    }
    RendererCommand::ApplicationInfo *applicationInfo = rendererCommand_.mutable_application_info();
    applicationInfo->set_process_id(::getpid());
    // thread_id and receiver_handle are not used currently in Mac but
    // set some values to prevent warning.
    applicationInfo->set_thread_id(0);
    applicationInfo->set_receiver_handle(0);
  }

  return self;
}

- (void)dealloc {
  [self cancelDelayedSessionCommand];
  keyCodeMap_ = nil;
  originalString_ = nil;
  composedString_ = nil;
  imkClientForTest_ = nil;
  mozcRenderer_.reset();
  mozcClient_.reset();
  DLOG(INFO) << "dealloc server";
}

- (id)client {
  if (imkClientForTest_) {
    return imkClientForTest_;
  }
  return [super client];
}

- (NSMenu *)menu {
  return menu_;
}

#pragma mark IMKStateSetting Protocol
// Currently it just ignores the following methods:
//   Modes, showPreferences, valueForTag
// They are described at
// https://developer.apple.com/documentation/inputmethodkit/imkstatesetting?language=objc

- (void)activateServer:(id)sender {
  [self discardInterruptedMark:nil];
  // A new client can activate before the old client's deactivation arrives.
  MozcImkInputController *previous = (MozcImkInputController *)gRendererReceiver.currentController;
  const bool changed = inputClient_ != sender;
  if (!changed && previous == self && checkingMark_ == editRevision_) return;
  if (previous != self || changed) {
    // A reused controller resets the old session below instead.
    [previous suspendRendererDiscardingUnwritten:previous != self];
    if (gRendererReceiver.currentController) return;  // A newer activation won.
  }
  if (changed) {
    // Do not read or commit in the old application. It may have already
    // finished the mark, or may leave it for us when it returns.
    clientPolicyPending_ = true;
    mode_ = modeAfterComposition_.value_or(mode_);
    modeAfterComposition_.reset();
    unwrittenPreedit_.reset();
    [self detachCompositionFrom:inputClient_ start:compositionStart_.value_or(NSNotFound)];
    ++editRevision_;
    pendingTap_.reset();
    rendererCommand_.clear_output();
    inputClient_ = sender;
  }
  gRendererReceiver.currentController = self;

  [self advanceContextRevision];
  const int32_t revision = contextRevision_;
  const auto current = [&] {
    return revision == contextRevision_ && gRendererReceiver.currentController == self &&
           sender == [self client];
  };
  if (changed) {
    if (mozcClient_) mozcClient_->NotifyInputOwnerChanged();
    if (revision != contextRevision_ || gRendererReceiver.currentController != self ||
        inputClient_ != sender) return;
    [self resetConversionContext];
    // IMK may still name the old client until super finishes activation.
    if (revision != contextRevision_) return;
  }
  if (!imkClientForTest_) {
    [super activateServer:sender];
    if (!current()) return;
  }
  if (![self setupClientBundle:sender] || !current()) return;
  // A second activation can arrive from inside bundleIdentifier. Only
  // the surviving activation may let this client start reading text.
  if (clientPolicyPending_ && mozcClient_) {
    [self setupCapability];
    if (!current()) return;
  }
  clientPolicyPending_ = false;
  if (!imkClientForTest_) {
    [self handleConfig];
    if (!current()) return;
  }
  [self resumeComposition:sender];
  if (!current()) return;
  if (rendererCommand_.has_output() &&
      ShouldDisplayRendererForOutput(rendererCommand_.output(), showPreeditPanel_)) {
    [self scheduleCandidateUpdate];
  }
  if (imkClientForTest_) return;

  std::string window_name, window_owner;
  if (mozc::MacUtil::GetFrontmostWindowNameAndOwner(&window_name, &window_owner) && current()) {
    DLOG(INFO) << "frontmost window name: \"" << window_name << "\" " << "owner: \"" << window_owner
               << "\"";
    suppressSuggestion_ = mozc::MacUtil::IsSuppressSuggestionWindow(window_name, window_owner);
  }

  DLOG(INFO) << kProductNameInEnglish << " client (" << self << "): activated for " << sender;
  DLOG(INFO) << "sender bundleID: " << clientBundle_;
}

- (void)requireCompositionAnchor {
  if (composedString_.length && !anchoredMark_) {
    const NSRange origin =
        NSMakeRange(compositionStart_.value_or(NSNotFound), composedString_.length);
    anchoredMark_ = AnchoredMark{origin, std::nullopt};
  }
}

- (void)suspendRendererDiscardingUnwritten:(BOOL)discard {
  const uint64_t edit = editRevision_;
  [self requireCompositionAnchor];
  [self advanceContextRevision];
  [self cancelCandidateUpdate];
  // Stop the timer, but keep a correction tied to this mark. A change of
  // client or composition discards it. Never resume a delayed user action.
  if ([self hasDelayedCorrection] && composedString_.length) {
    [delayedSessionCommandTimer_ invalidate];
    delayedSessionCommandTimer_ = nil;
  } else {
    [self cancelDelayedSessionCommand];
  }
  // Keep the latest content for this input session, never its old position.
  rendererCommand_.set_visible(false);
  liveConversionAnchorLeft_.reset();
  [self resetWritingDirection];
  gRendererReceiver.currentController = nil;
  if (mozcRenderer_) {
    RendererCommand hide;
    hide.set_type(RendererCommand::UPDATE);
    hide.set_visible(false);
    mozcRenderer_->ExecCommand(hide);
  }
  if (discard && edit == editRevision_ && !gRendererReceiver.currentController) {
    if (splittingEdit_ == edit) {
      [self abandonInFlightSplit:inputClient_];
    } else if (unwrittenPreedit_) {
      [self discardUnwrittenPreedit];
    }
  }
}

- (void)deactivateServer:(id)sender {
  if (inputClient_ != sender) return;
  if (gRendererReceiver.currentController == self) [self suspendRendererDiscardingUnwritten:YES];
  DLOG(INFO) << kProductNameInEnglish << " client (" << self << "): deactivated";
  DLOG(INFO) << "sender bundleID: " << clientBundle_;
  if (!imkClientForTest_) [super deactivateServer:sender];
}

- (NSUInteger)recognizedEvents:(id)sender {
  // Because we want to handle single Shift key pressing later, now I
  // turned on NSFlagsChanged also.
  // A click is seen only to know that the cursor may have moved.
  return NSEventMaskKeyDown | NSEventMaskFlagsChanged | NSEventMaskLeftMouseDown;
}

// This method is called when a user changes the input mode.
- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
  if (imkClientForTest_) {
    return;
  }

  CompositionMode new_mode = [value isKindOfClass:[NSString class]]
                                 ? GetCompositionMode([value UTF8String])
                                 : mozc::commands::DIRECT;
  if (new_mode == mozc::commands::HALF_ASCII && [composedString_ length] == 0) {
    new_mode = mozc::commands::DIRECT;
  }

  if (![self switchMode:new_mode client:sender]) return;
  [self handleConfig];
  [super setValue:value forTag:tag client:sender];
}

#pragma mark internal methods

- (void)handleConfig {
  // Get the config and set client-side behaviors
  const int32_t revision = contextRevision_;
  Config config;
  if (!mozcClient_->GetConfig(&config)) {
    LOG(ERROR) << "Cannot obtain the current config";
    return;
  }

  if (revision != contextRevision_) return;
  InputMode input_mode = ASCII;
  if (config.preedit_method() == Config::KANA) {
    input_mode = KANA;
  }
  [keyCodeMap_ setInputMode:input_mode];
  yenSignCharacter_ = config.yen_sign_character();
  useLiveConversion_ =
      config.use_live_conversion() && !suppressLiveConversion_;
  // The input panel is shown for every composition and is placed under the
  // whole of it, so the renderer always gets the composition's bounds. Until
  // the config is read (the server may be unreachable) it is not shown.
  showPreeditPanel_ = true;
  // Avoid an extra TEST_SEND_KEY round trip for ordinary Mozc input. Zenz
  // also checks on Space when live conversion is off, so only its own setting
  // decides.
  useZenzContextAcquisition_ = config.use_zenz_live_correction();
  // A reconversion has no TEST_SEND_KEY round trip; the same rule as the
  // server's request for a key decides the length.
  zenzReconversionPrecedingLength_ = mozc::session::GetZenzPrecedingTextRequestLength(
      config, mozc::commands::Context::NORMAL, /*may_snapshot_client_context=*/true);

  if (config.use_japanese_layout()) {
    // Apple does not have "Japanese" layout actually -- here sets
    // "US" layout, which means US-ASCII layout or JIS layout
    // depending on which type of keyboard is actually connected.
    [[self client] overrideKeyboardWithKeyboardNamed:@"com.apple.keylayout.US"];
  }
}

- (BOOL)setupClientBundle:(id)sender {
  const int32_t revision = contextRevision_;
  @try {
    std::string identifier = [[sender bundleIdentifier] UTF8String] ?: "";
    if (sender != inputClient_ || revision != contextRevision_) return NO;
    clientBundle_ = std::move(identifier);
    return YES;
  } @catch (NSException *) {
    if (sender == inputClient_ && revision == contextRevision_) clientPolicyPending_ = true;
    return NO;
  }
}

- (RequestAccess)splitAccess {
  return RequestAccess(TitiqSplitAccessForField([self isSecureEventInputEnabledForContext],
      TitiqCanSelect(clientBundle_.c_str()), TitiqCanRead(clientBundle_.c_str())));
}

- (void)setupCapability {
  Capability capability;
  // Bind the conversion policy to the application that owns this edit.
  suppressLiveConversion_ =
      TitiqSuppressesLiveConversion(clientBundle_.c_str(), TITIQ_MAC_BUNDLE_ID_PREFIX);
  capability.set_suppress_live_conversion(suppressLiveConversion_);

  if (TitiqCanSelect(clientBundle_.c_str())) {
    capability.set_text_deletion(Capability::DELETE_PRECEDING_TEXT);
  } else {
    capability.set_text_deletion(Capability::NO_TEXT_DELETION_CAPABILITY);
  }

  mozcClient_->set_client_capability(capability);
}

- (ActiveEdit)activeEdit {
  return {editRevision_, contextRevision_, [self isSecureEventInputEnabledForContext],
          kImplicitReplacement};
}

// Verify before sending a request and again before replacing text. Either
// call can run application code. Never detach a newer edit on return.
- (std::optional<ActiveEdit>)verifyAnchoredMark:(id)sender
                                    afterDispatch:(BOOL)sent
                                       toolTarget:(const ToolResultTarget *)toolTarget {
  auto active = [self activeEdit];
  const uint64_t revision = candidateRevision_;
  const auto sameAnchor = [&] { return anchoredMark_ && revision == candidateRevision_; };
  const auto toolStillOwnsAnchor = [&] {
    return !toolTarget || (sameAnchor() && [self ownsToolResult:*toolTarget]);
  };
  const auto current = [&] {
    return sameAnchor() && [self sameEdit:active client:sender] && toolStillOwnsAnchor();
  };
  const auto readable = [&] {
    return current() && !active.secure && [self canCheckDocumentInClient:sender] &&
           toolStillOwnsAnchor();
  };
  const auto span = *anchoredMark_;
  const auto previous = std::exchange(checkingMark_, editRevision_);
  const auto status = CheckAnchoredMark(sender, span, [composedString_.string copy], active, readable);
  checkingMark_ = previous;
  if (!current()) {
    // The server has advanced, even if a call to the application interrupted
    // the reply. A newer edit or client already owns its own recovery. An
    // unverified utility result has not advanced this session.
    if (!toolTarget && sent && anchoredMark_ && active.edit == editRevision_ &&
        inputClient_ == sender) {
      [self abandonComposition:sender];
    }
    return std::nullopt;
  }
  if (status == MarkStatus::kCurrent) return active;
  if (sent || active.secure || !span.undoReport || status == MarkStatus::kChanged) {
    [self abandonComposition:sender];
  }
  return std::nullopt;
}

- (std::optional<ActiveEdit>)verifyAnchoredMark:(id)sender afterDispatch:(BOOL)sent {
  return [self verifyAnchoredMark:sender afterDispatch:sent toolTarget:nullptr];
}

- (BOOL)discardEndedComposition:(id)sender
                    markedRange:(const std::optional<NSRange> &)mark {
  if (!composedString_.length || !mark || mark->length) return NO;
  // A zero-length mark can have a caret location, as in NSTextView.
  [self requireCompositionAnchor];
  [self abandonComposition:sender];
  return YES;
}

- (std::optional<ActiveEdit>)verifyContinuingComposition:(id)sender
                                           afterDispatch:(BOOL)sent
                                              toolTarget:(const ToolResultTarget *)toolTarget {
  if (anchoredMark_) {
    return [self verifyAnchoredMark:sender afterDispatch:sent toolTarget:toolTarget];
  }
  const ActiveEdit edit = [self activeEdit];
  if (!composedString_.length) return edit;

  const uint64_t revision = candidateRevision_;
  const auto previous = std::exchange(checkingMark_, editRevision_);
  // An uninterrupted edit normally needs no document read. In particular,
  // protection permits the marked range only, not the selection or text.
  const auto mark = QueryClientRange(sender, true);
  checkingMark_ = previous;
  if (revision != candidateRevision_ || ![self sameEdit:edit client:sender]) {
    return std::nullopt;
  }
  // An old zero-length report cannot retire a newer (possibly other-field)
  // composition created from inside the client lookup in sameEdit.
  if (toolTarget && (revision != candidateRevision_ || ![self ownsToolResult:*toolTarget])) {
    return std::nullopt;
  }
  if ([self discardEndedComposition:sender markedRange:mark]) return std::nullopt;
  return [self activeEdit];
}

- (std::optional<ActiveEdit>)verifyContinuingComposition:(id)sender
                                           afterDispatch:(BOOL)sent {
  return [self verifyContinuingComposition:sender afterDispatch:sent toolTarget:nullptr];
}

- (std::optional<NSRange>)continuingReplacement:(id)sender
                                     toolTarget:(const ToolResultTarget *)toolTarget {
  if (![self verifyContinuingComposition:sender afterDispatch:YES toolTarget:toolTarget]) {
    return std::nullopt;
  }
  if (!anchoredMark_) return kImplicitReplacement;
  return NSMakeRange(anchoredMark_->origin.location, composedString_.length);
}

- (std::optional<NSRange>)continuingReplacement:(id)sender {
  return [self continuingReplacement:sender toolTarget:nullptr];
}

- (std::optional<ActiveEdit>)prepareEditingRequest:(id)sender
                                checkForEndedMark:(BOOL)check {
  if (anchoredMark_) return [self verifyContinuingComposition:sender afterDispatch:NO];
  ActiveEdit edit = [self activeEdit];
  if (!composedString_.length) return edit;
  if (edit.secure) {
    edit.protectedMarkStart = compositionStart_.value_or(NSNotFound);
    if (edit.protectedMarkStart == NSNotFound) {
      // A composition started under protection has no saved caret.
      const NSRange mark = ReadClientRange([self client], true);
      if (mark.length == composedString_.length) edit.protectedMarkStart = mark.location;
    }
  } else if (TitiqCanSelect(clientBundle_.c_str())) {
    edit.selection = ReadClientRange([self client]);
  }
  // If the caret read changed protection in this same edit, only the mark's
  // metadata remains safe to query. The caller handles the new protection.
  if (check && [self continuesActiveEdit:edit client:sender] &&
      ![self verifyContinuingComposition:sender afterDispatch:NO]) {
    return std::nullopt;
  }
  return edit;
}

- (std::optional<ActiveEdit>)prepareEditingRequest:(id)sender {
  return [self prepareEditingRequest:sender checkForEndedMark:NO];
}

// A host can finish its own edit after deactivation. Only the active client
// may initiate a key, read surrounding text or act on the shared renderer.
- (BOOL)isInputClient:(id)sender {
  return !clientPolicyPending_ && sender && sender == inputClient_ && sender == [self client];
}

- (BOOL)isActiveInput:(id)sender {
  return gRendererReceiver.currentController == self && [self isInputClient:sender];
}

// insertText may call back before its result and the next mark have been
// resolved. Reentrant actions in that edit must not use its server state.
- (BOOL)hasInFlightWrite {
  return insertingEdit_ == editRevision_ || splittingEdit_ == editRevision_;
}

- (BOOL)canDispatchEditingRequest:(id)sender {
  return [self isActiveInput:sender] && ![self hasInFlightWrite];
}

- (BOOL)ownsToolResult:(const ToolResultTarget &)target {
  // Unlike the normal check, this must not call the application again.
  return target.client && target.client == inputClient_ &&
         target.edit == editRevision_ && target.context == contextRevision_ &&
         gRendererReceiver.currentController == self && !clientPolicyPending_ &&
         !unwrittenPreedit_ && ![self hasInFlightWrite];
}

- (BOOL)sameEdit:(const ActiveEdit &)edit client:(id)sender {
  return edit.edit == editRevision_ && edit.revision == contextRevision_ && [self isInputClient:sender];
}

// The same active edit can continue even if its protection changes. Keep
// both client checks: the first can call into the app before we check the
// original revisions and its client again. Read permission is separate.
- (BOOL)continuesActiveEdit:(const ActiveEdit &)edit client:(id)sender {
  return [self isActiveInput:sender] && [self sameEdit:edit client:sender];
}

- (BOOL)ownsEdit:(const ActiveEdit &)edit client:(id)sender {
  return [self sameEdit:edit client:sender] &&
         edit.secure == [self isSecureEventInputEnabledForContext];
}

- (BOOL)ownsActiveEdit:(const ActiveEdit &)edit client:(id)sender {
  return gRendererReceiver.currentController == self && [self ownsEdit:edit client:sender];
}

// A nil client only releases records whose weak owner has gone away.
- (void)discardInterruptedMark:(id)sender {
  std::erase_if(interruptedMarks_, [sender](const InterruptedMark &entry) {
    id owner = entry.client;
    return !owner || owner == sender;
  });
}

- (std::optional<InterruptedMark>)interruptedMarkFor:(id)sender {
  [self discardInterruptedMark:nil];
  // Return a snapshot: the client can reenter and change the list.
  for (const auto &entry : interruptedMarks_) {
    if (entry.client == sender) return entry;
  }
  return std::nullopt;
}

- (BOOL)hasInterruptedMark:(id)sender {
  return !interruptedMarks_.empty() && [self interruptedMarkFor:sender].has_value();
}

- (BOOL)switchMode:(CompositionMode)new_mode client:(id)sender {
  if (![self canDispatchEditingRequest:sender]) return NO;
  if (unwrittenPreedit_ && checkingMark_ == editRevision_) return NO;
  if (unwrittenPreedit_ &&
      [self writeUnwrittenPreedit:sender candidates:nullptr
                      splitOrigin:TitiqSplitOriginUnknown] != RemainderWrite::kWritten) {
    if (!unwrittenPreedit_ || ![self canDispatchEditingRequest:sender]) return NO;
    const ActiveEdit edit = [self activeEdit];
    [self discardUnwrittenPreedit];
    if (![self ownsActiveEdit:edit client:sender]) return NO;
  }
  if ([self hasInterruptedMark:sender] && ![self finishInterruptedMark:sender]) return NO;
  if (mode_ == new_mode) return YES;

  const auto request = [self prepareEditingRequest:sender];
  if (!request) return NO;
  const ActiveEdit edit = *request;
  if (![self ownsEdit:edit client:sender]) return NO;
  if (new_mode == mozc::commands::DIRECT) {
    // Turn off the IME and commit the composing text.
    DLOG(INFO) << "Mode switch: HIRAGANA, KATAKANA, etc. -> DIRECT";
    KeyEvent keyEvent;
    Output output;
    keyEvent.set_special_key(mozc::commands::KeyEvent::OFF);
    // Only a successful OFF without a result can mean CancelAndIMEOff.
    const bool sent = mozcClient_->SendKey(keyEvent, &output);
    if (![self finishComposition:output useDisplayedText:!sent client:sender edit:edit]) return NO;
    modeAfterComposition_.reset();
    mode_ = new_mode;
    return YES;
  }

  if (mode_ == mozc::commands::DIRECT) {
    // Turn on the IME as the mode is changed from DIRECT to an active mode.
    DLOG(INFO) << "Mode switch: DIRECT -> HIRAGANA, KATAKANA, etc.";
    KeyEvent keyEvent;
    Output output;
    keyEvent.set_special_key(mozc::commands::KeyEvent::ON);
    mozcClient_->SendKey(keyEvent, &output);
  }

  // Switch composition mode.
  DLOG(INFO) << "Switch composition mode.";
  SessionCommand command;
  command.set_type(mozc::commands::SessionCommand::SWITCH_COMPOSITION_MODE);
  command.set_composition_mode(new_mode);
  Output output;
  const bool sent = mozcClient_->SendCommand(command, &output);
  if (!sent && output.error_code() == Output::RESTORE_FAILED && composedString_.length) {
    if (![self finishUnrestoredComposition:sender edit:edit]) return NO;
  } else if (![self ownsEdit:edit client:sender]) {
    return NO;
  }
  modeAfterComposition_.reset();
  mode_ = new_mode;
  return YES;
}

- (void)switchDisplayMode {
  if (!TitiqCanSwitchMode(clientBundle_.c_str())) {
    return;
  }

  absl::string_view mode_id = GetModeId(mode_);
  [[self client] selectInputMode:[NSString stringWithUTF8String:mode_id.data()]];
}

- (BOOL)beginClientEditForToolResult:(const ToolResultTarget *)target {
  const bool hasInterruptedMarks = !interruptedMarks_.empty();
  id client = hasInterruptedMarks ? [self client] : nil;
  // The lookup can reenter. Check before retiring the mark or edit it found.
  if (target && ((hasInterruptedMarks && client != target->client) ||
                 [self hasInterruptedMark:target->client] || ![self ownsToolResult:*target])) {
    return NO;
  }
  if (hasInterruptedMarks) [self discardInterruptedMark:client];
  unwrittenPreedit_.reset();
  ++editRevision_;
  undoTarget_.reset();
  return YES;
}

- (void)beginClientEdit {
  [self beginClientEditForToolResult:nullptr];
}

- (BOOL)canCheckDocumentInClient:(id)sender {
  return [self isInputClient:sender] && TitiqCanSelect(clientBundle_.c_str()) &&
         ![self isSecureEventInputEnabledForContext];
}

- (void)commitText:(const char *)text client:(id)sender {
  if (text != nullptr) {
    [self insertString:[NSString stringWithUTF8String:text]
                output:nullptr
                client:sender
             replacing:kImplicitReplacement];
  }
}

- (NSString *)heldPrefix {
  return heldPrefixLength_ ? [composedString_.string substringToIndex:heldPrefixLength_] : @"";
}

- (BOOL)commitResult:(const Output &)output client:(id)sender replacing:(NSRange)replacement {
  return [self commitResult:output client:sender replacing:replacement split:nullptr];
}

- (BOOL)commitResult:(const Output &)output
              client:(id)sender
           replacing:(NSRange)replacement
               split:(SplitInsertion *)split {
  return [self commitResult:output client:sender replacing:replacement split:split toolTarget:nullptr];
}

- (BOOL)commitResult:(const Output &)output
              client:(id)sender
           replacing:(NSRange)replacement
               split:(SplitInsertion *)split
          toolTarget:(const ToolResultTarget *)target {
  if (heldPrefixLength_) {
    // The converter's undo ID describes only the suffix. A combined write
    // cannot safely be undone as if it were that shorter result.
    Output joined;
    auto *result = joined.mutable_result();
    *result = output.result();
    result->mutable_value()->insert(0, [self heldPrefix].UTF8String);
    result->clear_undo_id();
    NSString *text = [NSString stringWithUTF8String:result->value().c_str()];
    return [self insertString:text output:&joined client:sender replacing:replacement
                         split:split toolTarget:target];
  }
  const auto &result = output.result();
  NSString *text = [[NSString alloc] initWithBytes:result.value().data()
                                          length:result.value().size()
                                        encoding:NSUTF8StringEncoding];
  return [self insertString:text output:&output client:sender replacing:replacement
                       split:split toolTarget:target];
}

- (BOOL)insertString:(NSString *)text
              output:(const Output *)output
              client:(id)sender
           replacing:(NSRange)replacement {
  return [self insertString:text output:output client:sender replacing:replacement
                       split:nullptr toolTarget:nullptr];
}

// IMK can reenter while reading a range or inserting text. Return NO if the
// caller must stop applying the older response, including its next preedit.
- (BOOL)insertString:(NSString *)text
              output:(const Output *)output
              client:(id)sender
           replacing:(NSRange)replacement
               split:(SplitInsertion *)split
          toolTarget:(const ToolResultTarget *)target {
  if (![self beginClientEditForToolResult:target]) return NO;
  const uint64_t edit = editRevision_;
  if (split) splittingEdit_ = edit;
  const int32_t context = contextRevision_;
  const auto current = [&] {
    return edit == editRevision_ && context == contextRevision_;
  };
  // insertText replaces, in order, an explicit range, the marked text or
  // the selection. A reported mark does not always start where we put it.
  const auto *result = output && output->result().has_undo_id() ? &output->result() : nullptr;
  NSRange insertion = NSMakeRange(NSNotFound, 0);
  bool verifyCommit = false;
  TitiqSplitOrigin origin = TitiqSplitOriginUnknown;
  if ((result || split) && (!split || split->path != TitiqSplitPathBlocked) &&
      text.length != 0 && [self canCheckDocumentInClient:sender]) {
    const bool marked = replacement.location == NSNotFound && composedString_.length;
    const auto range = replacement.location != NSNotFound
                           ? std::optional(replacement)
                           : QueryClientRange(sender, marked);
    if (!current() || (marked && [self discardEndedComposition:sender markedRange:range])) {
      return NO;
    }
    insertion = range.value_or(kImplicitReplacement);
    const NSUInteger start = compositionStart_.value_or(NSNotFound);

    if (replacement.location == NSNotFound && [self isSecureEventInputEnabledForContext]) {
      // Protection may already be off again when insertText returns.
      insertion = kImplicitReplacement;
    } else if (marked && split && range && start < NSNotFound) {
      const NSRange original = NSMakeRange(start, composedString_.length);
      const bool readable = split->path == TitiqSplitPathLocated;
      if (!TitiqSplitCanLocateMark(original, *range, readable)) {
        if (TitiqSplitPositionOfMark(original, *range) == TitiqSplitPositionConflict) return NO;
        insertion = kImplicitReplacement;
      } else {
        verifyCommit = insertion.location != start;
        insertion.location = start;
      }
    } else if (marked && insertion.location != start) {
      // TextEdit can report the end caret as the mark's origin. An offset
      // inside the span cannot distinguish an old caret from a moved mark.
      verifyCommit = TitiqCanRead(clientBundle_.c_str()) &&
                     ReportsMarkAtEnd(insertion, start, composedString_.length);
      insertion.location = verifyCommit ? start : NSNotFound;
    }
  }
  if (!current()) {
    return NO;
  }
  std::optional<PostCommitTarget> followup;
  NSRange caretOnly = kImplicitReplacement;
  if (split && text.length && insertion.location < NSNotFound &&
      text.length < NSNotFound - insertion.location &&
      [self canCheckDocumentInClient:sender]) {
    const auto &reply = output->result();
    const int64_t chars = mozc::Util::CharsLen(reply.value());
    const int64_t offset = chars + reply.cursor_offset();
    if (chars <= UINT32_MAX && offset >= 0 && offset <= chars) {
      const NSRange prefix = NSMakeRange(insertion.location, text.length);
      const NSRange caret = NSMakeRange(prefix.location +
          CodePointOffsetToUtf16Offset(text, static_cast<uint32_t>(offset)), 0);
      const bool readable = split->path == TitiqSplitPathLocated;
      const bool couldAlreadyReadPrefix = !composedString_.length ||
          [composedString_.string hasPrefix:text];
      std::optional<NSUInteger> length;
      if (readable && couldAlreadyReadPrefix && insertion.length != text.length) {
        const auto previousLength = QueryClientLength(sender);
        if (previousLength && insertion.length <= *previousLength &&
            insertion.location <= *previousLength - insertion.length &&
            text.length < NSNotFound - (*previousLength - insertion.length)) {
          length = *previousLength - insertion.length + text.length;
        }
      }
      if (!current()) return NO;
      if (!readable) {
        caretOnly = caret;
      } else if ([self canCheckDocumentInClient:sender] &&
                 (!couldAlreadyReadPrefix || insertion.length == text.length || length)) {
        followup = PostCommitTarget{{text, prefix, caret}, length};
      }
    }
  }
  // insertText consumes the old mark. Retire it before the call so a
  // nested commit cannot submit it twice or carry it to another field.
  // Direct insertions have no follow-up presentation. A normal response
  // has already withdrawn its old candidates in applyEdit.
  if (rendererCommand_.has_output()) {
    [self clearCandidates];
    if (!current()) return NO;
  }
  if (split && insertion.location < NSNotFound && composedString_.length &&
      (anchoredMark_ || replacement.location == NSNotFound)) {
    // The length lookup above can change the destination. Observe the
    // uncorrected range after it, while the original mark is still owned.
    const auto reported = QueryClientRange(sender, true);
    if (!current() || ![self canCheckDocumentInClient:sender]) return NO;
    const NSRange original = NSMakeRange(compositionStart_.value_or(NSNotFound), composedString_.length);
    if (replacement.location == NSNotFound &&
        (!reported || !TitiqSplitCanLocateMark(original, *reported,
                                              split->path == TitiqSplitPathLocated))) return NO;
    if (reported) {
      origin = TitiqSplitOriginForWrite(original, *reported, replacement, anchoredMark_.has_value());
    }
  }
  const uint64_t presentation = candidateRevision_;
  [self clearComposedString];
  // A partial commit keeps the orientation of the remaining mark. The
  // next key can arrive before a new layout measurement is available.
  if (!output || !HasPreeditText(output->preedit())) [self resetWritingDirection];
  const auto previous = std::exchange(insertingEdit_, edit);
  @try {
    [sender insertText:text replacementRange:replacement];
  } @finally {
    insertingEdit_ = previous;
  }
  if (split) {
    split->edit = edit;
    split->origin = origin;
    split->target = std::move(followup);
    split->caretOnly = caretOnly;
  }
  if (!current()) {
    if (presentation == candidateRevision_) [self clearCandidates];
    return NO;
  }
  if (!result || insertion.location >= NSNotFound ||
      text.length >= NSNotFound - insertion.location || ![self canCheckDocumentInClient:sender]) {
    return YES;
  }
  const int64_t count = mozc::Util::CharsLen(result->value());
  const int64_t before = count + result->cursor_offset();
  if (count > INT32_MAX || before < 0 || before > count) {
    return YES;
  }
  const NSRange range = NSMakeRange(insertion.location, text.length);
  NSUInteger caret = NSMaxRange(range);
  if (result->cursor_offset() != 0) {
    // A bracket pair, for example, can put the caret between the brackets.
    const NSRange selection = ReadClientRange(sender);
    const NSUInteger requested =
        range.location + CodePointOffsetToUtf16Offset(text, static_cast<uint32_t>(before));
    if (!current() || selection.length != 0 || ![self canCheckDocumentInClient:sender] ||
        (selection.location != requested && (verifyCommit || selection.location != caret))) {
      return current();
    }
    caret = selection.location;
  }
  // A moved mark can coincide with the old caret and even cover identical
  // text. Validate the new caret and committed text now, before either moves.
  const ClientText committed{text, range, NSMakeRange(caret, 0)};
  if (verifyCommit && ![self client:sender stillMatches:committed]) return current();
  undoTarget_ = UndoTarget{result->undo_id(), committed,
                           static_cast<int32_t>(count), static_cast<int32_t>(before)};
  return YES;
}

- (NSString *)selectedWordForRegistration:(id)client {
  const ActiveEdit edit = [self activeEdit];
  // A delayed menu or key request can still name an inactive client.
  // Each range or text query can also switch fields or enable protection.
  const auto current = [&] { return [self ownsActiveEdit:edit client:client]; };
  if (!client || edit.secure || !TitiqCanSelect(clientBundle_.c_str()) || !current()) return nil;
  const NSRange selection = ReadClientRange(client);
  if (selection.length == 0 || !current()) return nil;
  NSString *text = ReadClientText(client, selection);
  if (!text || !current()) return nil;
  return NSEqualRanges(selection, ReadClientRange(client)) && current() ? text : nil;
}

- (void)launchWordRegisterTool:(id)client {
  NSString *text = [self selectedWordForRegistration:client];
  mozc::LaunchWordRegisterDialog([TQWordRegisterInitial environmentForSelection:text]);
}

- (BOOL)client:(id)sender stillMatches:(const ClientText &)target {
  const uint64_t edit = editRevision_;
  const int32_t context = contextRevision_;
  const auto current = [&] {
    return [self isInputClient:sender] && composedString_.length == 0 &&
           edit == editRevision_ && context == contextRevision_ &&
           target.secure == [self isSecureEventInputEnabledForContext];
  };
  if (!current() || !NSEqualRanges(ReadClientRange(sender), target.selection) || !current()) {
    return NO;
  }
  return !target.range.length || [target.ReadAtAnchor(sender, current) isEqualToString:target.text];
}

// A stale preedit must not surface on the next key. Never reset an edit
// made while the client or server was answering the original request.
- (void)discardRestoredCompositionForEdit:(uint64_t)edit {
  if (edit != editRevision_ || composedString_.length != 0) {
    return;
  }
  undoTarget_.reset();
  [self resetConversionContext];
}

- (void)resetConversionContext {
  if (!mozcClient_) return;
  SessionCommand reset;
  reset.set_type(SessionCommand::RESET_CONTEXT);
  Output ignored;
  mozcClient_->SendCommand(reset, &ignored);
}

- (void)discardUnwrittenPreedit {
  unwrittenPreedit_.reset();
  undoTarget_.reset();
  [self resetWritingDirection];
  [self resetConversionContext];
}

- (void)invokeReconvert:(const SessionCommand *)command client:(id)sender {
  if (![self canDispatchEditingRequest:sender] || !TitiqCanSelect(clientBundle_.c_str()) ||
      unwrittenPreedit_ || composedString_.length ||
      [self hasInterruptedMark:sender]) return;
  const ActiveEdit edit = [self activeEdit];
  const auto current = [&] { return [self ownsActiveEdit:edit client:sender]; };
  if (!current()) return;
  const NSRange selectedRange = ReadClientRange(sender);
  if (selectedRange.location == NSNotFound || !current()) {
    return;
  }
  if (selectedRange.length == 0) {
    // Currently no range is selected for reconversion.  Tries to
    // invoke UNDO instead.
    [self invokeUndo:sender];
    return;
  }

  NSString *text = ReadClientText(sender, selectedRange);
  if (!text.UTF8String || !current()) {
    return;
  }
  SessionCommand sending_command = *command;
  sending_command.set_text(text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
  sending_command.set_defer_reconversion(true);
  if (command->has_text() && command->text() != sending_command.text()) {
    return;
  }

  // The text before the selection goes with the reconversion, so neither
  // Mozc nor Zenz reads the text from where the user typed last.  The same
  // privacy rules and limits as for a key apply.
  mozc::commands::Context context;
  if (edit.secure) {
    context.set_input_field_type(mozc::commands::Context::PASSWORD);
  } else if (TitiqCanRead(clientBundle_.c_str())) {
    // The caret can move in the same field without another key reaching
    // the IME. The selection must still match on both sides of the read.
    const auto sameSelection = [&] {
      return current() && NSEqualRanges(ReadClientRange(sender), selectedRange);
    };
    if (!sameSelection()) return;
    FillPrecedingContext(&context, sender, zenzReconversionPrecedingLength_, current,
                         selectedRange.location);
    if (!sameSelection()) return;
  }
  if (!current()) {
    return;
  }
  context.set_revision(edit.revision);
  Output output;
  const auto access = [self splitAccess];
  if (!mozcClient_->SendCommandWithContext(sending_command, context, &output) ||
      !output.consumed() || edit.edit != editRevision_ ||
      (output.result().value().empty() && !HasPreeditText(output.preedit()))) {
    return;
  }
  const ClientText selection{text, selectedRange, selectedRange, edit.secure};
  if (!current() || ![self client:sender stillMatches:selection]) {
    [self discardRestoredCompositionForEdit:edit.edit];
    return;
  }
  [self processOutput:&output client:sender replacing:selectedRange originalKeys:@""
              keyCode:0 access:access];
}

// The server no longer owns this composition. Retain only what we need to
// reconcile the application's mark before its next operation.
- (void)detachCompositionFrom:(id)sender start:(NSUInteger)start {
  if (sender && composedString_.length) {
    [self discardInterruptedMark:sender];
    interruptedMarks_.push_back({sender, start, [composedString_.string copy], anchoredMark_,
                                 heldPrefixLength_ != 0 || splitKey_ != nullptr});
  }
  [self clearComposedString];
  [self cancelDelayedSessionCommand];
  [self resetWritingDirection];
}

// Drop both sides of an edit that the host no longer confirms. Keep only
// the local recovery record until the next input resolves any remaining mark.
- (void)abandonComposition:(id)sender {
  mode_ = modeAfterComposition_.value_or(mode_);
  modeAfterComposition_.reset();
  [self detachCompositionFrom:sender start:anchoredMark_->origin.location];
  [self cancelCandidateUpdate];
  rendererCommand_.clear_output();
  const uint64_t revision = candidateRevision_;
  [self resetConversionContext];
  if (revision == candidateRevision_ && rendererCommand_.visible()) [self clearCandidates];
}

- (void)abandonInFlightSplit:(id)sender {
  if (splittingEdit_ != editRevision_) return;
  const bool inserting = insertingEdit_ == editRevision_;
  [self beginClientEdit];
  splittingEdit_ = editRevision_;
  if (inserting) insertingEdit_ = editRevision_;
  if (composedString_.length) {
    [self requireCompositionAnchor];
    [self abandonComposition:sender];
  } else {
    [self discardUnwrittenPreedit];
  }
}

- (void)interruptRecovery:(id)sender edit:(const ActiveEdit &)edit {
  if (edit.edit != editRevision_ || !composedString_.length) return;
  const NSUInteger start =
      edit.secure ? edit.protectedMarkStart : compositionStart_.value_or(NSNotFound);
  [self detachCompositionFrom:sender start:start];
  [self clearCandidates];
}

// Finish exactly one local mark. No server submit, learning or Undo.
- (BOOL)finishClientMark:(const CompositionToFinish &)target client:(id)sender {
  if (target.text) {
    if (![self insertString:target.text output:nullptr client:sender replacing:target.replacement]) {
      return NO;
    }
  } else {
    // The app has already finished the mark. Leave its current selection alone.
    [self clearComposedString];
    [self resetWritingDirection];
    if (rendererCommand_.has_output()) [self clearCandidates];
  }
  [self advanceContextRevision];
  return YES;
}

// The text may have changed while we were away. Do not read it or restore
// the old spelling. IMK clients without document access can ignore explicit
// ranges, so an empty insertion there could delete the entire mark.
- (BOOL)endProtectedMark:(NSRange)mark client:(id<IMKTextInput>)sender edit:(const ActiveEdit &)edit {
  const auto current = [&] {
    return [self hasInterruptedMark:sender] && [self ownsActiveEdit:edit client:sender];
  };
  if (insertingEdit_ == editRevision_) return NO;
  const auto previous = std::exchange(insertingEdit_, editRevision_);
  @try {
    if (!SupportsExplicitReplacement(sender) || !current() ||
        !NSEqualRanges(ReadClientRange(sender, true), mark) || !current()) return NO;
    [sender insertText:@"" replacementRange:NSMakeRange(NSMaxRange(mark), 0)];
  } @catch (NSException *) {
    return NO;
  } @finally {
    insertingEdit_ = previous;
  }
  if (!current()) return NO;
  const auto remaining = QueryClientRange(sender, true);
  if (!current() || !remaining || remaining->length) return NO;
  [self discardInterruptedMark:sender];
  [self advanceContextRevision];
  return YES;
}

// Failing to reconcile the old mark never authorizes a commit or an
// implicit replacement. A new character can still start outside that edit.
- (std::optional<TypingTarget>)newTypingTarget:(id<IMKTextInput>)sender
                                         edit:(const ActiveEdit &)edit {
  const auto old = [self interruptedMarkFor:sender];
  const auto current = [&] { return [self ownsActiveEdit:edit client:sender]; };
  if (!old || edit.secure || !TitiqCanSelect(clientBundle_.c_str()) || !current() ||
      old->start >= NSNotFound - old->displayed.length ||
      !SupportsExplicitReplacement(sender) || !current()) {
    return std::nullopt;
  }
  const auto reportedMark = QueryClientRange(sender, true);
  if (!current()) return std::nullopt;
  const auto range = QueryClientRange(sender, false);
  if (!range || !current()) return std::nullopt;
  const auto overlaps = [&](NSRange span) {
    return range->location < NSMaxRange(span) && NSMaxRange(*range) > span.location;
  };
  const NSRange origin = NSMakeRange(old->start, old->displayed.length);
  if (overlaps(origin)) return std::nullopt;
  // An end-caret report can extend into the suffix. A different mark
  // already covering the target belongs to the application.
  if (reportedMark && reportedMark->length && overlaps(*reportedMark) &&
      !ReportsMarkAtEnd(*reportedMark, origin.location, origin.length)) {
    return std::nullopt;
  }
  NSString *text = range->length ? ReadClientText(sender, *range) : @"";
  if (!text || !current()) return std::nullopt;
  return TypingTarget{{text, *range, *range}, reportedMark};
}

// A native character can replace the marked remainder even when a different
// range is selected. Only delegate if the field has already ended its mark.
- (BOOL)captureSplitKey:(NSString *)literal client:(id)sender pending:(SplitKey &)key {
  if (key.interrupted) {
    key.cancelled = true;
    return YES;
  }
  key.interrupted = true;
  [self abandonInFlightSplit:sender];
  // Abandoning the server edit transfers the remainder to interruptedMarks_.
  ++key.edit.edit;
  const auto current = [&] {
    return !key.cancelled && [self ownsActiveEdit:key.edit client:sender];
  };
  if (key.edit.secure || !current()) return YES;
  const auto mark = QueryClientRange(sender, true);
  if (!current() || !mark) return YES;
  if (!mark->length) return NO;
  if (!literal.length) return YES;
  const auto old = [self interruptedMarkFor:sender];
  if (!old || old->start != mark->location || old->displayed.length != mark->length ||
      !TitiqCanRead(clientBundle_.c_str())) return YES;
  const auto target = [self newTypingTarget:sender edit:key.edit];
  if (target && target->SameMark(mark) && current()) {
    key.target = target;
    key.literal = [literal copy];
  }
  return YES;
}

// Finish the mark with its own spelling before typing. Even an explicit
// replacement range is ignored by some clients. Recheck both spans after
// each mark query, since the host can edit in place without notifying IMK.
- (void)applySplitKey:(const SplitKey &)key client:(id<IMKTextInput>)sender {
  const auto old = [self interruptedMarkFor:sender];
  if (!old || !key.target || !key.literal.length) return;
  const auto current = [&] {
    return !key.cancelled && [self ownsActiveEdit:key.edit client:sender];
  };
  const auto &target = *key.target;
  const NSRange mark = *target.reportedMark;
  const NSRange range = target.selection.range;
  const auto matches = [&](NSRange selection) {
    const ClientText held{old->displayed, mark, selection};
    const ClientText selected{target.selection.text, range, selection};
    return current() && NSEqualRanges(ReadClientRange(sender), selection) &&
           [held.ReadAtAnchor(sender, current) isEqualToString:held.text] &&
           (!range.length || [selected.ReadAtAnchor(sender, current) isEqualToString:selected.text]);
  };
  @try {
    if (!current() || !SupportsExplicitReplacement(sender) || !current() ||
        !target.SameMark(QueryClientRange(sender, true)) || !matches(range)) return;
    [sender insertText:old->displayed replacementRange:mark];
    if (!current()) return;
    const auto remaining = QueryClientRange(sender, true);
    if (!remaining || remaining->length || !current()) return;
    const auto caret = QueryClientRange(sender, false);
    if (!caret || caret->location != range.location ||
        (caret->length && !NSEqualRanges(*caret, range)) || !current() ||
        !SupportsExplicitReplacement(sender) || !current()) return;
    const auto last = QueryClientRange(sender, true);
    if (!last || last->length || !matches(*caret)) return;
    [self discardInterruptedMark:sender];
    [sender insertText:key.literal replacementRange:range];
  } @catch (NSException *) {
    // Either write may already have taken effect. Never retry it.
  } @finally {
    if ([self sameEdit:key.edit client:sender]) [self advanceContextRevision];
  }
}

// This is the first operation after an interruption. Reconcile the old
// mark locally, without sending a second Submit to the replacement session.
- (BOOL)finishInterruptedMark:(id)sender {
  const auto interrupted = [self interruptedMarkFor:sender];
  if (!interrupted) return NO;
  const ActiveEdit edit = [self activeEdit];
  const auto current = [&] {
    return [self hasInterruptedMark:sender] && [self ownsActiveEdit:edit client:sender];
  };
  if (!current()) return NO;
  const auto mark = QueryClientRange(sender, true);
  if (!current() || !mark) return NO;
  if (!mark->length) {
    [self discardInterruptedMark:sender];
    [self advanceContextRevision];
    return YES;
  }

  const NSUInteger start = interrupted->start;
  NSString *displayed = interrupted->displayed;
  CompositionToFinish target;
  if (edit.secure) {
    const auto match = ResolveProtectedMark(mark, start, displayed);
    if (!match) return NO;
    if (interrupted->anchor) return [self endProtectedMark:*mark client:sender edit:edit];
    target = *match;
  } else {
    if (!TitiqCanSelect(clientBundle_.c_str())) return NO;
    ActiveEdit verified = edit;
    if (interrupted->anchor) {
      // The same mark may survive a failed undo or a change of input field.
      // Preserve the verified origin and read size across that interruption.
      const auto span = *interrupted->anchor;
      const auto status = CheckAnchoredMark(sender, span, displayed, verified, current);
      if (!current() || status == MarkStatus::kUnavailable) return NO;
      if (status == MarkStatus::kCurrent) {
        // Roll back only the original, unchanged preview. If the application
        // has edited it, the ordinary recovery below preserves its own text.
        target = {span.declinedSpelling ?: displayed,
                  NSMakeRange(span.origin.location, displayed.length)};
        return [self finishClientMark:target client:sender];
      }
    }
    verified.selection = ReadClientRange(sender);
    if (!current()) return NO;
    target = ResolveComposition(sender, verified, start, displayed, current, /*requireText=*/true);
    if (!current() || !target.text) return NO;
  }
  return [self finishClientMark:target client:sender];
}

// A replacement session must not replace an edit it could not reconstruct.
// Finish the text actually marked by the application, without asking the
// server to submit or learn the previous composition a second time.
- (BOOL)finishUnrestoredComposition:(id)sender edit:(ActiveEdit)edit {
  const auto current = [&] { return [self ownsEdit:edit client:sender]; };
  if (!current() || !composedString_.length) {
    [self interruptRecovery:sender edit:edit];
    return NO;
  }
  CompositionToFinish target{[composedString_.string copy]};
  if (anchoredMark_) {
    const auto range = [self continuingReplacement:sender];
    if (!range) return NO;
    target.replacement = *range;
  } else if (edit.secure) {
    const auto match = ResolveProtectedMark(QueryClientRange(sender, true),
                                            edit.protectedMarkStart, target.text);
    if (!match) {
      [self interruptRecovery:sender edit:edit];
      return NO;
    }
    target = *match;
  } else if (TitiqCanSelect(clientBundle_.c_str())) {
    target = ResolveComposition(sender, edit, compositionStart_.value_or(NSNotFound), target.text,
                                current);
  }
  if (!current()) {
    [self interruptRecovery:sender edit:edit];
    return NO;
  }
  // Only retry a character from the failed request at a known caret.
  return [self finishClientMark:target client:sender] && target.text != nil;
}

- (void)sendEditingCommand:(const SessionCommand &)command
                   context:(const mozc::commands::Context &)context
                    client:(id)sender {
  if (![self canDispatchEditingRequest:sender] || unwrittenPreedit_) return;
  if ([self hasInterruptedMark:sender]) {
    [self finishInterruptedMark:sender];
    return;
  }
  const auto request = [self prepareEditingRequest:sender checkForEndedMark:YES];
  if (!request) return;
  const ActiveEdit edit = *request;
  // The position query and the command can each start another edit.
  if (![self ownsActiveEdit:edit client:sender]) return;
  // Clicks may have no context. Supply the current protection state without
  // turning an absent context into an explicit normal one.
  mozc::commands::Context protectedContext;
  if (edit.secure) {
    protectedContext = context;
    protectedContext.set_input_field_type(mozc::commands::Context::PASSWORD);
  }
  Output output;
  const auto access = [self splitAccess];
  if (mozcClient_->SendCommandWithContext(
          command, edit.secure ? protectedContext : context, &output)) {
    if (![self continuesActiveEdit:edit client:sender]) return;
    [self processOutput:&output client:sender replacing:kImplicitReplacement
             originalKeys:originalString_ keyCode:0 access:access];
  } else if (output.error_code() == Output::RESTORE_FAILED) {
    [self finishUnrestoredComposition:sender edit:edit];
  }
}

- (void)toggleHiraganaKatakana:(id)sender {
  SessionCommand command;
  command.set_type(SessionCommand::TOGGLE_HIRAGANA_KATAKANA);
  // The context of a key while composing: the text around is not read.
  mozc::commands::Context context;
  [self fillKeyContext:&context];
  context.set_revision(contextRevision_);
  [self sendEditingCommand:command context:context client:sender];
}

- (BOOL)canReplaceLastCommit:(id)sender {
  const auto target = undoTarget_;
  return target && !unwrittenPreedit_ && [self canDispatchEditingRequest:sender] &&
         [self canCheckDocumentInClient:sender] &&
         [self client:sender stillMatches:target->committed] &&
         undoTarget_ && target->undo_id == undoTarget_->undo_id;
}

- (void)invokeUndo:(id)sender {
  if (![self canReplaceLastCommit:sender]) {
    return;
  }
  // A preview is read-only. Abandon it without resetting a session that
  // might already have moved on to another commit.
  const UndoTarget target = *undoTarget_;
  SessionCommand command;
  command.set_type(SessionCommand::PREPARE_UNDO);
  command.set_undo_id(target.undo_id);
  Output preview;
  if (!mozcClient_->SendCommand(command, &preview) || !target.Matches(preview) ||
      ![self canCheckDocumentInClient:sender]) {
    return;
  }
  // Query length before revalidating the caret and text: the call can reenter.
  const int32_t context = contextRevision_;
  const auto before = QueryClientLength(sender);
  if (!before || *before < NSMaxRange(target.committed.range) ||
      context != contextRevision_ || ![self canCheckDocumentInClient:sender]) return;
  const NSRange previousMark = ReadClientRange(sender, true);
  if (previousMark.length != 0 || !undoTarget_ || undoTarget_->undo_id != target.undo_id ||
      ![self canReplaceLastCommit:sender] || context != contextRevision_) {
    return;
  }

  const uint64_t edit = [self updateComposedString:&preview.preedit()
                                   liveConversion:preview.live_conversion()
                                        replacing:target.committed.range
                                       candidates:nullptr
                                     originalKeys:@""];
  const auto current = [&] {
    return edit == editRevision_ && context == contextRevision_ &&
           [self canCheckDocumentInClient:sender];
  };
  NSString *text = [composedString_.string copy];
  const int cursor = cursorPosition_;
  NSRange rollback = NSMakeRange(target.committed.range.location, text.length);
  const auto checkMark = [&](bool initial) -> UndoMark {
    const ClientText &commit = target.committed;
    if (!current() || text.length >= NSNotFound - *before) return {};
    const auto after = QueryClientLength(sender);
    if (!current() || !after) return {};
    if (*after != *before - commit.range.length + text.length) {
      if (initial && *after == *before + text.length &&
          HasInsertedUndoPreview(sender, commit, text, cursor, *after, current)) {
        rollback = NSMakeRange(commit.selection.location, text.length);
        return {.on_failure = @""};
      }
      return {};
    }
    return CheckUndoMark(sender, commit, previousMark, text, cursor, current);
  };
  UndoMark state = checkMark(/*initial=*/true);
  if (edit != editRevision_) return;
  // The span belongs to the mark, even if the client deactivates or
  // enables input protection while the undo command is in flight.
  anchoredMark_ = state.inferred;
  if (!state.accepted && anchoredMark_) {
    anchoredMark_->declinedSpelling = target.committed.text;
  }
  bool disconnected = false;
  if (state.accepted) {
    // Only this command can reverse learning. Its preedit is already marked.
    command.set_type(SessionCommand::UNDO);
    Output output;
    disconnected = !mozcClient_->SendCommand(command, &output);
    if (!disconnected && target.Matches(output)) {
      if (current()) {
        [self prepareCandidates:&output];
        [self updatePresentation:&output client:sender];
      }
      return;
    }
    state = checkMark(/*initial=*/false);
  }
  // Recommit an ambiguous, unchanged spelling so the next key cannot
  // overwrite it. The same check protects rollback after a failed request.
  if (edit != editRevision_) return;
  if (!state.on_failure) {
    // A rejected mark may still exist in the application. Reconcile it
    // before the next key can implicitly replace a different word.
    [self detachCompositionFrom:sender start:target.committed.range.location];
  } else {
    [self clearComposedString];
    [sender insertText:state.on_failure replacementRange:rollback];
  }
  if (disconnected && current()) {
    [self discardRestoredCompositionForEdit:edit];
  }
}

- (void)processOutput:(const mozc::commands::Output *)output client:(id)sender {
  [self processOutput:output
               client:sender
            replacing:kImplicitReplacement
         originalKeys:originalString_
              keyCode:0 access:[self splitAccess]];
}

- (void)processOutput:(const Output *)output
               client:(id)sender
            replacing:(NSRange)replacement
         originalKeys:(NSString *)keys
              keyCode:(uint32_t)code
               access:(RequestAccess)access {
  if (output == nullptr) {
    return;
  }
  // Only invokeUndo can apply a deletion, once and for the matching commit.
  if (!output->consumed() || output->has_deletion_range()) {
    return;
  }

  DLOG(INFO) << "IME output result=" << output->has_result()
             << " preedit=" << output->has_preedit()
             << " deletion=" << output->has_deletion_range()
             << " error=" << output->error_code();
  if (output->has_url()) {
    NSString *url = [NSString stringWithUTF8String:output->url().c_str()];
    [self openLink:[NSURL URLWithString:url]];
  }

  if (![self isInputClient:sender] || unwrittenPreedit_) return;
  const bool preedit = HasPreeditText(output->preedit());
  const bool split = output->has_result() && !output->result().value().empty() && preedit;
  if (split) {
    access.Observe([self isSecureEventInputEnabledForContext]);
    keys = @"";
  }
  if (preedit && code >= 0x20 && code <= 0x7e && (!split || output->replay_key_after_commit())) {
    keys = [keys stringByAppendingFormat:@"%c", code];
  }
  const auto previous = splittingEdit_;
  if (split) splittingEdit_ = editRevision_;
  BOOL applied = NO;
  @try {
    applied = [self applyEdit:*output client:sender replacing:replacement originalKeys:keys
                        split:split ? &access : nullptr];
  } @finally {
    splittingEdit_ = previous;
  }
  if (applied) {
    [self updatePresentation:output client:sender];
  }
}

// Limited fields have no verifiable prefix to store for a retry. Only
// this call, immediately after insertText, may place the next mark.
- (BOOL)writeImmediatePreedit:(const Output &)output
                       client:(id)sender
                         path:(TitiqSplitPath)path
                        caret:(NSRange)caret
                 originalKeys:(NSString *)keys {
  const ActiveEdit before = [self activeEdit];
  const uint64_t revision = candidateRevision_;
  const auto current = [&] {
    return [self ownsActiveEdit:before client:sender] && revision == candidateRevision_;
  };
  const auto mark = ReportedClientRange(sender, true);
  if (!mark || !current()) return NO;
  const NSRange selection = path == TitiqSplitPathCaret ? ReadClientRange(sender)
                                                        : kImplicitReplacement;
  if (!current() || !TitiqSplitAllowsImmediate(path, *mark, caret, selection)) return NO;
  const uint64_t edit = [self updateComposedString:&output.preedit()
                                    liveConversion:output.live_conversion()
                                         replacing:selection candidates:&output
                                      originalKeys:keys duringSplit:YES holding:nil];
  return [self isActiveInput:sender] && edit == editRevision_ &&
         before.revision == contextRevision_ && revision == candidateRevision_ &&
         before.secure == [self isSecureEventInputEnabledForContext];
}

// Text insertion and marked-text updates can both call back into the IME.
// Only the edit that survives both operations may finish the response.
- (RemainderWrite)writeUnwrittenPreedit:(id)sender
                             candidates:(const Output *)output
                            splitOrigin:(TitiqSplitOrigin)origin {
  if (!unwrittenPreedit_ || !unwrittenPreedit_->target ||
      checkingMark_ == editRevision_) return RemainderWrite::kFailed;
  const auto previous = std::exchange(splittingEdit_, editRevision_);
  @try {
    return [self verifyAndWriteUnwrittenPreedit:sender candidates:output
                                   splitOrigin:origin];
  } @finally {
    splittingEdit_ = previous;
  }
}

- (RemainderWrite)verifyAndWriteUnwrittenPreedit:(id)sender
                                      candidates:(const Output *)output
                                     splitOrigin:(TitiqSplitOrigin)origin {
  const ActiveEdit before = [self activeEdit];
  const auto target = *unwrittenPreedit_->target;
  const auto readable = [&] {
    return [self ownsActiveEdit:before client:sender] &&
           [self canCheckDocumentInClient:sender] && TitiqCanRead(clientBundle_.c_str());
  };
  if (!readable()) return RemainderWrite::kFailed;

  bool occupied = false;
  const auto expected = [&] {
    if (target.documentLength &&
        (QueryClientLength(sender) != target.documentLength || !readable())) return false;
    const auto mark = ReportedClientRange(sender, true);
    occupied = mark && TitiqSplitReport(*mark) == TitiqMarkReportOther;
    return mark && readable() && TitiqSplitMarkEnded(*mark, origin);
  };
  const auto previous = std::exchange(checkingMark_, editRevision_);
  // The final range/length queries can themselves move the caret. End on
  // a fresh selection check, including for apps that ignore explicit ranges.
  // Distinguish a missing caret from a different one at the failing read.
  // A second query to classify the failure could hide a move.
  bool missing = false;
  const auto atCaret = [&] {
    const auto selection = QueryClientRange(sender, false);
    if (!readable() || composedString_.length) return false;
    missing = !selection;
    return selection && NSEqualRanges(*selection, target.prefix.selection);
  };
  const auto &prefix = target.prefix;
  const bool matches = expected() && !composedString_.length &&
                       prefix.secure == before.secure && atCaret() &&
                       [ReadClientText(sender, prefix.range) isEqualToString:prefix.text] &&
                       readable() && atCaret() && expected() && atCaret();
  if (!matches && !occupied && !missing && readable()) {
    const auto mark = QueryClientRange(sender, true);
    occupied = mark && mark->length;
  }
  checkingMark_ = previous;
  if (!unwrittenPreedit_) return RemainderWrite::kFailed;
  if (occupied && [self continuesActiveEdit:before client:sender]) {
    unwrittenPreedit_ = UnwrittenPreedit{};
    return RemainderWrite::kFailed;
  }
  if (!matches) {
    return missing ? RemainderWrite::kCaretUnavailable : RemainderWrite::kFailed;
  }

  auto rest = std::move(*unwrittenPreedit_);
  // A write without a confirmed result must not be offered a second time.
  unwrittenPreedit_.reset();
  const uint64_t revision = candidateRevision_;
  const uint64_t edit = [self updateComposedString:&rest.remaining.preedit()
                                    liveConversion:rest.remaining.live_conversion()
                                        replacing:target.prefix.selection candidates:output
                                     originalKeys:rest.keys duringSplit:YES holding:nil];
  if (![self isActiveInput:sender] || edit != editRevision_ ||
      before.revision != contextRevision_ || revision != candidateRevision_) return RemainderWrite::kFailed;
  [self requireCompositionAnchor];
  // Verify that the new mark really appeared, not just that setMarkedText
  // returned. Keep the interruption guard if the app changed course.
  if (!anchoredMark_ || ![self verifyAnchoredMark:sender afterDispatch:YES]) return RemainderWrite::kFailed;
  anchoredMark_.reset();
  if (!output) [self updatePresentation:&rest.remaining client:sender];
  return [self isActiveInput:sender] && edit == editRevision_ &&
         before.revision == contextRevision_ ? RemainderWrite::kWritten : RemainderWrite::kFailed;
}

- (BOOL)applyEdit:(const Output &)output
           client:(id)sender
        replacing:(NSRange)replacement
     originalKeys:(NSString *)keys
            split:(RequestAccess *)split {
  if (replacement.location == NSNotFound) {
    const auto range = [self continuingReplacement:sender];
    if (!range) {
      if (split && composedString_.length && [self isInputClient:sender]) {
        [self abandonInFlightSplit:sender];
      }
      return NO;
    }
    replacement = *range;
  }
  [self cancelCandidateUpdate];
  rendererCommand_.clear_output();
  const uint64_t revision = candidateRevision_;

  // A field without a usable selection cannot prove where to put the
  // remainder after inserting the first clause. Keep the same mark until
  // the converter finishes the last clause. A new word is a separate edit.
  const auto path = split ? split->Observe([self isSecureEventInputEnabledForContext])
                          : TitiqSplitPathBlocked;
  // A change of protection rules out the second write. The first one
  // still needs the whole mark, even when only its range can be read.
  if (split && path == TitiqSplitPathBlocked && composedString_.length) {
    const ActiveEdit edit = [self activeEdit];
    const auto previous = std::exchange(checkingMark_, editRevision_);
    const auto mark = QueryClientRange(sender, true);
    checkingMark_ = previous;
    if (![self continuesActiveEdit:edit client:sender] || revision != candidateRevision_) return NO;
    if (!mark || mark->length != composedString_.length ||
                 (compositionStart_.value_or(NSNotFound) != NSNotFound && TitiqSplitPositionOfMark(
                     NSMakeRange(*compositionStart_, composedString_.length), *mark) ==
                     TitiqSplitPositionConflict)) {
      [self requireCompositionAnchor];
      [self abandonComposition:sender];
      return NO;
    }
  }
  const bool hold = split && composedString_.length && !output.replay_key_after_commit() &&
                    (path == TitiqSplitPathImplicit ||
                     (heldPrefixLength_ && path != TitiqSplitPathBlocked));
  if (heldPrefixLength_ && split && path == TitiqSplitPathBlocked) {
    // Protection changed during the request. Finish the entire spelling
    // once, then retire the suffix still owned by the converter.
    NSString *text = [[self heldPrefix] stringByAppendingString:
        [NSString stringWithUTF8String:output.result().value().c_str()]];
    for (const auto &segment : output.preedit().segment()) {
      text = [text stringByAppendingString:[NSString stringWithUTF8String:segment.value().c_str()]];
    }
    if ([self insertString:text output:nullptr client:sender replacing:replacement]) {
      [self resetConversionContext];
    }
    return NO;
  }
  if (heldPrefixLength_ && !HasPreeditText(output.preedit()) && output.result().value().empty()) {
    // Cancelling or deleting the editable suffix leaves the prefix intact.
    return [self insertString:[self heldPrefix] output:nullptr client:sender replacing:replacement];
  }
  // A result and the next preedit can share one response. The result
  // consumes the original target; the remaining mark owns no selection.
  if (!hold && output.has_result() &&
      (replacement.location == NSNotFound || !output.result().value().empty())) {
    if (split) {
      SplitInsertion insertion{.path = path};
      const bool current = [self commitResult:output client:sender replacing:replacement
                                         split:&insertion];
      if (!insertion.edit || ![self isActiveInput:sender] || insertion.edit != editRevision_) {
        if (!insertion.edit && composedString_.length && [self isInputClient:sender]) {
          [self abandonInFlightSplit:sender];
        }
        return NO;
      }
      const bool immediate = current && revision == candidateRevision_ &&
                             split->Observe([self isSecureEventInputEnabledForContext]) !=
                                 TitiqSplitPathBlocked;
      const bool limited = TitiqSplitUsesImmediate(path);
      if (limited || !insertion.target) {
        // A failed immediate write leaves no text to retry. The next action
        // retires the old state and checks for an app-owned mark first.
        unwrittenPreedit_ = UnwrittenPreedit{};
        if (immediate && limited &&
            [self writeImmediatePreedit:output client:sender path:path caret:insertion.caretOnly
                           originalKeys:keys]) return YES;
        if (unwrittenPreedit_) [self resetWritingDirection];
        return NO;
      }
      Output remaining;
      *remaining.mutable_preedit() = output.preedit();
      remaining.set_live_conversion(output.live_conversion());
      if (output.has_mode()) {
        remaining.set_mode(output.mode());
        if (output.status().has_comeback_mode()) {
          remaining.mutable_status()->set_comeback_mode(output.status().comeback_mode());
        }
      }
      unwrittenPreedit_ = UnwrittenPreedit{std::move(insertion.target), std::move(remaining), keys};
      if (immediate) {
        const auto placement = [self writeUnwrittenPreedit:sender candidates:&output
                                               splitOrigin:insertion.origin];
        if (placement == RemainderWrite::kWritten) return YES;
      }
      if (unwrittenPreedit_) [self resetWritingDirection];
      return NO;
    }
    if (![self commitResult:output client:sender replacing:replacement]) return NO;
    replacement = kImplicitReplacement;
  }

  if (revision != candidateRevision_) return NO;
  const int32_t context = contextRevision_;
  NSString *prefix = [self heldPrefix];
  if (hold) {
    // The reading now starts after one more committed clause.
    liveConversionAnchorLeft_.reset();
    NSString *first = [NSString stringWithUTF8String:output.result().value().c_str()];
    prefix = [prefix stringByAppendingString:first];
  }
  const uint64_t edit = [self updateComposedString:&output.preedit()
                                   liveConversion:output.live_conversion()
                                        replacing:replacement
                                       candidates:&output
                                     originalKeys:keys duringSplit:prefix.length != 0 holding:prefix];
  return edit == editRevision_ && context == contextRevision_ && revision == candidateRevision_;
}

- (void)updatePresentation:(const Output *)output client:(id)sender {
  [self scheduleCandidateUpdate];
  const uint64_t revision = candidateRevision_;

  if (output->has_mode()) {
    CompositionMode new_mode = output->mode();
    // Replacing a mark may reenter activation before the next mode reaches
    // us. Keep the return mode for as long as the temporary mode itself.
    modeAfterComposition_ = mozc::client::ModeAfterComposition(*output);
    // Do not allow HALF_ASCII with empty composition.  This should be
    // handled in the converter, but just in case.
    if (new_mode == mozc::commands::HALF_ASCII &&
        (!output->has_preedit() || output->preedit().segment_size() == 0)) {
      new_mode = mozc::commands::DIRECT;
      if (![self switchMode:new_mode client:sender]) return;
    }
    if (new_mode != mode_) {
      mode_ = new_mode;
      [self switchDisplayMode];
    }
  }

  if (output->has_launch_tool_mode()) {
    switch (output->launch_tool_mode()) {
      case mozc::commands::Output::CONFIG_DIALOG:
        MacProcess::LaunchMozcTool("config_dialog");
        break;
      case mozc::commands::Output::DICTIONARY_TOOL:
        MacProcess::LaunchMozcTool("dictionary_tool");
        break;
      case mozc::commands::Output::WORD_REGISTER_DIALOG:
        [self launchWordRegisterTool:sender];
        break;
      default:
        // do nothing
        break;
    }
  }

  // Selecting a mode can synchronously switch fields and install another
  // correction timer. The older response must never replace that timer.
  if (revision != candidateRevision_ || gRendererReceiver.currentController != self) return;
  if (output->has_callback() && output->callback().has_session_command()) {
    const Output::Callback &callback = output->callback();
    const SessionCommand &callback_command = callback.session_command();
    if (callback.has_delay_millisec() && callback.delay_millisec() > 0) {
      [self cancelDelayedSessionCommand];
      delayedSessionCommand_ = std::make_unique<SessionCommand>(callback_command);
      delayedSessionCommandClient_ = sender;
      const NSTimeInterval delay =
          static_cast<NSTimeInterval>(callback.delay_millisec()) / 1000.0;
      delayedSessionCommandTimer_ =
          [NSTimer scheduledTimerWithTimeInterval:delay
                                           target:self
                                         selector:@selector(delayedInvokeSessionCommandFromTimer:)
                                         userInfo:nil
                                          repeats:NO];
    } else {
      [self dispatchSessionCommand:&callback_command client:sender];
    }
  }
}

- (bool)hasDelayedSessionCommandForTest {
  return delayedSessionCommandTimer_ != nil;
}

- (BOOL)hasDelayedCorrection {
  return delayedSessionCommand_ &&
         delayedSessionCommand_->type() == SessionCommand::APPLY_ZENZ_LIVE_CORRECTION;
}

- (void)resumeComposition:(id)sender {
  // Only claim the reservation after verifying this edit. A new client
  // or another suspension during the read may supersede this activation.
  if (!anchoredMark_ || ![self verifyAnchoredMark:sender afterDispatch:NO]) return;
  if (delayedSessionCommandTimer_ || ![self hasDelayedCorrection] ||
      delayedSessionCommandClient_ != sender) return;
  auto command = std::move(delayedSessionCommand_);
  delayedSessionCommandClient_ = nil;
  const uint64_t edit = editRevision_;
  Output output;
  const auto access = [self splitAccess];
  const bool sent = mozcClient_->SendCommand(*command, &output);
  if (edit != editRevision_ || !anchoredMark_ || inputClient_ != sender) return;
  if (!sent || ![self isActiveInput:sender]) {
    // A dispatched check cannot be retried, even after another suspension.
    [self abandonComposition:sender];
    return;
  }
  // applyEdit verifies the same mark again before applying the reply.
  [self processOutput:&output client:sender replacing:kImplicitReplacement
             originalKeys:originalString_ keyCode:0 access:access];
}

- (void)cancelDelayedSessionCommand {
  [delayedSessionCommandTimer_ invalidate];
  delayedSessionCommandTimer_ = nil;
  delayedSessionCommand_.reset();
  delayedSessionCommandClient_ = nil;
}

- (void)delayedInvokeSessionCommandFromTimer:(NSTimer *)timer {
  if (timer != delayedSessionCommandTimer_) {
    return;
  }
  if (!delayedSessionCommand_) {
    return;
  }

  SessionCommand command = *delayedSessionCommand_;
  id sender = delayedSessionCommandClient_;
  [self cancelDelayedSessionCommand];
  [self dispatchSessionCommand:&command client:sender];
}

- (void)dispatchSessionCommand:(const SessionCommand *)command client:(id)sender {
  if (command->type() == SessionCommand::CONVERT_REVERSE) {
    [self invokeReconvert:command client:sender];
  } else if (command->type() == SessionCommand::UNDO) {
    [self invokeUndo:sender];
  } else {
    [self sendEditingCommand:*command
                     context:mozc::commands::Context::default_instance()
                      client:sender];
  }
}

#pragma mark Mozc Server methods

#pragma mark IMKServerInput Protocol
// Currently MozcImkInputController uses handleEvent:client:
// method to handle key events.  It does not support inputText:client:
// nor inputText:key:modifiers:client:.
// Because MozcImkInputController does not use IMKCandidates,
// the following methods are not needed to implement:
//   candidates
//
// The meaning of these methods are described at:
// https://developer.apple.com/documentation/inputmethodkit/imkserverinput?language=objc

- (NSAttributedString *)originalString:(id)sender {
  if (sender && ![self isInputClient:sender]) return nil;
  return [[NSAttributedString alloc] initWithString:originalString_];
}

- (void)updateComposedString:(const Preedit *)preedit {
  [self updateComposedString:preedit liveConversion:false];
}

- (void)updateComposedString:(const Preedit *)preedit
              liveConversion:(bool)live_conversion {
  [self updateComposedString:preedit
              liveConversion:live_conversion
                   replacing:kImplicitReplacement
                  candidates:nullptr
                originalKeys:originalString_];
}

- (void)clearComposedString {
  if ([self hasDelayedCorrection]) [self cancelDelayedSessionCommand];
  originalString_ = @"";
  heldPrefixLength_ = 0;
  [composedString_ deleteCharactersInRange:NSMakeRange(0, composedString_.length)];
  compositionStart_.reset();
  anchoredMark_.reset();
  cursorPosition_ = -1;
  useUnspecifiedSelectionRange_ = false;
}

- (uint64_t)updateComposedString:(const Preedit *)preedit
                  liveConversion:(bool)live_conversion
                       replacing:(NSRange)replacement
                      candidates:(const Output *)output
                    originalKeys:(NSString *)keys {
  return [self updateComposedString:preedit liveConversion:live_conversion replacing:replacement
                         candidates:output originalKeys:keys duringSplit:NO holding:nil];
}

- (uint64_t)updateComposedString:(const Preedit *)preedit
                  liveConversion:(bool)live_conversion
                       replacing:(NSRange)replacement
                      candidates:(const Output *)output
                    originalKeys:(NSString *)keys
                     duringSplit:(BOOL)split
                         holding:(NSString *)prefix {
  NSUInteger start = replacement.location;
  if (start == NSNotFound && compositionStart_) {
    start = *compositionStart_;
  } else if (!split && start == NSNotFound && preedit && HasPreeditText(*preedit) &&
             [self canCheckDocumentInClient:[self client]]) {
    const uint64_t edit = editRevision_;
    const int32_t revision = contextRevision_;
    const uint64_t update = candidateRevision_;
    start = ReadClientRange([self client]).location;
    if (editRevision_ != edit || revision != contextRevision_ || update != candidateRevision_) {
      return edit;
    }
  }

  // An interrupted range query must not make unsent text restorable.
  // Once setMarkedText starts, focus can change after the app accepts it.
  if (output) [self prepareCandidates:output];
  // If the last and the current composed string length is 0,
  // we don't update the composition.
  if (([composedString_ length] == 0) &&
      ((preedit == nullptr || preedit->segment_size() == 0))) {
    // No composition owns the cached writing direction at this point.  Clear
    // it even though there is no marked-text update to send to the client.
    [self resetWritingDirection];
    return editRevision_;
  }

  [self clearComposedString];
  if (preedit != nullptr) {
    // The thick line has the color of the text, the thin one a lighter gray.
    NSDictionary *highlightAttributes = WithUnderlineColor(
        [self markForStyle:kTSMHiliteSelectedConvertedText atRange:NSMakeRange(NSNotFound, 0)],
        NSColor.textColor);
    NSDictionary *underlineAttributes = WithUnderlineColor(
        [self markForStyle:kTSMHiliteConvertedText atRange:NSMakeRange(NSNotFound, 0)],
        NSColor.tertiaryLabelColor);

    for (size_t i = 0; i < preedit->segment_size(); ++i) {
      const Preedit::Segment &seg = preedit->segment(static_cast<int32_t>(i));
      // Live conversion shows a thin underline under the whole text, so that
      // it is not taken for committed text. The thick one is for the part
      // the next key changes (a focused segment or prediction).
      NSDictionary *attributes =
          (!live_conversion && seg.annotation() == Preedit::Segment::HIGHLIGHT)
              ? highlightAttributes
              : underlineAttributes;
      NSString *seg_string = [NSString stringWithUTF8String:seg.value().c_str()];
      NSAttributedString *seg_attributed_string =
          [[NSAttributedString alloc] initWithString:seg_string attributes:attributes];
      [composedString_ appendAttributedString:seg_attributed_string];
    }

    if (live_conversion && [composedString_ length] > 0) {
      // Live conversion is a conversion preview, not a focused-clause
      // selection.  Leaving the selection unspecified lets AppKit keep its
      // native insertion caret instead of showing Mozc's focused-clause
      // boundary as the caret.
      useUnspecifiedSelectionRange_ = true;
    } else {
      cursorPosition_ = static_cast<int>(
          prefix.length + CodePointOffsetToUtf16Offset([composedString_ string], preedit->cursor()));
    }
    if (prefix.length) {
      heldPrefixLength_ = prefix.length;
      [composedString_ insertAttributedString:[[NSAttributedString alloc]
          initWithString:prefix attributes:underlineAttributes] atIndex:0];
    }
  }
  if ([composedString_ length] == 0) {
    [self resetWritingDirection];
  } else {
    // Publish the keystrokes with their mark, after all range checks.
    originalString_ = keys;
    compositionStart_ = start;
    [self beginClientEdit];
    // Publishing a new local generation does not yet mean the native app
    // accepted its mark. Transfer the split guard across that write, too.
    if (split) splittingEdit_ = editRevision_;
  }
  // The client may reenter during setMarkedText. Return the edit we sent.
  const uint64_t edit = editRevision_;
  id sender = [self client];
  SplitKey key{};
  if (split) key.edit = [self activeEdit];
  auto *previous = std::exchange(splitKey_, split ? &key : nullptr);
  @try {
    // Abandoning the edit during this call clears the mutable local string.
    [sender setMarkedText:split ? [composedString_ copy] : composedString_
           selectionRange:[self selectionRange]
         replacementRange:replacement];
    if (key.target) [self applySplitKey:key client:sender];
  } @finally {
    splitKey_ = previous;
  }
  return edit;
}

// A host-initiated commit ends this edit. It never starts a new preedit
// or offers Undo at the cursor that the application is about to move.
- (BOOL)finishComposition:(Output &)output
         useDisplayedText:(bool)useDisplayedText
                   client:(id)sender
                     edit:(const ActiveEdit &)edit {
  if (output.error_code() == Output::RESTORE_FAILED && composedString_.length) {
    return [self finishUnrestoredComposition:sender edit:edit];
  }
  if (![self ownsEdit:edit client:sender]) return NO;
  if (useDisplayedText) {
    if (!composedString_.length) return YES;
    NSString *suffix = [composedString_.string substringFromIndex:heldPrefixLength_];
    output.mutable_result()->set_value(suffix.UTF8String);
  }
  if (!output.has_result() && !composedString_.length) return YES;
  output.clear_preedit();
  if (output.has_result()) output.mutable_result()->clear_undo_id();
  if (![self isInputClient:sender] || unwrittenPreedit_ ||
      ![self applyEdit:output client:sender replacing:kImplicitReplacement originalKeys:@"" split:nullptr]) {
    return NO;
  }
  [self clearCandidates];
  return YES;
}

- (void)commitComposition:(id)sender {
  if (![self isInputClient:sender] || unwrittenPreedit_ ||
      insertingEdit_ == editRevision_ || splittingEdit_ == editRevision_) return;
  // The application ends the input here when the user clicks elsewhere or the
  // focus moves: the cursor may leave what Titiq committed.
  [self advanceContextRevision];
  if ([self hasInterruptedMark:sender]) {
    [self finishInterruptedMark:sender];
    return;
  }
  if ([composedString_ length] == 0) {
    DLOG(INFO) << "Nothing is committed.";
    return;
  }
  SessionCommand command;
  Output output;
  command.set_type(SessionCommand::SUBMIT);
  const auto request = [self prepareEditingRequest:sender checkForEndedMark:YES];
  if (!request) return;
  const ActiveEdit edit = *request;
  // The converter commits what it would show: while Zenz checks the live
  // text, the checked text, as Enter does. Without an answer, what is shown.
  if (![self ownsEdit:edit client:sender]) return;
  const bool sent = mozcClient_->SendCommand(command, &output);
  [self finishComposition:output
         useDisplayedText:!sent || !output.has_result()
                   client:sender
                     edit:edit];
}

- (id)composedString:(id)sender {
  if (sender && ![self isInputClient:sender]) return nil;
  return composedString_;
}


- (void)clearCandidates {
  [self cancelCandidateUpdate];
  liveConversionAnchorLeft_.reset();
  rendererCommand_.set_type(RendererCommand::UPDATE);
  rendererCommand_.set_visible(false);
  rendererCommand_.clear_output();
  if (gRendererReceiver.currentController == self && mozcRenderer_) {
    mozcRenderer_->ExecCommand(rendererCommand_);
  }
}

// |selecrionRange| method is defined at IMKInputController class and
// means the position of cursor actually.
- (NSRange)selectionRange {
  if (useUnspecifiedSelectionRange_) {
    return NSMakeRange(NSNotFound, 0);
  }
  if (imkClientForTest_) {
    return NSMakeRange(cursorPosition_, 0);
  }

  return (cursorPosition_ == -1)
             ? [super selectionRange]  // default behavior defined at super class
             : NSMakeRange(cursorPosition_, 0);
}

- (void)resetWritingDirection {
  if (rendererCommand_.has_application_info() &&
      rendererCommand_.application_info().has_composition_target()) {
    rendererCommand_.mutable_application_info()
        ->mutable_composition_target()
        ->clear_vertical_writing();
  }
}

- (void)updateWritingDirectionFromAttributes:(NSDictionary *)attributes
                                    command:(RendererCommand &)command {
  // IMKTextOrientationName is returned by
  // attributesForCharacterIndex:lineHeightRectangle:.  Its NSNumber value is
  // YES for horizontal layout and NO for vertical layout.
  if (command.application_info().composition_target().has_vertical_writing()) {
    return;
  }

  id orientation = attributes[IMKTextOrientationName];
  if (![orientation isKindOfClass:[NSNumber class]]) {
    return;
  }

  command.mutable_application_info()->mutable_composition_target()->set_vertical_writing(
      ![orientation boolValue]);
}

// Use the actual host line fragment for the selected surface. The candidate
// anchor is frequently at the start of another line in a long composition.
- (void)updateCorrectionRectangleForWord:(NSString *)word
                              composing:(NSString *)composing
                                 client:(id)client
                                command:(RendererCommand &)command {
  if (!word.length || ![composing hasSuffix:word]) return;

  const NSUInteger start = composing.length - word.length;
  @try {
    if ([client respondsToSelector:@selector(firstRectForCharacterRange:actualRange:)]) {
      const NSRange marked = [client markedRange];
      if (marked.location != NSNotFound && marked.length == composing.length &&
          marked.length <= NSUIntegerMax - marked.location) {
        NSRange target = NSMakeRange(marked.location + start, word.length);
        NSRange actual = NSMakeRange(NSNotFound, 0);
        NSRect rect = [client firstRectForCharacterRange:target actualRange:&actual];
        if (actual.location == target.location && actual.length && actual.length < target.length) {
          // The word itself wraps. Point at its last visible fragment so the
          // panel below the line cannot cover the remainder of the word.
          const NSRange last = [word rangeOfComposedCharacterSequenceAtIndex:word.length - 1];
          target = NSMakeRange(target.location + last.location, last.length);
          actual = NSMakeRange(NSNotFound, 0);
          rect = [client firstRectForCharacterRange:target actualRange:&actual];
        }
        NSScreen *primary = NSScreen.screens.firstObject;
        if (primary && NSEqualRanges(target, actual) && !NSIsEmptyRect(rect)) {
          const double screen_top = NSMaxY(primary.frame);
          const double x = NSMinX(rect), y = screen_top - NSMaxY(rect);
          const double right = NSMaxX(rect), bottom = screen_top - NSMinY(rect);
          if (x >= INT32_MIN && y >= INT32_MIN && right <= INT32_MAX && bottom <= INT32_MAX &&
              x < right && y < bottom) {
            auto *box = command.mutable_correction_rectangle();
            box->set_left(std::floor(x));
            box->set_top(std::floor(y));
            box->set_right(std::ceil(right));
            box->set_bottom(std::ceil(bottom));
            return;
          }
        }
      }
    }
  } @catch (NSException *exception) {
    // Some IMK clients expose only the character-index geometry API.
  } @
  try {
    const NSRange last = [word rangeOfComposedCharacterSequenceAtIndex:word.length - 1];
    if (start + last.location > INT32_MAX) return;
    NSRect line = NSZeroRect;
    NSDictionary *attributes =
        [client attributesForCharacterIndex:static_cast<int>(start + last.location)
                        lineHeightRectangle:&line];
    if (const auto point = RendererBaseline(attributes, line); point && !NSIsEmptyRect(line)) {
      SetRendererRectangle(line, *point, command.mutable_correction_rectangle());
    }
  } @catch (NSException *exception) {
    DLOG(WARNING) << "Cannot obtain the correction's IMK geometry";
  }
}

- (void)cancelCandidateUpdate {
  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                          selector:@selector(delayedUpdateCandidates:)
                                            object:@(candidateRevision_)];
  ++candidateRevision_;
}

- (void)scheduleCandidateUpdate {
  if (!rendererCommand_.has_output()) {
    [self clearCandidates];
    return;
  }
  [self cancelCandidateUpdate];
  if (gRendererReceiver.currentController != self || !mozcRenderer_) return;

  // Chrome and other clients may give an incorrect cursor position until
  // the next run-loop turn. Keep the request identity through the query.
  [self performSelector:@selector(delayedUpdateCandidates:)
             withObject:@(candidateRevision_)
             afterDelay:0];
}

- (void)measureCandidatePosition:(RendererCommand &)command
                     anchorLeft:(std::optional<int> &)anchorLeft {
  // Snapshot only what layout needs before calling the host. Copying the
  // entire output here would duplicate every candidate on each keystroke.
  const NSInteger position = GetRendererAnchorPosition(rendererCommand_.output()) +
                             static_cast<NSInteger>(heldPrefixLength_);
  const bool hasReading = HasLiveConversionReading(rendererCommand_.output());
  const bool showPanel = showPreeditPanel_ && rendererCommand_.output().has_preedit();
  const auto *correction = mozc::renderer::mac::ActiveLiveCorrection(rendererCommand_.output());
  NSString *word = correction ? [NSString stringWithUTF8String:correction->value().c_str()] : nil;
  NSString *composing = [composedString_.string copy];
  id client = inputClient_;
  NSRect preeditRect = NSZeroRect;

  // Some applications throw an exception from
  // attributesForCharacterIndex:lineHeightRectangle:.
  DLOG(INFO) << "attributesForCharacterIndex: " << position;
  @try {
    NSDictionary *clientData =
        [client attributesForCharacterIndex:position lineHeightRectangle:&preeditRect];
    const auto point = RendererBaseline(clientData, preeditRect);
    if (!point) return;
    [self updateWritingDirectionFromAttributes:clientData command:command];

    const NSPoint baseline = *point;

    int candidate_left = baseline.x;
    if (hasReading) {
      if (!anchorLeft) anchorLeft = baseline.x;
      candidate_left = *anchorLeft;
    }

    SetRendererRectangle(
        preeditRect, NSMakePoint(candidate_left, baseline.y),
        command.mutable_preedit_rectangle());

    // A character-specific line-height rectangle is NOT the entire preedit.
    // Ask for line fragments of the marked range, keeping the established
    // candidate anchor untouched. Some IMK hosts do not implement reliable
    // full-range geometry, so failure is an optional-data path.
    if (showPanel && composing.length > 0) {
      @try {
        const NSRange marked = [client markedRange];
        const NSUInteger length = composing.length;
        if (marked.location != NSNotFound && marked.length == length &&
            marked.location <= NSUIntegerMax - marked.length &&
            length <= 1024 && position >= 0 &&
            static_cast<NSUInteger>(position) < length) {
          const NSUInteger end = NSMaxRange(marked);
          const NSRange anchor_range = NSMakeRange(
              marked.location + static_cast<NSUInteger>(position), 1);
          NSRect reference = [client
              firstRectForCharacterRange:anchor_range actualRange:nullptr];
          reference = NSRectFromCGRect(
              CGRectStandardize(NSRectToCGRect(reference)));
          if (!NSIsEmptyRect(reference)) {
            NSRect total = NSZeroRect;
            NSUInteger cursor = marked.location;
            bool complete = false;
            // Bounded by line fragments, not characters, on ordinary hosts.
            for (int fragment = 0; fragment < 64 && cursor < end;
                 ++fragment) {
              NSRange actual = NSMakeRange(NSNotFound, 0);
              NSRect part = [client
                  firstRectForCharacterRange:NSMakeRange(cursor, end - cursor)
                  actualRange:&actual];
              part = NSRectFromCGRect(
                  CGRectStandardize(NSRectToCGRect(part)));
              if (NSIsEmptyRect(part) || actual.location == NSNotFound ||
                  actual.length == 0 || actual.location > cursor ||
                  NSMaxRange(actual) <= cursor || NSMaxRange(actual) > end) {
                break;
              }
              total = cursor == marked.location ? part : NSUnionRect(total, part);
              cursor = NSMaxRange(actual);
              complete = cursor == end;
            }
            if (complete && std::isfinite(NSMinX(total)) &&
                std::isfinite(NSMaxX(total)) &&
                std::isfinite(NSMinY(total)) &&
                std::isfinite(NSMaxY(total)) &&
                std::isfinite(NSMinX(reference)) &&
                std::isfinite(NSMaxY(reference))) {
              // Use the anchor to translate and invert the Cocoa Y-axis into
              // the same legacy host coordinates as preedit_rectangle.
              const auto& anchor = command.preedit_rectangle();
              const double x0 = baseline.x - NSMinX(reference);
              const double y0 = anchor.top() + NSMaxY(reference);
              const double left = x0 + NSMinX(total);
              const double right = x0 + NSMaxX(total);
              const double top = y0 - NSMaxY(total);
              const double bottom = y0 - NSMinY(total);
              if (left < right && top < bottom &&
                  left >= std::numeric_limits<int32_t>::min() &&
                  right <= std::numeric_limits<int32_t>::max() &&
                  top >= std::numeric_limits<int32_t>::min() &&
                  bottom <= std::numeric_limits<int32_t>::max()) {
                auto* box = command
                    .mutable_conversion_status_preedit_bounds();
                box->set_left(static_cast<int32_t>(std::floor(left)));
                box->set_top(static_cast<int32_t>(std::floor(top)));
                box->set_right(static_cast<int32_t>(std::ceil(right)));
                box->set_bottom(static_cast<int32_t>(std::ceil(bottom)));
              }
            }
          }
        }
      } @catch (NSException *) {
        // The main renderer command and its anchor remain usable.
        DLOG(WARNING) << "Cannot obtain complete IMK preedit bounds";
      }
    }

    if (word) {
      [self updateCorrectionRectangleForWord:word composing:composing client:client command:command];
    }

    if (hasReading) {
      if (position == 0) {
        command.mutable_ruby_preedit_rectangle()->CopyFrom(
            command.preedit_rectangle());
      } else {
        // A passive suggestion may be anchored partway through the
        // composition. Ruby represents the reading of the entire preedit and
        // therefore needs the geometry of character index zero.
        NSRect rubyPreeditRect = NSZeroRect;
        NSDictionary *rubyClientData =
            [client attributesForCharacterIndex:0 lineHeightRectangle:&rubyPreeditRect];
        const auto rubyBaseline = RendererBaseline(rubyClientData, rubyPreeditRect);
        if (!rubyBaseline) return;
        [self updateWritingDirectionFromAttributes:rubyClientData command:command];
        SetRendererRectangle(rubyPreeditRect, *rubyBaseline,
                             command.mutable_ruby_preedit_rectangle());
      }
    }

  } @catch (NSException *) {
    LOG(ERROR) << "Cannot obtain IMK candidate geometry";
  }
}

- (void)delayedUpdateCandidates:(NSNumber *)request {
  const uint64_t revision = request.unsignedLongLongValue;
  const auto current = [&] {
    return candidateRevision_ == revision && gRendererReceiver.currentController == self &&
           mozcRenderer_;
  };
  if (!current()) return;

  // Start with a clean layout. Only the base anchor of an open list
  // belongs to the whole session. Bounds for a word or line expire on
  // every update, including when the app cannot answer a geometry query.
  RendererCommand layout;
  layout.set_type(RendererCommand::UPDATE);
  *layout.mutable_application_info() = rendererCommand_.application_info();
  layout.set_visible(ShouldDisplayRendererForOutput(rendererCommand_.output(), showPreeditPanel_));
  auto anchorLeft = liveConversionAnchorLeft_;
  if (!HasLiveConversionReading(rendererCommand_.output())) anchorLeft.reset();
  if (layout.visible()) {
    // Keep an open list still while navigating it. Some hosts report a
    // different cursor position at each selection.
    if (ShouldRecalculateRendererPosition(rendererCommand_, showPreeditPanel_)) {
      [self measureCandidatePosition:layout anchorLeft:anchorLeft];
      if (!current()) return;
    }
    if (!layout.has_preedit_rectangle()) {
      if (!rendererCommand_.visible()) return;
      *layout.mutable_preedit_rectangle() = rendererCommand_.preedit_rectangle();
    }
  }

  // A position query can finish the old mark without an IMK notification.
  if ((anchoredMark_ || layout.visible()) &&
      ![self verifyContinuingComposition:inputClient_ afterDispatch:NO]) return;
  if (!current()) return;
  layout.mutable_output()->Swap(rendererCommand_.mutable_output());
  // A previously open list can be shown again after returning to this
  // field. Its next clicks belong to the new activation.
  if (layout.output().has_candidate_window()) {
    [gRendererReceiver bindCandidateWindow:layout.mutable_output()->mutable_candidate_window()];
  }
  rendererCommand_ = std::move(layout);
  liveConversionAnchorLeft_ = anchorLeft;
  mozcRenderer_->ExecCommand(rendererCommand_);
}

- (void)updateCandidates:(const Output *)output {
  if (gRendererReceiver.currentController != self) return;
  [self prepareCandidates:output];
  [self scheduleCandidateUpdate];
}

- (void)prepareCandidates:(const Output *)output {
  if (!output) {
    rendererCommand_.clear_output();
    return;
  }
  const bool suppress_candidate_window =
      ShouldSuppressCandidateWindowForLiveConversion(
          *output, useLiveConversion_);
  if (suppress_candidate_window &&
      !output->pre_live_conversion_reading()) {
    rendererCommand_.clear_output();
    return;
  }

  rendererCommand_.set_type(RendererCommand::UPDATE);
  *rendererCommand_.mutable_output() = *output;
  if (suppress_candidate_window) {
    // Keep the pre-live reading output, but preserve the existing behavior of
    // suppressing the unfocused ordinary suggestion while live conversion is
    // enabled.
    rendererCommand_.mutable_output()->clear_candidate_window();
  }
}

- (void)openLink:(NSURL *)url {
  // Open a link specified by |url|.  Any opening link behavior should
  // call this method because it checks the capability of application.
  // On some application like login window of screensaver, opening
  // link behavior should not happen because it can cause some
  // security issues.
  if (CanOpenLink(clientBundle_)) {
    MacProcess::OpenURL(url);
  }
}

- (void)advanceContextRevision {
  undoTarget_.reset();
  if (pendingTap_ && pendingTap_->code == kVK_JIS_Kana) pendingTap_.reset();
  contextRevision_ =
      static_cast<int32_t>(static_cast<uint32_t>(contextRevision_) + 1);
}

- (BOOL)fillPrecedingContext:(mozc::commands::Context *)context
                      client:(id<IMKTextInput>)client
                  zenzLength:(uint32_t)zenzLength {
  const ActiveEdit edit = [self activeEdit];
  return FillPrecedingContext(context, client, zenzLength, [&] {
    return !edit.secure && [self ownsActiveEdit:edit client:client];
  });
}

- (void)fillKeyContext:(mozc::commands::Context *)context {
  if (suppressSuggestion_) {
    // TODO(komatsu, horo): Support Google Omnibox too.
    context->add_experimental_features("google_search_box");
  }
  if (rendererCommand_.application_info().composition_target().vertical_writing()) {
    context->set_vertical_writing(true);
  }
}

- (BOOL)isSecureEventInputEnabledForContext {
  if (secureEventInputStateForTest_ >= 0) {
    return secureEventInputStateForTest_ != 0;
  }
  return IsSecureEventInputEnabled();
}

- (void)handleKanaPress:(KeyPress)press doubleTap:(bool)pair client:(id)sender {
  // Consume a pair before calling the client, which can deliver the next
  // press while the text is being restored.
  if (pair) pendingTap_.reset();
  const uint64_t edit = editRevision_;
  const int32_t context = contextRevision_;
  const auto unchanged = [&] { return edit == editRevision_ && context == contextRevision_; };
  if (![self switchMode:mozc::commands::HIRAGANA client:sender]) return;
  [self switchDisplayMode];
  if (!pair || !unchanged()) return;
  if (composedString_.length) {
    [self toggleHiraganaKatakana:sender];
    return;
  }
  SessionCommand command;
  command.set_type(SessionCommand::CONVERT_REVERSE);
  [self invokeReconvert:&command client:sender];
  // Only a declined restoration with no newer key can start a retry.
  if (!pendingTap_ && unchanged()) pendingTap_ = press;
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
  if (event == nullptr || [event isEqual:[NSNull null]]) {
    return NO;
  }
  // Before activation (or after focus left), the host still owns this key.
  if (![self isActiveInput:sender]) return NO;
  if ([event type] == NSEventTypeCursorUpdate) {
    if (!composedString_.length) return NO;
    if (anchoredMark_ || [self isSecureEventInputEnabledForContext]) {
      // A position update alone cannot reapply an interrupted or protected
      // mark. An anchored edit may remain available to the next operation.
      [self verifyContinuingComposition:sender afterDispatch:NO];
      return NO;
    }
    [self requireCompositionAnchor];
    if (![self verifyContinuingComposition:sender afterDispatch:NO]) return NO;
    // This is only a redraw of the mark the host still owns. It neither
    // reuses the original replacement range nor starts a new edit.
    anchoredMark_.reset();
    [sender setMarkedText:composedString_
           selectionRange:[self selectionRange]
         replacementRange:kImplicitReplacement];
    return NO;
  }
  if ([event type] == NSEventTypeLeftMouseDown) {
    // The click goes to the application; the cursor may move with it, away
    // from what Titiq committed.
    [self requireCompositionAnchor];
    [self advanceContextRevision];
    if (anchoredMark_ && rendererCommand_.has_output()) [self scheduleCandidateUpdate];
    return NO;
  }
  if ([event type] != NSEventTypeKeyDown && [event type] != NSEventTypeFlagsChanged) {
    return NO;
  }
  const bool dispatch = [self canDispatchEditingRequest:sender];
  const bool classify = dispatch || (splitKey_ && splittingEdit_ == editRevision_ &&
                                     event.type == NSEventTypeKeyDown);
  // An Eisu press depends on whether a mark is still active. A standalone
  // modifier generates a key only on release. Resolve the previous mark
  // before either operation, but not on every change of modifier flags.
  KeyEvent keyEvent;
  const bool modeKey = classify && [keyCodeMap_ isModeSwitchingKey:event];
  const bool mapped =
      classify && !modeKey && [keyCodeMap_ getMozcKeyCodeFromKeyEvent:event toMozcKeyEvent:&keyEvent];
  const bool plain = !(event.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagCommand));
  const bool typing = mapped && plain && keyEvent.has_key_code() && !keyEvent.has_special_key();
  const auto special = keyEvent.special_key();
  // KeyCodeMap declines an event without characters before consulting
  // mac-specialkeys.tsv. These physical keys can still replace a mark.
  const bool physicalEdit = !mapped && event.type == NSEventTypeKeyDown &&
      (event.keyCode == kVK_Space || event.keyCode == kVK_Return ||
       event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete);
  const bool replacing = typing || (plain && (physicalEdit || special == KeyEvent::SPACE ||
      special == KeyEvent::ENTER || special == KeyEvent::BACKSPACE || special == KeyEvent::DEL));
  if (!dispatch) {
    if ([event type] == NSEventTypeKeyDown && splittingEdit_ == editRevision_) {
      if (splitKey_ && replacing) {
        // The converter still owns the suffix of a combined mark. A retry
        // can continue that edit only if we leave both sides intact.
        if (heldPrefixLength_) return YES;
        NSString *literal = typing && !(event.modifierFlags & NSEventModifierFlagOption)
                                ? event.characters : nil;
        return [self captureSplitKey:literal client:sender pending:*splitKey_];
      }
      [self abandonInFlightSplit:sender];
    } else if (insertingEdit_ == editRevision_ && [event type] == NSEventTypeKeyDown) {
      // The application is about to handle a newer key. Even if that edit
      // preserves the document length, the in-flight split no longer owns it.
      [self beginClientEdit];
      insertingEdit_ = editRevision_;
      [self resetConversionContext];
    }
    return NO;
  }

  if (!mapped && replacing) {
    const auto interrupted = [self interruptedMarkFor:sender];
    if (heldPrefixLength_ || (interrupted && interrupted->protectsSplit)) return YES;
  }
  auto access = [self splitAccess];
  if (unwrittenPreedit_ && (modeKey || mapped || [event type] == NSEventTypeKeyDown)) {
    if (checkingMark_ == editRevision_) return YES;
    const ActiveEdit before = [self activeEdit];
    access.Observe(before.secure);
    const auto result = modeKey || mapped
        ? [self writeUnwrittenPreedit:sender candidates:nullptr splitOrigin:TitiqSplitOriginUnknown]
        : RemainderWrite::kFailed;
    if (result != RemainderWrite::kWritten) {
      if (![self continuesActiveEdit:before client:sender]) return YES;
      const bool cancel = mapped && keyEvent.special_key() == KeyEvent::ESCAPE;
      const auto key = keyEvent.special_key();
      const bool navigating = mapped &&
          (key == KeyEvent::LEFT || key == KeyEvent::RIGHT ||
           key == KeyEvent::UP || key == KeyEvent::DOWN ||
           key == KeyEvent::PAGE_UP || key == KeyEvent::PAGE_DOWN ||
           key == KeyEvent::HOME || key == KeyEvent::END);
      // Return must not insert a newline while the unwritten clause waits
      // for its caret. The next action must prove the destination again.
      if (result == RemainderWrite::kCaretUnavailable && mapped && key == KeyEvent::ENTER) return YES;
      if (unwrittenPreedit_) {
        // Never delegate a replacement over the word the field refused.
        const auto previous = std::exchange(checkingMark_, editRevision_);
        const auto mark = QueryClientRange(sender, true);
        checkingMark_ = previous;
        if (![self continuesActiveEdit:before client:sender] || !unwrittenPreedit_) return YES;
        if ((mark && mark->length) || (!mark && !unwrittenPreedit_->target)) {
          unwrittenPreedit_ = UnwrittenPreedit{};
          return !navigating;
        }
      }
      if (unwrittenPreedit_ && unwrittenPreedit_->target && navigating) return NO;
      // A native action can edit the document even without changing its
      // length. Only simple navigation keeps a provable reservation.
      access.Observe([self isSecureEventInputEnabledForContext]);
      [self discardUnwrittenPreedit];
      if (cancel || ![self continuesActiveEdit:before client:sender]) return YES;
      if (!typing && !modeKey) return NO;
      if (typing) {
        // The application owns the current action if it might still have
        // its own mark. If it reports no mark, this can be a fresh IME key.
        const auto mark = QueryClientRange(sender, true);
        if (![self continuesActiveEdit:before client:sender]) return YES;
        access.Observe([self isSecureEventInputEnabledForContext]);
        if (!mark || mark->length) return NO;
      }
    }
  }
  std::optional<TypingTarget> newTarget;
  // Resolve an ended mark before routing the key. An unreadable mark
  // does not mean the application has ended it. A protected field may
  // only resolve a remaining mark through the protected recovery path.
  const bool checkCurrentMark = (modeKey || mapped) && composedString_.length;
  std::optional<ActiveEdit> verified;
  if (checkCurrentMark) {
    const bool anchored = anchoredMark_.has_value();
    const ActiveEdit before = [self activeEdit];
    access.Observe(before.secure);
    verified = modeKey ? [self verifyContinuingComposition:sender afterDispatch:NO]
                       : [self prepareEditingRequest:sender checkForEndedMark:YES];
    if (![self continuesActiveEdit:before client:sender] ||
        (anchored && ![self ownsEdit:before client:sender])) {
      return YES;
    }
  }
  if ((modeKey || mapped) && [self hasInterruptedMark:sender]) {
    const ActiveEdit before = [self activeEdit];
    access.Observe(before.secure);
    const auto interrupted = [self interruptedMarkFor:sender];
    if (![self finishInterruptedMark:sender]) {
      if (replacing && interrupted && interrupted->protectsSplit) return YES;
      if (typing && !access.RequiresProtection() && mode_ != mozc::commands::DIRECT) {
        newTarget = [self newTypingTarget:sender edit:before];
      }
      if (!newTarget) return ![self ownsActiveEdit:before client:sender];
    }
  } else if (checkCurrentMark && !verified) {
    return YES;
  }

  // Handle KANA key and EISU key.  We explicitly handles this here
  // for mode switch because some text area such like iPhoto person
  // name editor does not call setValue:forTag:client: method.
  // see:
  // http://www.google.com/support/forum/p/ime/thread?tid=3aafb74ff71a1a69&hl=ja&fid=3aafb74ff71a1a690004aa3383bc9f5d
  if ([event type] == NSEventTypeKeyDown) {
    // Measure the presses themselves, even if IMK delivered them late.
    const NSTimeInterval time = event.timestamp > 0 ? event.timestamp
                                                    : NSProcessInfo.processInfo.systemUptime;
    const KeyPress press{event.keyCode, time};
    const bool isDoubleTap = pendingTap_ && press.Follows(*pendingTap_);
    pendingTap_ = press;

    // these calling of switchMode: can be duplicated if the
    // application sends the setValue:forTag:client: and handleEvent:
    // at the same key event, but that's okay because switchMode:
    // method does nothing if the new mode is same as the current
    // mode.
    if (press.code == kVK_JIS_Kana) {
      [self handleKanaPress:press doubleTap:isDoubleTap client:sender];
    } else if (press.code == kVK_JIS_Eisu) {
      if (isDoubleTap) {
        SessionCommand command;
        command.set_type(SessionCommand::COMMIT_RAW_TEXT);
        [self sendCommand:command];
      }
      CompositionMode new_mode =
          ([composedString_ length] == 0) ? mozc::commands::DIRECT : mozc::commands::HALF_ASCII;
      if ([self switchMode:new_mode client:sender]) [self switchDisplayMode];
    }
  }

  if (modeKey) {
    // Special hack for Eisu/Kana keys.  Sometimes those key events
    // come to this method but we should ignore them because some
    // applications like PhotoShop is stuck.
    return YES;
  }

  if (!mapped) {
    // Modifier flags change (not submitted to the server yet), or
    // unsupported key pressed. An unsupported key goes to the application.
    if ([event type] == NSEventTypeKeyDown) {
      [self advanceContextRevision];
    }
    return NO;
  }

  // If the key event is turn on event, the key event has to be sent
  // to the server anyway.
  if (mode_ == mozc::commands::DIRECT && !mozcClient_->IsDirectModeCommand(keyEvent)) {
    // Yen sign special hack: although the current mode is DIRECT,
    // backslash is sent instead of yen sign for JIS yen key with no
    // modifiers.  This behavior is based on the configuration.
    if ([event keyCode] == kVK_JIS_Yen && [event modifierFlags] == 0 &&
        yenSignCharacter_ == mozc::config::Config::BACKSLASH) {
      [self commitText:"\\" client:sender];
      [self advanceContextRevision];
      return YES;
    }
    // Typed straight into the application.
    if ([event type] == NSEventTypeKeyDown) {
      [self advanceContextRevision];
    }
    return NO;
  }

  // A field change or a newer edit supersedes the key. Protection in the
  // same field still permits the key, but never its surrounding text.
  if (![self isActiveInput:sender]) return YES;
  const auto request = verified ? verified : [self prepareEditingRequest:sender];
  if (!request) return YES;
  ActiveEdit edit = *request;
  // Recovery must compare with the original edit. The key, including its
  // retry, stays protected once protection has been observed.
  access.Observe(edit.secure);
  const auto current = [&] {
    return [self continuesActiveEdit:edit client:sender];
  };
  const auto canRead = [&] {
    if (!current()) return false;
    access.Observe([self isSecureEventInputEnabledForContext]);
    return !access.RequiresProtection();
  };

  keyEvent.set_mode(mode_);
  mozc::commands::Context context;
  [self fillKeyContext:&context];
  if (!composedString_.length && TitiqCanSelect(clientBundle_.c_str()) &&
      TitiqCanRead(clientBundle_.c_str()) && canRead()) {
    uint32_t zenzLength = 0;
    if (useZenzContextAcquisition_) {
      Output testOutput;
      if (mozcClient_->TestSendKeyWithContext(keyEvent, context, &testOutput)) {
        zenzLength = testOutput.zenz_preceding_text_request_length();
      }
    }
    FillPrecedingContext(&context, sender, zenzLength, canRead);
  }

  Output output;
  const auto targetMatches = [&] {
    if (!newTarget) return true;
    if (!canRead() || !SupportsExplicitReplacement(sender) || !canRead()) return false;
    return newTarget->SameMark(QueryClientRange(sender, true)) && canRead() &&
           [self client:sender stillMatches:newTarget->selection] && canRead();
  };
  if (!targetMatches()) return YES;
  const auto send = [&] {
    if (!canRead()) {
      if (!current()) return false;
      context.clear_preceding_text();
      context.clear_zenz_preceding_text();
      context.set_input_field_type(mozc::commands::Context::PASSWORD);
    }
    context.set_revision(edit.revision);
    return mozcClient_->SendKeyWithContext(keyEvent, context, &output);
  };
  bool sent = send();
  if (!sent && output.error_code() == Output::RESTORE_FAILED) {
    // The previous composition is no longer editable. Only a fresh
    // character can begin a new one. Never repeat an editing action.
    if (access.RequiresProtection() != edit.secure) {
      [self interruptRecovery:sender edit:edit];
      return YES;
    }
    if (newTarget || ![self finishUnrestoredComposition:sender edit:edit] || !typing) {
      return YES;
    }
    // Finishing the mark changes the edit and can enable protection.
    edit = [self activeEdit];
    access.Observe(edit.secure);
    context.Clear();
    [self fillKeyContext:&context];
    output.Clear();
    sent = send();
  }
  // The server has already processed this key. Keep its edit in sync with
  // the application, checking protection again for each new document read.
  if (sent && newTarget && !targetMatches()) {
    [self discardRestoredCompositionForEdit:edit.edit];
    return YES;
  }
  if (!current()) return YES;

  // A key that goes to the application can move the cursor or change the
  // text, so what Titiq committed may no longer be right before the cursor.
  if (!sent || !output.consumed()) {
    // Native editing would also replace the prefix already submitted by
    // the converter. Leave the whole mark available for another attempt.
    if (heldPrefixLength_ && replacing) return YES;
    if ([event type] == NSEventTypeKeyDown) [self advanceContextRevision];
    return NO;
  }

  const NSRange replacement = newTarget ? newTarget->selection.range : kImplicitReplacement;
  [self processOutput:&output client:sender replacing:replacement originalKeys:originalString_
              keyCode:keyEvent.key_code() access:access];
  return YES;
}

#pragma mark ControllerCallback
- (void)sendCommand:(const SessionCommand &)command {
  [self dispatchSessionCommand:&command client:[self client]];
}

- (void)outputResult:(const mozc::commands::Output &)output {
  if (!output.has_result() || unwrittenPreedit_) return;
  const ToolResultTarget target{inputClient_, editRevision_, contextRevision_};
  id markOwner = [self client];
  if (markOwner != target.client || [self hasInterruptedMark:markOwner] ||
      ![self ownsToolResult:target]) return;
  if ([self client] != target.client || ![self ownsToolResult:target] ||
      ![self canDispatchEditingRequest:target.client] || ![self ownsToolResult:target]) return;
  const auto replacement = [self continuingReplacement:target.client toolTarget:&target];
  if (!replacement || ![self ownsToolResult:target]) return;
  [self commitResult:output client:target.client replacing:*replacement split:nullptr toolTarget:&target];
}

#pragma mark callbacks
- (IBAction)reconversionClicked:(id)sender {
  SessionCommand command;
  command.set_type(SessionCommand::CONVERT_REVERSE);
  [self invokeReconvert:&command client:[self client]];
}

- (IBAction)configClicked:(id)sender {
  MacProcess::LaunchMozcTool("config_dialog");
}

- (IBAction)dictionaryToolClicked:(id)sender {
  MacProcess::LaunchMozcTool("dictionary_tool");
}

- (IBAction)registerWordClicked:(id)sender {
  [self launchWordRegisterTool:[self client]];
}

- (IBAction)aboutDialogClicked:(id)sender {
  MacProcess::LaunchMozcTool("about_dialog");
}

+ (void)setGlobalRendererReceiver:(RendererReceiver *)rendererReceiver {
  gRendererReceiver = rendererReceiver;
}
@end

// An alias of MozcImkInputController for backward compatibility.
@implementation GoogleJapaneseInputController
@end
