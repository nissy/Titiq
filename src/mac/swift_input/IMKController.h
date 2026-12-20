// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_SWIFT_INPUT_IMK_CONTROLLER_H_
#define MOZC_MAC_SWIFT_INPUT_IMK_CONTROLLER_H_

#import <InputMethodKit/InputMethodKit.h>

#if defined(TITIQ_VERIFY_INSTANCE) && defined(__cplusplus)
#include <memory>
namespace mozc::renderer {
class RendererInterface;
}
#endif

@class RendererReceiver;

// The bundle names this class. Each build links exactly one implementation.
@interface MozcImkInputController : IMKInputController {
 @private
  IBOutlet NSMenu *menu_;
}
#if defined(TITIQ_VERIFY_INSTANCE) && defined(__cplusplus)
- (void)setRenderer:(std::unique_ptr<mozc::renderer::RendererInterface>)renderer;
- (void)handleConfig;
@property(readonly) BOOL hasDelayedSessionCommandForTest;
@property(readonly) NSInteger verifiedKeyCount;
#endif
+ (void)setGlobalRendererReceiver:(RendererReceiver *)receiver;
- (IBAction)reconversionClicked:(id)sender;
- (IBAction)configClicked:(id)sender;
- (IBAction)dictionaryToolClicked:(id)sender;
- (IBAction)registerWordClicked:(id)sender;
- (IBAction)aboutDialogClicked:(id)sender;
@end

// Both localized Config.xib files still name this class as File's Owner.
@interface GoogleJapaneseInputController : MozcImkInputController
@end

#endif  // MOZC_MAC_SWIFT_INPUT_IMK_CONTROLLER_H_
