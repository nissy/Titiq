// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/swift_input/HostCalls.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#include "base/mac_branding.h"
#include "mac/zenz_context_acquisition.h"

BOOL TitiqSecureInput(void) {
  return IsSecureEventInputEnabled();
}

NSString *TitiqFieldBundle(id client) {
  @try {
    return [[(id<IMKTextInput>)client bundleIdentifier] copy] ?: @"";
  } @catch (NSException *) {
    return nil;
  }
}

NSString *TitiqBundlePrefix(void) { return @TITIQ_MAC_BUNDLE_ID_PREFIX; }

BOOL TitiqSupportsReplacement(id client) {
  @try {
    return [(id<IMKTextInput>)client supportsProperty:kTSMDocumentSupportDocumentAccessPropertyTag];
  } @catch (NSException *) {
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
    *outRange = [(id<IMKTextInput>)client markedRange];
    return YES;
  } @catch (NSException *) {
    return NO;
  }
}

BOOL TitiqReadSelection(id client, NSRange *outRange) {
  @try {
    *outRange = [(id<IMKTextInput>)client selectedRange];
    return YES;
  } @catch (NSException *) {
    return NO;
  }
}

NSInteger TitiqDocumentLength(id client) {
  @try {
    const NSUInteger length = [(id<IMKTextInput>)client length];
    return length < NSNotFound ? static_cast<NSInteger>(length) : NSNotFound;
  } @catch (NSException *) {
    return NSNotFound;
  }
}

NSString *TitiqReadText(id client, NSRange range, BOOL preceding) {
  @try {
    NSString *text = [[(id<IMKTextInput>)client attributedSubstringFromRange:range] string];
    if (!text || text.length > range.length) return nil;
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
    return nil;
  }
}

BOOL TitiqInsertText(id client, NSString *text, NSRange replacement) {
  @try {
    [(id<IMKTextInput>)client insertText:text replacementRange:replacement];
    return YES;
  } @catch (NSException *) {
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
    [(id<IMKTextInput>)client setMarkedText:mark
                            selectionRange:selection
                          replacementRange:replacement];
    return YES;
  } @catch (NSException *) {
    return NO;
  }
}
