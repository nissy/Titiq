#ifndef MOZC_SESSION_RETIRED_PROFILE_FILES_H_
#define MOZC_SESSION_RETIRED_PROFILE_FILES_H_

namespace mozc {
namespace session {

// Removes files that earlier versions kept in the user profile and that
// nothing reads any more. Only the converter calls this, once it holds the
// server lock at startup, so tools that build a SessionHandler without their
// own profile never touch the user's files.
void RemoveRetiredProfileFiles();

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_RETIRED_PROFILE_FILES_H_
