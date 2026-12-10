#include "session/retired_profile_files.h"

#include <memory>
#include <string>

#include "base/file_util.h"
#include "base/system_util.h"
#include "engine/engine.h"
#include "session/session_handler.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace session {
namespace {

class RetiredProfileFilesTest : public testing::TestWithTempUserProfile {
 protected:
  static std::string FeedbackPath() {
    return FileUtil::JoinPath(SystemUtil::GetUserProfileDirectory(),
                              "zenz_feedback.tsv");
  }
};

TEST_F(RetiredProfileFilesTest, RemovesTheZenzFeedbackFile) {
  ASSERT_OK(FileUtil::SetContents(FeedbackPath(), "text\n"));
  RemoveRetiredProfileFiles();
  EXPECT_FALSE(FileUtil::FileExists(FeedbackPath()).ok());
  // Nothing to remove is fine too.
  RemoveRetiredProfileFiles();
}

TEST_F(RetiredProfileFilesTest, SessionHandlerLeavesTheProfileAlone) {
  ASSERT_OK(FileUtil::SetContents(FeedbackPath(), "text\n"));
  auto handler = std::make_unique<SessionHandler>(Engine::CreateEngine());
  EXPECT_OK(FileUtil::FileExists(FeedbackPath()));
}

}  // namespace
}  // namespace session
}  // namespace mozc
