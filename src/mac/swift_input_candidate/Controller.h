// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#import <InputMethodKit/InputMethodKit.h>

#include <memory>
#include <string_view>
#include "protocol/commands.pb.h"
#import "mac/lifecycle_trial_swift-Swift.h"

namespace mozc::mac_candidate {

// Optional and isolated: receives no command type or application context.
class FixtureSelectionStart {
 public:
  virtual ~FixtureSelectionStart() = default;
  virtual TQTrialDelivery Start(uint64_t session, std::string_view selection,
                                commands::Output& output) = 0;
  virtual void RecordReflection() = 0;
};

// The already-admitted endpoint only. It cannot discover or launch a service.
class Connection {
 public:
  virtual ~Connection() = default;
  virtual uint64_t Open() = 0;
  virtual TQTrialDelivery Send(const commands::Input& input, commands::Output& output) = 0;
  // Only the manual Prepared preview supplies a noninteractive snapshot.
  virtual bool ProvidesDisplayOnlyCandidates() const { return false; }
  virtual FixtureSelectionStart* SelectionFixture() { return nullptr; }
};

}  // namespace mozc::mac_candidate

@protocol TQSwiftCandidateDisplay <NSObject>
- (BOOL)drawWindow:(const mozc::commands::CandidateWindow&)window ticket:(uint64_t)ticket;
- (void)hideTicket:(uint64_t)ticket;
@end

// A host may provide these observations. No generic IMK document revision
// is assumed, and missing protection information is not read authorization.
@protocol TQSwiftHostEvidence <NSObject>
@property(nonatomic, readonly) BOOL titiqProtected;
@property(nonatomic, readonly) NSNumber* titiqRevision;
@end

@interface TQSwiftInputController : IMKInputController
// The isolated driver calls the same factory/SDK entry, but explicitly
// substitutes a local endpoint, editor and drawing sink. Never registers IMK.
+ (instancetype)isolatedControllerWithClient:(id)client
                                   endpoint:(std::unique_ptr<mozc::mac_candidate::Connection>)endpoint
                                    display:(id<TQSwiftCandidateDisplay>)display;
- (void)candidateRow:(int32_t)row ticket:(uint64_t)ticket client:(id)client;
@end
