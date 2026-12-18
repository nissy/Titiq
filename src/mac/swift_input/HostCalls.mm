// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/HostCalls.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include <string>

#include "base/mac/mac_util.h"
#include "base/mac_branding.h"
#include "mac/zenz_context_acquisition.h"

#if TITIQ_SWIFT_TRACE
#import "mac/swift_input/Trace.h"

#define TRACE_HOST(event) TitiqTrace(@"host." event)
#define TRACE_BEGIN(name)                    \
  TRACE_HOST(name " begin");                 \
  const bool unprotectedAtStart = !IsSecureEventInputEnabled()
#define TRACE_END(name, format, ...)                                                \
  do {                                                                              \
    if (!IsSecureEventInputEnabled() && unprotectedAtStart) {                       \
      TitiqTrace([NSString stringWithFormat:@"host." name " end " format, __VA_ARGS__]); \
    }                                                                               \
  } while (false)
#else
#define TRACE_HOST(event) ((void)0)
#define TRACE_BEGIN(name) ((void)0)
#define TRACE_END(name, format, ...) ((void)0)
#endif

BOOL TitiqSecureInput(void) {
  TRACE_HOST("secure begin");
  const BOOL secure = IsSecureEventInputEnabled();
#if TITIQ_SWIFT_TRACE
  if (!secure) TRACE_HOST("secure end protected=0");
#endif
  return secure;
}

NSString *TitiqFieldBundle(id client) {
  @try {
    TRACE_BEGIN("bundle");
    NSString *bundle = [[(id<IMKTextInput>)client bundleIdentifier] copy];
    TRACE_END("bundle", "present=%d", bundle != nil);
    return bundle ?: @"";
  } @catch (NSException *) {
    TRACE_HOST("bundle exception");
    return nil;
  }
}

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

BOOL TitiqSupportsReplacement(id client) {
  @try {
    TRACE_BEGIN("replacement");
    const BOOL supported =
        [(id<IMKTextInput>)client supportsProperty:kTSMDocumentSupportDocumentAccessPropertyTag];
    TRACE_END("replacement", "supported=%d", supported);
    return supported;
  } @catch (NSException *) {
    TRACE_HOST("replacement exception");
    return NO;
  }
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

BOOL TitiqReadMark(id client, NSRange *outRange) {
  @try {
    TRACE_BEGIN("mark");
    *outRange = [(id<IMKTextInput>)client markedRange];
    TRACE_END("mark", "range=%@", NSStringFromRange(*outRange));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("mark exception");
    return NO;
  }
}

BOOL TitiqReadSelection(id client, NSRange *outRange) {
  @try {
    TRACE_BEGIN("selection");
    *outRange = [(id<IMKTextInput>)client selectedRange];
    TRACE_END("selection", "range=%@", NSStringFromRange(*outRange));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("selection exception");
    return NO;
  }
}

NSInteger TitiqDocumentLength(id client) {
  @try {
    TRACE_BEGIN("length");
    const NSUInteger length = [(id<IMKTextInput>)client length];
    TRACE_END("length", "length=%lu", static_cast<unsigned long>(length));
    return length < NSNotFound ? static_cast<NSInteger>(length) : NSNotFound;
  } @catch (NSException *) {
    TRACE_HOST("length exception");
    return NSNotFound;
  }
}

NSString *TitiqReadText(id client, NSRange range, BOOL preceding, TitiqReadAnswer *outAnswer) {
  TitiqReadAnswer ignored;
  TitiqReadAnswer &answer = outAnswer ? *outAnswer : ignored;
  answer = TitiqReadAnswerUnanswered;
  @try {
    TRACE_BEGIN("read");
    NSRange actual = NSMakeRange(NSNotFound, 0);
    NSString *text = [(id<IMKTextInput>)client stringFromRange:range actualRange:&actual];
    const NSUInteger length = text ? text.length : 0;
    if (actual.location != NSNotFound) {
      const bool inside = actual.location >= range.location && actual.length <= range.length &&
                          NSMaxRange(actual) <= NSMaxRange(range);
      const bool fits = preceding ? NSMaxRange(actual) == NSMaxRange(range)
                                  : NSEqualRanges(actual, range);
      // Text that does not fill the range it is answered for contradicts it.
      const bool filled = !text || length == actual.length;
      answer = !inside || !filled ? TitiqReadAnswerContradicted
               : fits && text     ? TitiqReadAnswerMatched
                                  : TitiqReadAnswerPartial;
    }
    // Positions only: the answer carries no text.
    TRACE_END("read", "range=%@ preceding=%d present=%d length=%lu answer=%s actual=%@",
              NSStringFromRange(range), preceding, text != nil, static_cast<unsigned long>(length),
              answer == TitiqReadAnswerMatched       ? "matched"
              : answer == TitiqReadAnswerUnanswered ? "unanswered"
              : answer == TitiqReadAnswerPartial    ? "partial"
                                                     : "contradicted",
              NSStringFromRange(actual));
    if (!text || length > range.length) return nil;
    if (answer == TitiqReadAnswerPartial || answer == TitiqReadAnswerContradicted) return nil;
    // Swift String repairs unpaired surrogates. Trim only the edges of a
    // bounded prefix, and reject malformed exact reads before bridging.
    if (preceding && text.length) {
      NSUInteger start = CFStringIsSurrogateLowCharacter([text characterAtIndex:0]) ? 1 : 0;
      NSUInteger end = text.length;
      if (end > start && CFStringIsSurrogateHighCharacter([text characterAtIndex:end - 1])) --end;
      text = [text substringWithRange:NSMakeRange(start, end - start)];
    }
    return [text canBeConvertedToEncoding:NSUTF8StringEncoding] ? [text copy] : nil;
  } @catch (NSException *) {
    TRACE_HOST("read exception");
    return nil;
  }
}

BOOL TitiqInsertText(id client, NSString *text, NSRange replacement) {
  @try {
    TRACE_BEGIN("insert");
    [(id<IMKTextInput>)client insertText:text replacementRange:replacement];
    TRACE_END("insert", "length=%lu replacement=%@", static_cast<unsigned long>(text.length),
              NSStringFromRange(replacement));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("insert exception");
    return NO;
  }
}

namespace {
// The IMK dictionary for an unspecified range is independent of the document.
// Keep the system attributes, but let the host's appearance select the colors.
NSDictionary *convertedStyle;
NSDictionary *focusedStyle;

NSDictionary *MarkAttributes(IMKInputController *controller, bool focused) {
  const NSInteger style = focused ? kTSMHiliteSelectedConvertedText : kTSMHiliteConvertedText;
  NSMutableDictionary *attributes =
      [[controller markForStyle:style atRange:NSMakeRange(NSNotFound, 0)] mutableCopy];
  if (!attributes) {
    attributes = [NSMutableDictionary dictionary];
    attributes[NSUnderlineStyleAttributeName] = @(focused ? NSUnderlineStyleThick
                                                         : NSUnderlineStyleSingle);
  }
  attributes[NSUnderlineColorAttributeName] =
      focused ? NSColor.textColor : NSColor.tertiaryLabelColor;
  return [attributes copy];
}
}  // namespace

void TitiqConfigureMarkStyles(id controller) {
  convertedStyle = MarkAttributes(controller, false);
  focusedStyle = MarkAttributes(controller, true);
}

BOOL TitiqSetMarkedText(id client, NSString *text, NSRange selection, NSRange replacement,
                        NSArray<NSValue *> *highlights) {
  @try {
    NSMutableAttributedString *mark = [[NSMutableAttributedString alloc]
        initWithString:text attributes:convertedStyle ?: MarkAttributes(nil, false)];
    for (NSValue *value in highlights) {
      [mark setAttributes:focusedStyle ?: MarkAttributes(nil, true) range:value.rangeValue];
    }
    TRACE_BEGIN("setMark");
    [(id<IMKTextInput>)client setMarkedText:mark
                            selectionRange:selection
                          replacementRange:replacement];
    TRACE_END("setMark", "length=%lu selection=%@ replacement=%@",
              static_cast<unsigned long>(text.length), NSStringFromRange(selection),
              NSStringFromRange(replacement));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("setMark exception");
    return NO;
  }
}
