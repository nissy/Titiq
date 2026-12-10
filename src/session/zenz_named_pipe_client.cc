#include "session/zenz_named_pipe_client.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <limits>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc {
namespace session {
namespace {

using ::mozc::zenz::kZenzWireKindRequest;
using ::mozc::zenz::kZenzWireKindResponse;
using ::mozc::zenz::kZenzWireMagic;
using ::mozc::zenz::kZenzWireStatusOk;
using ::mozc::zenz::kZenzWireStatusTimeout;
using ::mozc::zenz::kZenzWireVersion;
using ::mozc::zenz::ZenzWireRequestHeader;
using ::mozc::zenz::ZenzWireResponseHeader;

}  // namespace

ZenzNamedPipeClient::ZenzNamedPipeClient(
    uint32_t transport_safety_timeout_msec)
    : transport_safety_timeout_msec_(
          std::max<uint32_t>(1, transport_safety_timeout_msec)) {}

bool ZenzNamedPipeClient::IsAvailable() const {
  return false;
}

ZenzLiveResponse ZenzNamedPipeClient::Convert(
    const ZenzLiveRequest& request) {
  ZenzLiveResponse response;
  response.generation = request.generation;
  response.key = request.key;

  response.ok = false;
  response.debug = "named_pipe_only_supported_on_windows";
  return response;
}

}  // namespace session
}  // namespace mozc
