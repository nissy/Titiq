// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
// Factual translation shared by the two manual test ports, not policy.
#pragma once

#import <AppKit/AppKit.h>

#include "absl/strings/string_view.h"
#include "protocol/commands.pb.h"
#import "mac/lifecycle_trial_swift-Swift.h"

@class KeyCodeMap;
@class TQTrialReply;
@class TQTrialList;

@interface TQCorrectionPacket : NSObject {
 @public
  mozc::commands::SessionCommand command;
}
@end

@interface TQKeyPacket : NSObject {
 @public
  mozc::commands::KeyEvent key;
}
@end

NSString* String(absl::string_view text);
mozc::commands::KeyEvent TrialModeKey(TQTrialInputMode mode);
TQTrialReply* ReplyFacts(bool ok, const mozc::commands::Output& out, TQTrialList* list = nil,
                         TQTrialDelivery delivery = TQTrialDeliveryUnknown);
TQKeyPacket* TrialKey(KeyCodeMap* map, NSEvent* event, TQTrialKeyIntent& intent);
