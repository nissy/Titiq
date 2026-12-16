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
@end

namespace mozc::mac_candidate {

// The offscreen fixtures use the actual SDK class without registering it.
// Keep fixture construction and candidate clicks off the SDK selector surface.
TQSwiftInputController* MakeIsolatedController(
    id client, std::unique_ptr<Connection> endpoint,
    id<TQSwiftCandidateDisplay> display);
void SelectIsolatedCandidate(TQSwiftInputController* controller, int32_t row,
                             uint64_t ticket, id client);

#if defined(TITIQ_VERIFY_INSTANCE)
// The direct local-port regression owns this trace until the controllers
// and their Prepared Edits are gone. No tap exists in non-verify builds.
struct LocalPortProbeState {
  TQTrialEdit* capturedEdit = nil;
  TQTrialQuery* capturedQuery = nil;
  BOOL armCommit = NO;
  BOOL invalidated = NO;
  NSUInteger authorizationCalls = 0;
  NSUInteger gettersAtInvalidation = 0;
  NSUInteger readBlocksAfterInvalidation = 0;
  TQTrialWrite armedOfferResult = TQTrialWriteNotOffered;
};

// Without a trace this constructs the same physically unbound port used by
// normal SDK initialization. A trace requires a real isolated endpoint.
TQSwiftInputController* MakeLocalPortProbeController(
    id client, std::unique_ptr<Connection> endpoint,
    id<TQSwiftCandidateDisplay> display, LocalPortProbeState* trace,
    __weak id<TQTrialPort>* observed_port,
    NSUInteger (^getters)(id host));
#endif

}  // namespace mozc::mac_candidate
