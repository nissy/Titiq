#include "session/zenz_feedback_store.h"

#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

#if defined(_WIN32)
#include <windows.h>
#endif

namespace mozc {
namespace session {
namespace {

#if defined(_WIN32)

std::wstring JoinPath(const std::wstring& lhs, const std::wstring& rhs) {
  if (lhs.empty()) {
    return rhs;
  }
  if (lhs.back() == L'\\') {
    return lhs + rhs;
  }
  return lhs + L"\\" + rhs;
}

bool EnsureDirectory(const std::wstring& path) {
  if (::CreateDirectoryW(path.c_str(), nullptr)) {
    return true;
  }
  return ::GetLastError() == ERROR_ALREADY_EXISTS;
}

std::string WideToUtf8ForTest(const std::wstring& wide) {
  if (wide.empty()) {
    return "";
  }
  const int len = ::WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                        static_cast<int>(wide.size()), nullptr,
                                        0, nullptr, nullptr);
  if (len <= 0) {
    return "";
  }
  std::string utf8(len, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                        utf8.data(), len, nullptr, nullptr);
  return utf8;
}

// The Windows feedback store lives in the Mozc user profile directory
// (SystemUtil::GetUserProfileDirectory()), so this fixture redirects the user
// profile instead of %USERPROFILE%.
class ScopedUserProfileForZenzFeedbackStoreTest {
 public:
  ScopedUserProfileForZenzFeedbackStoreTest()
      : old_profile_dir_(SystemUtil::GetUserProfileDirectory()) {
    wchar_t temp_path[MAX_PATH] = {};
    const DWORD temp_len = ::GetTempPathW(MAX_PATH, temp_path);
    if (temp_len == 0 || temp_len >= MAX_PATH) {
      return;
    }

    profile_dir_ =
        std::wstring(temp_path, temp_len) +
        L"mozc_zenz_feedback_store_test_" +
        std::to_wstring(::GetCurrentProcessId()) + L"_" +
        std::to_wstring(::GetTickCount64());

    if (!EnsureDirectory(profile_dir_)) {
      return;
    }

    const std::string profile_dir_utf8 = WideToUtf8ForTest(profile_dir_);
    if (profile_dir_utf8.empty()) {
      return;
    }
    SystemUtil::SetUserProfileDirectory(profile_dir_utf8);
    ok_ = true;
  }

  ~ScopedUserProfileForZenzFeedbackStoreTest() {
    SystemUtil::SetUserProfileDirectory(old_profile_dir_);

    ::DeleteFileW(feedback_path().c_str());
    ::RemoveDirectoryW(profile_dir_.c_str());
  }

  bool ok() const { return ok_; }

  std::wstring feedback_path() const {
    return JoinPath(profile_dir_, L"zenz_feedback.tsv");
  }

 private:
  bool ok_ = false;
  std::string old_profile_dir_;
  std::wstring profile_dir_;
};

#elif defined(__APPLE__)

class ScopedUserProfileForZenzFeedbackStoreTest {
 public:
  ScopedUserProfileForZenzFeedbackStoreTest()
      : old_profile_dir_(SystemUtil::GetUserProfileDirectory()),
        profile_dir_(mozc::testing::MakeTempDirectoryOrDie()) {
    ok_ = !profile_dir_.path().empty();
    if (ok_) {
      SystemUtil::SetUserProfileDirectory(profile_dir_.path());
    }
  }

  ~ScopedUserProfileForZenzFeedbackStoreTest() {
    SystemUtil::SetUserProfileDirectory(old_profile_dir_);
  }

  bool ok() const { return ok_; }

  std::string feedback_path() const {
    return FileUtil::JoinPath(profile_dir_.path(), "zenz_feedback.tsv");
  }

 private:
  bool ok_ = false;
  std::string old_profile_dir_;
  TempDirectory profile_dir_;
};

#endif  // defined(_WIN32) || defined(__APPLE__)

#if defined(_WIN32) || defined(__APPLE__)

// Unlike the existing per-test fixture, this guard permits switching between
// independently allocated directories while restoring the original profile
// even if a fatal assertion ends the test early.
class ScopedFeedbackProfileRestore {
 public:
  ScopedFeedbackProfileRestore()
      : previous_(SystemUtil::GetUserProfileDirectory()) {}
  ~ScopedFeedbackProfileRestore() {
    SystemUtil::SetUserProfileDirectory(previous_);
  }

 private:
  const std::string previous_;
};

#if defined(_WIN32)
// Redirect the old Windows implementation as well. A regression must never
// read, append to, or clear the real user's legacy feedback file.
class ScopedLegacyFeedbackUserProfile {
 public:
  explicit ScopedLegacyFeedbackUserProfile(const std::string& path) {
    wchar_t previous[32767] = {};
    ::SetLastError(ERROR_SUCCESS);
    const DWORD length =
        ::GetEnvironmentVariableW(L"USERPROFILE", previous, 32767);
    const DWORD error = ::GetLastError();
    if (length >= 32767 ||
        (length == 0 && error != ERROR_SUCCESS &&
         error != ERROR_ENVVAR_NOT_FOUND)) {
      return;
    }
    had_previous_ = length != 0 || error != ERROR_ENVVAR_NOT_FOUND;
    previous_.assign(previous, length);
    const std::wstring wide = std::filesystem::u8path(path).wstring();
    if (wide.empty()) {
      return;
    }
    ok_ = ::SetEnvironmentVariableW(L"USERPROFILE", wide.c_str()) != 0;
  }
  ~ScopedLegacyFeedbackUserProfile() {
    if (ok_) {
      ::SetEnvironmentVariableW(L"USERPROFILE",
                                had_previous_ ? previous_.c_str() : nullptr);
    }
  }
  bool ok() const { return ok_; }

 private:
  bool ok_ = false;
  bool had_previous_ = false;
  std::wstring previous_;
};
#endif  // defined(_WIN32)

constexpr char kClass[] = "continuation";

TEST(ZenzFeedbackStoreTest, UserProfileIsolationPreservesOtherProfiles) {
  const TempDirectory profile_a = testing::MakeTempDirectoryOrDie();
  const TempDirectory profile_b = testing::MakeTempDirectoryOrDie();
  ASSERT_NE(profile_a.path(), profile_b.path());
  const std::string path_a =
      FileUtil::JoinPath(profile_a.path(), "zenz_feedback.tsv");
  const std::string path_b =
      FileUtil::JoinPath(profile_b.path(), "zenz_feedback.tsv");
  const ScopedFeedbackProfileRestore restore_profile;

#if defined(_WIN32)
  const TempDirectory legacy = testing::MakeTempDirectoryOrDie();
  const ScopedLegacyFeedbackUserProfile legacy_profile(legacy.path());
  ASSERT_TRUE(legacy_profile.ok());
  const std::string app_data = FileUtil::JoinPath(legacy.path(), "AppData");
  const std::string local_low = FileUtil::JoinPath(app_data, "LocalLow");
  const std::string legacy_dir = FileUtil::JoinPath(local_low, "Mozc");
  ASSERT_TRUE(FileUtil::CreateDirectory(app_data).ok());
  ASSERT_TRUE(FileUtil::CreateDirectory(local_low).ok());
  ASSERT_TRUE(FileUtil::CreateDirectory(legacy_dir).ok());
  const std::string legacy_path =
      FileUtil::JoinPath(legacy_dir, "zenz_feedback.tsv");
  const std::string legacy_contents =
      "v2\taccepted\tprofile_key\tcontinuation\tlegacy_value\t\n";
  ASSERT_TRUE(FileUtil::SetContents(legacy_path, legacy_contents).ok());
#endif  // defined(_WIN32)

  // Reuse one store instance to exercise the process-wide file cache as well
  // as the path resolver. The two profiles use the same key.
  ZenzFeedbackStore store;
  SystemUtil::SetUserProfileDirectory(profile_a.path());
  ASSERT_TRUE(store.GetAcceptedCandidates("profile_key", kClass).empty());
  ASSERT_TRUE(store.RecordAccepted("profile_key", kClass, "value_a"));
  const auto a_contents = FileUtil::GetContents(path_a);
  ASSERT_TRUE(a_contents.ok());
  ASSERT_FALSE(a_contents->empty());
  EXPECT_FALSE(FileUtil::FileExists(path_b).ok());
  const auto a_candidates = store.GetAcceptedCandidates("profile_key", kClass);
  ASSERT_EQ(a_candidates.size(), 1);
  EXPECT_EQ(a_candidates[0].value, "value_a");

  SystemUtil::SetUserProfileDirectory(profile_b.path());
  EXPECT_TRUE(store.GetAcceptedCandidates("profile_key", kClass).empty());
  ASSERT_TRUE(store.RecordAccepted("profile_key", kClass, "value_b"));
  ASSERT_TRUE(FileUtil::FileExists(path_b).ok());
  EXPECT_EQ(store.Decide("profile_key", kClass, "value_a").accepted_count, 0);
  EXPECT_EQ(store.Decide("profile_key", kClass, "value_b").accepted_count, 1);

  // An unavailable profile must fail rather than fall back to another store.
  const std::string blocked = FileUtil::JoinPath(profile_b.path(), "blocked");
  ASSERT_TRUE(FileUtil::SetContents(blocked, "not a directory").ok());
  SystemUtil::SetUserProfileDirectory(blocked);
  EXPECT_FALSE(store.RecordAccepted("profile_key", kClass, "unwanted"));
  EXPECT_TRUE(store.GetAcceptedCandidates("profile_key", kClass).empty());

  SystemUtil::SetUserProfileDirectory(profile_a.path());
  const auto restored = store.GetAcceptedCandidates("profile_key", kClass);
  ASSERT_EQ(restored.size(), 1);
  EXPECT_EQ(restored[0].value, "value_a");
  EXPECT_EQ(restored[0].accepted_count, 1);
  const auto final_a = FileUtil::GetContents(path_a);
  ASSERT_TRUE(final_a.ok());
  EXPECT_EQ(*final_a, *a_contents);
#if defined(_WIN32)
  const auto final_legacy = FileUtil::GetContents(legacy_path);
  ASSERT_TRUE(final_legacy.ok());
  EXPECT_EQ(*final_legacy, legacy_contents);
#endif  // defined(_WIN32)
}

TEST(ZenzFeedbackStoreTest, WritesV2Rows) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());
  ZenzFeedbackStore store;
  ASSERT_TRUE(store.RecordAccepted("よろしく", kClass, "お願いします。"));
  store.RecordRejected("よろしく", kClass, "お願いします。",
                       "continuation_declined");
  ASSERT_TRUE(store.RecordManualBlock("よろしく", kClass, "お願いします。"));

  std::ifstream file(profile.feedback_path(), std::ios::binary);
  ASSERT_TRUE(file);
  const std::string contents((std::istreambuf_iterator<char>(file)),
                             std::istreambuf_iterator<char>());
  EXPECT_EQ(contents,
            "v2\taccepted\tよろしく\tcontinuation\tお願いします。\t\n"
            "v2\trejected\tよろしく\tcontinuation\tお願いします。\t"
            "continuation_declined\n"
            "v2\trejected\tよろしく\tcontinuation\tお願いします。\t"
            "hard_reject\n");
}

TEST(ZenzFeedbackStoreTest, ClearRemovesEveryRecord) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());
  ZenzFeedbackStore store;
  ASSERT_TRUE(store.RecordAccepted("よろしく", kClass, "お願いします。"));
  ASSERT_EQ(store.GetAcceptedCandidates("よろしく", kClass).size(), 1);
  ZenzFeedbackStore::Clear();
  EXPECT_FALSE(std::ifstream(profile.feedback_path()).good());
  EXPECT_TRUE(store.GetAcceptedCandidates("よろしく", kClass).empty());
  // And once more with nothing to remove.
  ZenzFeedbackStore::Clear();
}

TEST(ZenzFeedbackStoreTest, GetAcceptedCandidatesAllowsSingleAcceptedAndSorts) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());

  ZenzFeedbackStore store;

  // One accepted record is enough and should be returned.
  store.RecordAccepted("k", kClass, "弱い");

  store.RecordAccepted("k", kClass, "強い");
  store.RecordAccepted("k", kClass, "強い");

  // Sorted before "強い": taking counts for more than declining.
  store.RecordAccepted("k", kClass, "さらに強い");
  store.RecordAccepted("k", kClass, "さらに強い");
  store.RecordAccepted("k", kClass, "さらに強い");
  store.RecordRejected("k", kClass, "さらに強い", "continuation_declined");

  // Declined as often as taken: still offered, below the others taken twice.
  store.RecordAccepted("k", kClass, "拒否同数");
  store.RecordAccepted("k", kClass, "拒否同数");
  store.RecordRejected("k", kClass, "拒否同数", "continuation_declined");
  store.RecordRejected("k", kClass, "拒否同数", "continuation_declined");

  // A different key is ignored.
  store.RecordAccepted("other", kClass, "別キー");
  store.RecordAccepted("other", kClass, "別キー");
  store.RecordAccepted("other", kClass, "別キー");

  const std::vector<ZenzFeedbackCandidate> candidates =
      store.GetAcceptedCandidates("k", kClass);

  ASSERT_EQ(candidates.size(), 4);

  EXPECT_EQ(candidates[0].value, "さらに強い");
  EXPECT_EQ(candidates[0].accepted_count, 3);
  EXPECT_EQ(candidates[0].rejected_count, 1);

  EXPECT_EQ(candidates[1].value, "強い");
  EXPECT_EQ(candidates[1].accepted_count, 2);
  EXPECT_EQ(candidates[1].rejected_count, 0);

  EXPECT_EQ(candidates[2].value, "拒否同数");
  EXPECT_EQ(candidates[2].accepted_count, 2);
  EXPECT_EQ(candidates[2].rejected_count, 2);

  EXPECT_EQ(candidates[3].value, "弱い");
  EXPECT_EQ(candidates[3].accepted_count, 1);
  EXPECT_EQ(candidates[3].rejected_count, 0);
}

TEST(ZenzFeedbackStoreTest, GetAcceptedCandidatesExcludesDeclinedMoreThanTaken) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());

  ZenzFeedbackStore store;
  store.RecordAccepted("k", kClass, "kept");
  store.RecordAccepted("k", kClass, "dominant");
  store.RecordRejected("k", kClass, "dominant", "continuation_declined");
  store.RecordRejected("k", kClass, "dominant", "continuation_declined");
  store.RecordRejected("k", kClass, "never_taken", "continuation_declined");

  const std::vector<ZenzFeedbackCandidate> candidates =
      store.GetAcceptedCandidates("k", kClass);
  ASSERT_EQ(candidates.size(), 1);
  EXPECT_EQ(candidates[0].value, "kept");
}

TEST(ZenzFeedbackStoreTest, DecideCountsRecords) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());

  ZenzFeedbackStore store;
  ZenzFeedbackDecision decision = store.Decide("k", kClass, "v");
  EXPECT_EQ(decision.accepted_count, 0);
  EXPECT_EQ(decision.rejected_count, 0);
  EXPECT_FALSE(decision.hard_rejected);

  store.RecordRejected("k", kClass, "v", "continuation_declined");
  decision = store.Decide("k", kClass, "v");
  EXPECT_EQ(decision.accepted_count, 0);
  EXPECT_EQ(decision.rejected_count, 1);
  EXPECT_FALSE(decision.hard_rejected);

  store.RecordAccepted("k", kClass, "v");
  ASSERT_TRUE(store.RecordManualBlock("k", kClass, "v"));
  decision = store.Decide("k", kClass, "v");
  EXPECT_EQ(decision.accepted_count, 1);
  EXPECT_EQ(decision.rejected_count, 2);
  EXPECT_TRUE(decision.hard_rejected);
}

TEST(ZenzFeedbackStoreTest, ManualBlockIsPersistentAndIdempotent) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());
  ZenzFeedbackStore store;
  store.RecordAccepted("あいうえお", kClass, "愛上尾");
  EXPECT_TRUE(store.RecordManualBlock("あいうえお", kClass, "愛上尾"));
  EXPECT_TRUE(store.RecordManualBlock("あいうえお", kClass, "愛上尾"));
  EXPECT_TRUE(store.IsManuallyBlocked("あいうえお", kClass, "愛上尾"));
  EXPECT_FALSE(store.IsManuallyBlocked("あいうえお", kClass, "愛上緒"));
  EXPECT_EQ(store.Decide("あいうえお", kClass, "愛上尾").rejected_count, 1);
  // A blocked value is not offered even though it was taken before.
  EXPECT_TRUE(store.GetAcceptedCandidates("あいうえお", kClass).empty());
  EXPECT_FALSE(store.RecordManualBlock("bad\nkey", kClass, "v"));
}

TEST(ZenzFeedbackStoreTest, ContextClassesAreNotMerged) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());
  ZenzFeedbackStore store;
  ASSERT_TRUE(store.RecordAccepted("__mkdir__", kClass, "__mkdir__"));

  // Rows that Zenz live correction wrote in earlier versions.
  {
    std::ofstream file(profile.feedback_path(),
                       std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(file);
    file << "v2\taccepted\tよろしく\tempty\t宜しく\t\n"
         << "v2\taccepted\tよろしく\tjapanese_only\t宜しく\t\n"
         << "v2\taccepted\tよろしく\tlegacy\t宜しく\t\n"
         << "v2\trejected\tよろしく\tempty\tお願いします。\thard_reject\n"
         << "v2\taccepted_rollback\tよろしく\tcontinuation\tお願いします。\t"
            "undo_after_commit\n"
         << "accepted\tよろしく\traw context\tお願いします。\t\n"
         << "v2\taccepted\tよろしく\tcontinuation\tお願いします。\t\n";
  }

  const std::vector<ZenzFeedbackCandidate> candidates =
      store.GetAcceptedCandidates("よろしく", kClass);
  ASSERT_EQ(candidates.size(), 1);
  EXPECT_EQ(candidates[0].value, "お願いします。");
  EXPECT_EQ(candidates[0].accepted_count, 1);
  EXPECT_FALSE(store.IsManuallyBlocked("よろしく", kClass, "お願いします。"));
  EXPECT_EQ(store.Decide("よろしく", kClass, "宜しく").accepted_count, 0);

  EXPECT_TRUE(store.IsManuallyBlocked("よろしく", "empty", "お願いします。"));
  EXPECT_EQ(store.Decide("よろしく", "empty", "宜しく").accepted_count, 1);
}

TEST(ZenzFeedbackStoreTest, GetAcceptedCandidatesAcceptsUtf8Bom) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());

  ZenzFeedbackStore store;

  // Create the feedback directory first.  This test intentionally
  // overwrites the TSV directly to simulate a file saved by tools/editors that
  // write UTF-8 with BOM.
  store.RecordAccepted("__mkdir__", kClass, "__mkdir__");

  {
    std::ofstream file(profile.feedback_path(),
                       std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(file);
    file << "\xEF\xBB\xBF"
         << "v2\taccepted\tよろしく\tcontinuation\tお願いします。\t\n";
  }

  const std::vector<ZenzFeedbackCandidate> candidates =
      store.GetAcceptedCandidates("よろしく", kClass);

  ASSERT_EQ(candidates.size(), 1);
  EXPECT_EQ(candidates[0].value, "お願いします。");
  EXPECT_EQ(candidates[0].accepted_count, 1);
  EXPECT_EQ(candidates[0].rejected_count, 0);
}

TEST(ZenzFeedbackStoreTest, AcceptedAppendReportsSuccessAndValidationFailure) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());
  ZenzFeedbackStore store;
  EXPECT_TRUE(store.RecordAccepted("k", kClass, "v"));
  EXPECT_FALSE(store.RecordAccepted("bad\nkey", kClass, "v"));
  EXPECT_FALSE(store.RecordAccepted("k", "", "v"));
  EXPECT_FALSE(store.RecordAccepted("k", kClass, ""));
  EXPECT_EQ(store.Decide("k", kClass, "v").accepted_count, 1);
}

#if defined(_WIN32)
TEST(ZenzFeedbackStoreTest, AcceptedAppendReportsExclusiveFileLockFailure) {
  ScopedUserProfileForZenzFeedbackStoreTest profile;
  ASSERT_TRUE(profile.ok());
  ZenzFeedbackStore store;
  ASSERT_TRUE(store.RecordAccepted("k", kClass, "v"));

  const std::wstring path = profile.feedback_path();
  HANDLE lock = ::CreateFileW(path.c_str(), GENERIC_READ, 0, nullptr,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  ASSERT_NE(lock, INVALID_HANDLE_VALUE);
  EXPECT_FALSE(store.RecordAccepted("k", kClass, "v"));
  ::CloseHandle(lock);

  EXPECT_EQ(store.Decide("k", kClass, "v").accepted_count, 1);
}
#endif  // _WIN32

#else  // defined(_WIN32) || defined(__APPLE__)

TEST(ZenzFeedbackStoreTest, SkippedOnUnsupportedPlatform) {
  GTEST_SKIP()
      << "ZenzFeedbackStore persistence is supported on Windows and macOS.";
}

#endif  // defined(_WIN32) || defined(__APPLE__)

}  // namespace
}  // namespace session
}  // namespace mozc
