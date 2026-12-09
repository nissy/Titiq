#ifndef MOZC_ZENZ_ZENZ_UNIX_SOCKET_PATH_H_
#define MOZC_ZENZ_ZENZ_UNIX_SOCKET_PATH_H_

#include <string>

#include "absl/strings/string_view.h"

namespace mozc {
namespace zenz {

// Returns the per-user directory reserved for the local Zenz scorer socket.
// On Linux, the endpoint is under a validated XDG_RUNTIME_DIR in a dedicated
// mozcot-zenz directory.  An absent or invalid runtime root disables this
// optional endpoint (no implicit /tmp fallback).  On macOS, it is a
// mozcot-zenz directory under the per-user _CS_DARWIN_USER_TEMP_DIR, never
// /tmp, which any local user can write to.  The scorer creates and validates the private child
// directory before binding; this function does not create any directories.
std::string GetZenzUnixSocketDirectory();

// Returns the deterministic Unix-domain socket path shared by mozc_server and
// mozc_zenz_scorer. Returns an empty string on unsupported platforms or when
// the generated path cannot fit in sockaddr_un::sun_path.
std::string GetZenzUnixSocketPath();

// Returns true when |socket_path| can be represented by the native Unix-domain
// socket address structure without truncation.
bool IsValidZenzUnixSocketPath(absl::string_view socket_path);

// Makes GetZenzUnixSocketDirectory() return |directory| instead of the
// installed scorer's endpoint, so that unit tests can neither reach the scorer
// of the installed IME nor make the client launch it. An empty |directory|
// restores the default. (for unit testing)
void SetZenzUnixSocketDirectoryForTesting(absl::string_view directory);

}  // namespace zenz
}  // namespace mozc

#endif  // MOZC_ZENZ_ZENZ_UNIX_SOCKET_PATH_H_
