#include "zenz/zenz_unix_socket_path.h"

#include <string>

#if defined(__APPLE__)
#include <climits>
#include <cstdlib>
#include <unistd.h>
#endif  // __APPLE__

#include "testing/gunit.h"

namespace mozc {
namespace zenz {
namespace {

TEST(ZenzUnixSocketPathTest, RejectsEmptyAndEmbeddedNullPaths) {
  EXPECT_FALSE(IsValidZenzUnixSocketPath(""));

  const std::string embedded_null("/tmp/mozc\0zenz", 14);
  EXPECT_FALSE(IsValidZenzUnixSocketPath(embedded_null));
}

// gtest_main moves the endpoint for tests on macOS. Restores the default
// within a scope, so that the production endpoint can be checked.
class ScopedDefaultDirectory final {
 public:
  ScopedDefaultDirectory() : saved_(GetZenzUnixSocketDirectory()) {
    SetZenzUnixSocketDirectoryForTesting("");
  }
  ~ScopedDefaultDirectory() { SetZenzUnixSocketDirectoryForTesting(saved_); }
  ScopedDefaultDirectory(const ScopedDefaultDirectory&) = delete;
  ScopedDefaultDirectory& operator=(const ScopedDefaultDirectory&) = delete;

 private:
  const std::string saved_;
};

TEST(ZenzUnixSocketPathTest, ReturnsPlatformEndpoint) {
  const ScopedDefaultDirectory default_directory;
  const std::string directory = GetZenzUnixSocketDirectory();
  const std::string socket_path = GetZenzUnixSocketPath();

#if defined(__APPLE__)
  EXPECT_FALSE(directory.empty());
  EXPECT_FALSE(socket_path.empty());
  char raw[PATH_MAX] = {};
  ASSERT_GT(::confstr(_CS_DARWIN_USER_TEMP_DIR, raw, sizeof(raw)), 0);
  char canonical[PATH_MAX] = {};
  ASSERT_NE(::realpath(raw, canonical), nullptr);
#if defined(MOZCOT_VERIFY_INSTANCE)
  EXPECT_EQ(directory.find(std::string(canonical) + "/mozcot-verify-zenz"), 0);
#else   // MOZCOT_VERIFY_INSTANCE
  EXPECT_EQ(directory, std::string(canonical) + "/mozcot-zenz");
#endif  // MOZCOT_VERIFY_INSTANCE
  EXPECT_EQ(socket_path, directory + "/scorer.sock");
  EXPECT_TRUE(IsValidZenzUnixSocketPath(socket_path));
#else   // __APPLE__
  // No scorer elsewhere, and never a /tmp fallback.
  EXPECT_TRUE(directory.empty());
  EXPECT_TRUE(socket_path.empty());
#endif  // __APPLE__
}

TEST(ZenzUnixSocketPathTest, DirectoryCanBeReplacedForTesting) {
  const ScopedDefaultDirectory default_directory;
  const std::string production = GetZenzUnixSocketDirectory();

  SetZenzUnixSocketDirectoryForTesting("/tmp/mozcot_test_endpoint");
  EXPECT_EQ(GetZenzUnixSocketDirectory(), "/tmp/mozcot_test_endpoint");
  EXPECT_EQ(GetZenzUnixSocketPath(), "/tmp/mozcot_test_endpoint/scorer.sock");

  // A directory too long for sockaddr_un leaves no endpoint.
  SetZenzUnixSocketDirectoryForTesting("/" + std::string(200, 'a'));
  EXPECT_TRUE(GetZenzUnixSocketPath().empty());

  SetZenzUnixSocketDirectoryForTesting("");
  EXPECT_EQ(GetZenzUnixSocketDirectory(), production);
}

TEST(ZenzUnixSocketPathTest, IsDeterministicWithinProcess) {
  EXPECT_EQ(GetZenzUnixSocketDirectory(), GetZenzUnixSocketDirectory());
  EXPECT_EQ(GetZenzUnixSocketPath(), GetZenzUnixSocketPath());
}

}  // namespace
}  // namespace zenz
}  // namespace mozc
