// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "client/client.h"
#include "engine/engine.h"
#include "ipc/ipc.h"
#include "mac/lifecycle_trial/WireFacts.h"
#include "mac/swift_input_candidate/Controller.h"
#include "session/session_handler.h"

namespace mozc::mac_trial {
class SingleWire final : public mozc::IPCClientFactoryInterface {
 public:
  enum class Fault {
    kNone, kBefore, kLost, kWrongId, kMissingConsumed, kUnsupported, kUnknownEnum, kMalformed,
    kNoEndpoint, kUnverified, kOtherGeneration, kForeignReply, kStaleReply,
  };

  struct CallRecord {
    commands::Input input;
    bool evaluated = false;
    bool evaluation_result = false;
    size_t engine_candidate_rows = 0;
  };

  explicit SingleWire(std::unique_ptr<Engine> engine) : handler_(std::move(engine)) {}
  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view name) override;
  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view name, absl::string_view path) override;
  std::unique_ptr<mac_candidate::Connection> MakeEndpoint(bool useSystemAdmission = false);
  std::unique_ptr<mac_candidate::Connection> MakePassivePreviewEndpoint();
  std::unique_ptr<client::Client::PreparedEdit> Prepare(client::Client& client, bool useSystemAdmission);
  client::Client::EditDelivery SendPassivePreview(
      client::Client& target, client::Client::PreparedEdit& edit,
      const commands::Input& input, commands::Output& output);

  Fault fault = Fault::kNone;
  std::vector<CallRecord> calls;
  int starts = 0;
  int channels = 0;
  int editor_calls = 0;
  int forced_stops = 0;
  int legacy_factory = 0;
  int openings = 0;
  int admitted_fixture = 0;
  client::Client::EditDelivery setup = client::Client::EditDelivery::kNotSent;
  client::Client::EditDelivery latest = client::Client::EditDelivery::kNotSent;
  bool invalid_exposed = false;

 private:
  class Channel;
  SessionHandler handler_;
};
}  // namespace mozc::mac_trial

@interface TQPreparedClient : NSObject
+ (instancetype)prepareWithWire:(mozc::mac_trial::SingleWire*)wire;
- (TQTrialReply*)send:(TQKeyPacket*)packet secure:(BOOL)secure;
@end
