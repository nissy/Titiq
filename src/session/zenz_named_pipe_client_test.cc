#include "session/zenz_named_pipe_client.h"

#include <atomic>
#include <chrono>
#include <cstdint>
#include <string>
#include <thread>
#include <vector>

#include "testing/gunit.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc {
namespace session {
namespace {

TEST(ZenzNamedPipeClientTest, SkippedOutsideWindows) {
  GTEST_SKIP() << "Windows named-pipe transport only";
}

}  // namespace
}  // namespace session
}  // namespace mozc
