// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/HostCalls.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include "base/mac_branding.h"
#include "mac/zenz_context_acquisition.h"

#if TITIQ_SWIFT_TRACE
#import "mac/swift_input/Trace.h"

namespace {
thread_local bool traceHostDetails = false;
}  // namespace

#define TRACE_HOST(event) TitiqTrace(@"host." event)
#define TRACE_HOST_DETAIL(event, format, ...)                                       \
  TitiqTrace(traceHostDetails                                                       \
                 ? [NSString stringWithFormat:@"host." event " " format, __VA_ARGS__] \
                 : @"host." event)
#else
#define TRACE_HOST(event) ((void)0)
#define TRACE_HOST_DETAIL(event, format, ...) ((void)0)
#endif

BOOL TitiqSecureInput(void) {
  TRACE_HOST("secure begin");
  const BOOL secure = IsSecureEventInputEnabled();
#if TITIQ_SWIFT_TRACE
  traceHostDetails = !secure;
  TitiqTrace(secure ? @"host.secure end protected=1" : @"host.secure end protected=0");
#endif
  return secure;
}

NSString *TitiqFieldBundle(id client) {
  @try {
    TRACE_HOST("bundle begin");
    NSString *bundle = [[(id<IMKTextInput>)client bundleIdentifier] copy];
    TRACE_HOST_DETAIL("bundle end", "present=%d", bundle != nil);
    return bundle ?: @"";
  } @catch (NSException *) {
    TRACE_HOST("bundle exception");
    return nil;
  }
}

NSString *TitiqBundlePrefix(void) { return @TITIQ_MAC_BUNDLE_ID_PREFIX; }

BOOL TitiqSupportsReplacement(id client) {
  @try {
    TRACE_HOST("replacement begin");
    const BOOL supported =
        [(id<IMKTextInput>)client supportsProperty:kTSMDocumentSupportDocumentAccessPropertyTag];
    TRACE_HOST_DETAIL("replacement end", "supported=%d", supported);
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
    TRACE_HOST("mark begin");
    *outRange = [(id<IMKTextInput>)client markedRange];
    TRACE_HOST_DETAIL("mark end", "range=%@", NSStringFromRange(*outRange));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("mark exception");
    return NO;
  }
}

BOOL TitiqReadSelection(id client, NSRange *outRange) {
  @try {
    TRACE_HOST("selection begin");
    *outRange = [(id<IMKTextInput>)client selectedRange];
    TRACE_HOST_DETAIL("selection end", "range=%@", NSStringFromRange(*outRange));
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("selection exception");
    return NO;
  }
}

NSInteger TitiqDocumentLength(id client) {
  @try {
    TRACE_HOST("length begin");
    const NSUInteger length = [(id<IMKTextInput>)client length];
    TRACE_HOST_DETAIL("length end", "length=%lu", static_cast<unsigned long>(length));
    return length < NSNotFound ? static_cast<NSInteger>(length) : NSNotFound;
  } @catch (NSException *) {
    TRACE_HOST("length exception");
    return NSNotFound;
  }
}

NSString *TitiqReadText(id client, NSRange range, BOOL preceding) {
  @try {
    TRACE_HOST_DETAIL("read begin", "range=%@ preceding=%d", NSStringFromRange(range), preceding);
    NSString *text = [[(id<IMKTextInput>)client attributedSubstringFromRange:range] string];
    const NSUInteger length = text ? text.length : 0;
    TRACE_HOST_DETAIL("read end", "present=%d length=%lu", text != nil,
                      static_cast<unsigned long>(length));
    if (!text || length > range.length) return nil;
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
    TRACE_HOST_DETAIL("insert begin", "length=%lu replacement=%@",
                      static_cast<unsigned long>(text.length), NSStringFromRange(replacement));
    [(id<IMKTextInput>)client insertText:text replacementRange:replacement];
    TRACE_HOST("insert end");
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
    TRACE_HOST_DETAIL("setMark begin", "length=%lu selection=%@ replacement=%@",
                      static_cast<unsigned long>(text.length), NSStringFromRange(selection),
                      NSStringFromRange(replacement));
    [(id<IMKTextInput>)client setMarkedText:mark
                            selectionRange:selection
                          replacementRange:replacement];
    TRACE_HOST("setMark end");
    return YES;
  } @catch (NSException *) {
    TRACE_HOST("setMark exception");
    return NO;
  }
}
