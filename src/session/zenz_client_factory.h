#ifndef MOZC_SESSION_ZENZ_CLIENT_FACTORY_H_
#define MOZC_SESSION_ZENZ_CLIENT_FACTORY_H_

#include <memory>
#include <string>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#include <sys/types.h>
#endif  // TARGET_OS_OSX
#endif  // __APPLE__

namespace mozc {
namespace session {

class ZenzClient;

// Creates the platform transport used by ZenzLiveCorrector.
//
// This factory keeps Session independent from concrete IPC transports.  The
// macOS uses a Unix-domain socket client with a scorer launcher. Other
// platforms get a client that is never available.
std::unique_ptr<ZenzClient> CreateZenzClient();

#if defined(__APPLE__) && TARGET_OS_OSX
namespace internal {
// Starts the asynchronous waitpid() reaper for a child owned by this process.
// Exposed for the macOS process-lifecycle regression tests; callers must pass
// only a positive PID returned by a successful child spawn.
void ReapScorerAsync(pid_t pid);

// The scorer the converter starts when nothing serves the socket: the bundled
// one, or none in the pre-install checkers' build (MOZCOT_VERIFY_INSTANCE),
// whose server directory still names the installed IME.
std::string GetMacZenzScorerLaunchPath();
}  // namespace internal
#endif  // __APPLE__ && TARGET_OS_OSX

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CLIENT_FACTORY_H_
