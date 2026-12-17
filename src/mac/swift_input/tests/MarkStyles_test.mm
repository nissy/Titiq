// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>

#import "mac/swift_input/HostCalls.h"
#include "testing/gunit.h"

@interface MarkStyleClient : NSObject
@property(nonatomic, copy) NSAttributedString *mark;
@end

@implementation MarkStyleClient
- (void)setMarkedText:(NSAttributedString *)text
        selectionRange:(NSRange)selection
      replacementRange:(NSRange)replacement {
  self.mark = text;
}
@end

// Use IMK's own dictionaries as in the original controller's ComparePreedit.
// The clause number can change between calls. Compare its presence, not its value.
TEST(SwiftMarkStyles, PreservesSystemAttributesForNormalAndFocusedClauses) {
  IMKInputController *controller =
      [[IMKInputController alloc] initWithServer:nil delegate:nil client:nil];
  ASSERT_TRUE(controller != nil);
  TitiqConfigureMarkStyles(controller);
  MarkStyleClient *client = [[MarkStyleClient alloc] init];
  const NSRange ranges[] = {NSMakeRange(0, 1), NSMakeRange(1, 2), NSMakeRange(3, 3)};
  ASSERT_TRUE(TitiqSetMarkedText(client, @"abcdef", NSMakeRange(0, 0), NSMakeRange(NSNotFound, 0),
                                 @[ [NSValue valueWithRange:ranges[1]] ]));
  ASSERT_TRUE([client.mark.string isEqualToString:@"abcdef"]);
  for (NSRange range : ranges) {
    const bool focused = NSEqualRanges(range, ranges[1]);
    const NSInteger style = focused ? kTSMHiliteSelectedConvertedText : kTSMHiliteConvertedText;
    NSDictionary *system = [controller markForStyle:style atRange:NSMakeRange(NSNotFound, 0)];
    ASSERT_TRUE(system[NSUnderlineStyleAttributeName] != nil);
    NSRange actual;
    NSDictionary *attributes = [client.mark attributesAtIndex:range.location effectiveRange:&actual];
    EXPECT_TRUE(NSEqualRanges(actual, range));
    EXPECT_TRUE([attributes[NSUnderlineStyleAttributeName]
        isEqual:system[NSUnderlineStyleAttributeName]]);
    NSColor *color = focused ? NSColor.textColor : NSColor.tertiaryLabelColor;
    EXPECT_TRUE([attributes[NSUnderlineColorAttributeName] isEqual:color]);
    NSMutableSet *keys = [NSMutableSet setWithArray:system.allKeys];
    [keys addObject:NSUnderlineColorAttributeName];
    EXPECT_TRUE([keys isEqualToSet:[NSSet setWithArray:attributes.allKeys]]);
  }
}
