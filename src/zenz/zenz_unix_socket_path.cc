#include "zenz/zenz_unix_socket_path.h"

#include <cstdint>
#include <cstdlib>
#include <string>

#include "absl/base/const_init.h"
#include "absl/base/no_destructor.h"
#include "absl/base/thread_annotations.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/synchronization/mutex.h"

#include <sys/un.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <sys/stat.h>

#include <climits>
#endif  // __APPLE__

namespace mozc {
namespace zenz {
namespace {

ABSL_CONST_INIT absl::Mutex g_directory_for_testing_mutex(absl::kConstInit);

std::string& DirectoryForTesting()
    ABSL_EXCLUSIVE_LOCKS_REQUIRED(g_directory_for_testing_mutex) {
  static absl::NoDestructor<std::string> directory;
  return *directory;
}

#if defined(__APPLE__)
std::string GetValidatedDarwinUserTempDirectory() {
  char raw[PATH_MAX] = {};
  const size_t size = ::confstr(_CS_DARWIN_USER_TEMP_DIR, raw, sizeof(raw));
  if (size == 0 || size > sizeof(raw)) {
    return "";
  }
  char canonical[PATH_MAX] = {};
  if (::realpath(raw, canonical) == nullptr) {
    return "";
  }
  struct stat status = {};
  if (::lstat(canonical, &status) != 0 || !S_ISDIR(status.st_mode) ||
      status.st_uid != ::geteuid() || (status.st_mode & 07777) != 0700) {
    return "";
  }
  return canonical;
}
#endif  // __APPLE__

}  // namespace

std::string GetZenzUnixSocketDirectory() {
  {
    absl::MutexLock lock(g_directory_for_testing_mutex);
    if (!DirectoryForTesting().empty()) {
      return DirectoryForTesting();
    }
  }
#if defined(__APPLE__)
  // Not /tmp: any local user can pre-create a predictable directory there
  // and serve a socket that receives another user's typed text.
  const std::string root = GetValidatedDarwinUserTempDirectory();
  if (root.empty()) {
    return "";
  }
#if defined(MOZCOT_VERIFY_INSTANCE)
  // Keep the pre-install checkers away from the installed IME's scorer.
  // A checker that runs scenarios side by side (live_editor_qa --jobs) gives
  // each slot its own scorer through MOZCOT_VERIFY_ZENZ_SLOT, a single digit.
  // Only this checker-only build reads the variable.
  if (const char* const slot = std::getenv("MOZCOT_VERIFY_ZENZ_SLOT");
      slot != nullptr && slot[0] >= '0' && slot[0] <= '9' && slot[1] == '\0') {
    return absl::StrCat(root, "/mozcot-verify-zenz-", slot);
  }
  return absl::StrCat(root, "/mozcot-verify-zenz");
#else   // MOZCOT_VERIFY_INSTANCE
  return absl::StrCat(root, "/mozcot-zenz");
#endif  // MOZCOT_VERIFY_INSTANCE
#else
  return absl::StrCat("/tmp/mozc_zenz_",
                      static_cast<uint64_t>(::geteuid()));
#endif
}

std::string GetZenzUnixSocketPath() {
  const std::string directory = GetZenzUnixSocketDirectory();
  if (directory.empty()) {
    return "";
  }
  const std::string socket_path = absl::StrCat(directory, "/scorer.sock");
  return IsValidZenzUnixSocketPath(socket_path) ? socket_path : std::string();
}

bool IsValidZenzUnixSocketPath(const absl::string_view socket_path) {
  return !socket_path.empty() &&
         socket_path.find('\0') == absl::string_view::npos &&
         socket_path.size() < sizeof(sockaddr_un::sun_path);
}

void SetZenzUnixSocketDirectoryForTesting(const absl::string_view directory) {
  absl::MutexLock lock(g_directory_for_testing_mutex);
  DirectoryForTesting() = std::string(directory);
}

}  // namespace zenz
}  // namespace mozc
