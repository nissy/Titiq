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

#if !defined(_WIN32)
#include <sys/un.h>
#include <unistd.h>
#endif  // !_WIN32

#if defined(__linux__) || defined(__APPLE__)
#include <sys/stat.h>
#endif  // __linux__ || __APPLE__

#if defined(__APPLE__)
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

#if defined(__linux__)
// Reject dot components as well as repeated separators.  The runtime root
// is supplied by the login environment, never constructed from input text.
bool HasUnsafePathComponents(const std::string& path) {
  if (path.size() < 2 || path[0] != '/') {
    return true;
  }
  size_t begin = 1;
  while (begin < path.size()) {
    const size_t end = path.find('/', begin);
    const size_t length = (end == std::string::npos ? path.size() : end) - begin;
    const std::string component = path.substr(begin, length);
    if (component.empty() || component == "." || component == "..") {
      return true;
    }
    if (end == std::string::npos) {
      break;
    }
    begin = end + 1;
  }
  return false;
}

std::string GetValidatedRuntimeRoot() {
  const char* const value = std::getenv("XDG_RUNTIME_DIR");
  if (value == nullptr || value[0] == '\0') {
    // Zenz is optional: refuse an endpoint rather than silently selecting a
    // persistent /tmp fallback.  A secure fallback can be added separately.
    return "";
  }
  std::string path(value);
  while (path.size() > 1 && path.back() == '/') {
    path.pop_back();
  }
  if (HasUnsafePathComponents(path)) {
    return "";
  }
  struct stat status = {};
  if (::lstat(path.c_str(), &status) != 0 ||
      !S_ISDIR(status.st_mode) || status.st_uid != ::geteuid() ||
      (status.st_mode & 07777) != 0700) {
    return "";
  }
  return path;
}
#endif  // __linux__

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
#if defined(_WIN32)
  return "";
#elif defined(__linux__)
  const std::string root = GetValidatedRuntimeRoot();
  return root.empty() ? std::string() : absl::StrCat(root, "/mozcot-zenz");
#elif defined(__APPLE__)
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
#if defined(_WIN32)
  return "";
#else
  const std::string directory = GetZenzUnixSocketDirectory();
  if (directory.empty()) {
    return "";
  }
  const std::string socket_path = absl::StrCat(directory, "/scorer.sock");
  return IsValidZenzUnixSocketPath(socket_path) ? socket_path : std::string();
#endif  // _WIN32
}

bool IsValidZenzUnixSocketPath(const absl::string_view socket_path) {
#if defined(_WIN32)
  return false;
#else
  return !socket_path.empty() &&
         socket_path.find('\0') == absl::string_view::npos &&
         socket_path.size() < sizeof(sockaddr_un::sun_path);
#endif  // _WIN32
}

void SetZenzUnixSocketDirectoryForTesting(const absl::string_view directory) {
  absl::MutexLock lock(g_directory_for_testing_mutex);
  DirectoryForTesting() = std::string(directory);
}

}  // namespace zenz
}  // namespace mozc
