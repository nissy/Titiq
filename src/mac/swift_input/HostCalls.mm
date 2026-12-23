// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/HostCalls.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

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

BOOL TitiqClientWindowLevel(id client, int32_t *outLevel) {
  @try {
    if (![client respondsToSelector:@selector(windowLevel)]) return NO;
    TRACE_BEGIN("windowLevel");
    const CGWindowLevel level = [(id<IMKTextInput>)client windowLevel];
    TRACE_END("windowLevel", "level=%d", level);
    *outLevel = level;
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("windowLevel exception");
    return NO;
  }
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
    // No text is no answer, whatever range comes with it (#435).
    if (text && actual.location != NSNotFound) {
      const bool inside = actual.location >= range.location && actual.length <= range.length &&
                          NSMaxRange(actual) <= NSMaxRange(range);
      const bool fits = preceding ? NSMaxRange(actual) == NSMaxRange(range)
                                  : NSEqualRanges(actual, range);
      // Text that does not fill the range it is answered for contradicts it.
      const bool filled = length == actual.length;
      answer = !inside || !filled ? TitiqReadAnswerContradicted
               : fits             ? TitiqReadAnswerMatched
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

BOOL TitiqSetMarkedText(id client, NSAttributedString *mark, NSRange selection,
                        NSRange replacement) {
  @try {
    TRACE_BEGIN("setMark");
    [(id<IMKTextInput>)client setMarkedText:mark
                            selectionRange:selection
                          replacementRange:replacement];
    TRACE_END("setMark", "length=%lu selection=%@ replacement=%@",
              static_cast<unsigned long>(mark.length), NSStringFromRange(selection),
              NSStringFromRange(replacement));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("setMark exception");
    return NO;
  }
}
