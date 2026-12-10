#include "session/retired_profile_files.h"

#include <string>

#include "base/file_util.h"
#include "base/system_util.h"

namespace mozc {
namespace session {

void RemoveRetiredProfileFiles() {
  const std::string profile = SystemUtil::GetUserProfileDirectory();
  if (profile.empty()) {
    return;
  }
  // What the user did with the continuations Zenz offered after a commit:
  // committed text, of a feature that is gone.
  FileUtil::UnlinkIfExists(FileUtil::JoinPath(profile, "zenz_feedback.tsv"))
      .IgnoreError();
}

}  // namespace session
}  // namespace mozc
