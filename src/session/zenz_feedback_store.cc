#include "session/zenz_feedback_store.h"

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <istream>
#include <map>
#include <mutex>
#include <ostream>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/file_stream.h"
#include "base/file_util.h"
#include "base/system_util.h"

#if defined(_WIN32)
#include <windows.h>
#elif defined(__APPLE__)
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace mozc {
namespace session {
namespace {

// Taking a continuation counts for more than declining it, so a value taken
// as often as it was declined stays first among the values for its key.
constexpr int kAcceptedWeight = 1000;
constexpr int kDeclinedWeight = 400;

constexpr absl::string_view kHardRejectReason = "hard_reject";

#if defined(_WIN32)

std::wstring Utf8ToWide(absl::string_view s) {
  if (s.empty()) {
    return std::wstring();
  }

  const int input_size = static_cast<int>(s.size());
  const int wide_size =
      ::MultiByteToWideChar(CP_UTF8, 0, s.data(), input_size, nullptr, 0);
  if (wide_size <= 0) {
    return L"<invalid utf8>";
  }

  std::wstring w(wide_size, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, s.data(), input_size, w.data(), wide_size);
  return w;
}

void StoreDebugOutputWide(const std::wstring& message) {
  std::wstring line = L"[zenz-feedback-store] ";
  line.append(message);
  line.push_back(L'\n');
  ::OutputDebugStringW(line.c_str());
}

void StoreDebugOutput(absl::string_view message) {
  StoreDebugOutputWide(Utf8ToWide(message));
}

std::wstring RedactedWidePathStats(const wchar_t* label,
                                   const std::wstring& path) {
  std::wstring output(label);
  output.append(L"_chars=");
  output.append(std::to_wstring(path.size()));
  return output;
}

bool EnsureDirectoryExists(const std::wstring& dir);
bool IsWritableDirectory(const std::wstring& dir);

bool IsWritableDirectory(const std::wstring& dir) {
  if (dir.empty()) {
    return false;
  }

  const DWORD attr = ::GetFileAttributesW(dir.c_str());
  if (attr == INVALID_FILE_ATTRIBUTES ||
      !(attr & FILE_ATTRIBUTE_DIRECTORY)) {
    StoreDebugOutputWide(
        std::wstring(L"writable probe failed: not directory ")
            .append(RedactedWidePathStats(L"dir", dir)));
    return false;
  }

  const std::wstring probe_path =
      dir + L"\\mozc_zenz_feedback_probe_" +
      std::to_wstring(::GetCurrentProcessId()) + L".tmp";

  HANDLE file = ::CreateFileW(
      probe_path.c_str(),
      GENERIC_WRITE,
      0,
      nullptr,
      CREATE_ALWAYS,
      FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE,
      nullptr);

  if (file == INVALID_HANDLE_VALUE) {
    const DWORD error = ::GetLastError();
    StoreDebugOutputWide(
      std::wstring(L"writable probe failed error=")
          .append(std::to_wstring(error))
          .append(L" ")
          .append(RedactedWidePathStats(L"dir", dir))
          .append(L" ")
          .append(RedactedWidePathStats(L"probe", probe_path)));
    return false;
  }

  ::CloseHandle(file);

  StoreDebugOutputWide(
    std::wstring(L"writable probe ok ")
        .append(RedactedWidePathStats(L"dir", dir)));
  return true;
}

std::wstring GetFeedbackDirWide() {
  // Keep Zenz feedback in the Mozc user profile directory so that it follows
  // SystemUtil::SetUserProfileDirectory(), as the Apple implementation does.
  const std::wstring dir = Utf8ToWide(SystemUtil::GetUserProfileDirectory());
  if (dir.empty()) {
    StoreDebugOutputWide(L"user profile path unavailable");
    return L"";
  }

  if (!EnsureDirectoryExists(dir)) {
    StoreDebugOutputWide(
      std::wstring(L"user profile dir cannot be created ")
          .append(RedactedWidePathStats(L"dir", dir)));
    return L"";
  }

  if (!IsWritableDirectory(dir)) {
    StoreDebugOutputWide(
      std::wstring(L"user profile dir not writable ")
          .append(RedactedWidePathStats(L"dir", dir)));
    return L"";
  }

  StoreDebugOutputWide(
    std::wstring(L"selected user profile dir ")
        .append(RedactedWidePathStats(L"dir", dir)));
  return dir;
}

std::wstring GetFeedbackPathWideFromDir(const std::wstring& dir) {
  if (dir.empty()) {
    return L"";
  }

  return dir + L"\\zenz_feedback.tsv";
}

std::wstring GetFeedbackPathWide() {
  return GetFeedbackPathWideFromDir(GetFeedbackDirWide());
}

bool EnsureDirectoryExists(const std::wstring& dir) {
  if (dir.empty()) {
    StoreDebugOutputWide(L"directory path is empty");
    return false;
  }

  const DWORD attr = ::GetFileAttributesW(dir.c_str());
  if (attr != INVALID_FILE_ATTRIBUTES) {
    if (attr & FILE_ATTRIBUTE_DIRECTORY) {
      StoreDebugOutputWide(
        std::wstring(L"directory already exists ")
            .append(RedactedWidePathStats(L"dir", dir)));
      return true;
    }
    StoreDebugOutputWide(
      std::wstring(L"path exists but is not directory ")
          .append(RedactedWidePathStats(L"dir", dir)));
    return false;
  }

  if (::CreateDirectoryW(dir.c_str(), nullptr)) {
    StoreDebugOutputWide(
      std::wstring(L"CreateDirectoryW ok ")
          .append(RedactedWidePathStats(L"dir", dir)));
    return true;
  }

  const DWORD error = ::GetLastError();
  if (error == ERROR_ALREADY_EXISTS) {
    StoreDebugOutputWide(
      std::wstring(L"CreateDirectoryW already exists ")
          .append(RedactedWidePathStats(L"dir", dir)));
    return true;
  }

  StoreDebugOutputWide(
    std::wstring(L"CreateDirectoryW failed error=")
        .append(std::to_wstring(error))
        .append(L" ")
        .append(RedactedWidePathStats(L"dir", dir)));
  return false;
}

#else

void StoreDebugOutput(absl::string_view) {}

#endif

#if defined(__APPLE__)
std::string GetFeedbackDir() {
  const std::string dir = SystemUtil::GetUserProfileDirectory();
  if (dir.empty()) {
    return "";
  }
  if (!FileUtil::DirectoryExists(dir).ok() &&
      !FileUtil::CreateDirectory(dir).ok() &&
      !FileUtil::DirectoryExists(dir).ok()) {
    return "";
  }
  return dir;
}

std::string GetFeedbackPath() {
  const std::string dir = GetFeedbackDir();
  if (dir.empty()) {
    return "";
  }
  return FileUtil::JoinPath(dir, "zenz_feedback.tsv");
}
#endif  // defined(__APPLE__)

std::string EscapeTsv(absl::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (const char c : s) {
    switch (c) {
      case '\t':
        out.append("\\t");
        break;
      case '\r':
        out.append("\\r");
        break;
      case '\n':
        out.append("\\n");
        break;
      case '\\':
        out.append("\\\\");
        break;
      default:
        out.push_back(c);
        break;
    }
  }
  return out;
}

std::vector<std::string> SplitTab(const std::string& line) {
  std::vector<std::string> fields;
  std::string current;

  for (char c : line) {
    if (c == '\t') {
      fields.push_back(current);
      current.clear();
    } else {
      current.push_back(c);
    }
  }

  fields.push_back(current);
  return fields;
}

void StripUtf8BomFromFirstField(std::vector<std::string>* fields) {
  if (fields == nullptr || fields->empty()) {
    return;
  }

  std::string& first = (*fields)[0];
  constexpr absl::string_view kUtf8Bom = "\xEF\xBB\xBF";
  if (absl::StartsWith(first, kUtf8Bom)) {
    first.erase(0, kUtf8Bom.size());
  }
}

std::string RedactedStats(absl::string_view label, absl::string_view text) {
  return absl::StrCat(label, "_bytes=", text.size());
}

std::string UnescapeTsv(absl::string_view s) {
  std::string out;
  out.reserve(s.size());

  bool escaping = false;
  for (const char c : s) {
    if (!escaping) {
      if (c == '\\') {
        escaping = true;
      } else {
        out.push_back(c);
      }
      continue;
    }

    switch (c) {
      case 't':
        out.push_back('\t');
        break;
      case 'r':
        out.push_back('\r');
        break;
      case 'n':
        out.push_back('\n');
        break;
      case '\\':
        out.push_back('\\');
        break;
      default:
        out.push_back(c);
        break;
    }
    escaping = false;
  }

  if (escaping) {
    out.push_back('\\');
  }

  return out;
}

bool ContainsUnsafeTsvTextChar(absl::string_view s) {
  for (const char c : s) {
    if (c == '\t' || c == '\r' || c == '\n') {
      return true;
    }
  }
  return false;
}

#if defined(_WIN32)
bool IsValidUtf8ForFeedback(absl::string_view s) {
  if (s.empty()) {
    return true;
  }

  const int input_size = static_cast<int>(s.size());
  const int wide_size = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), input_size, nullptr, 0);
  return wide_size > 0;
}
#else
bool IsValidUtf8ForFeedback(absl::string_view) {
  return true;
}
#endif

struct ParsedFeedbackRecord {
  std::string action;
  std::string key;
  std::string context_class;
  std::string value;
  std::string reason;
};

bool IsSafeFeedbackRecord(const ParsedFeedbackRecord& record) {
  if (record.action != "accepted" && record.action != "rejected") {
    return false;
  }

  if (record.key.empty() || record.context_class.empty() ||
      record.value.empty()) {
    return false;
  }

  constexpr size_t kMaxKeyBytes = 512;
  constexpr size_t kMaxContextClassBytes = 64;
  constexpr size_t kMaxValueBytes = 512;
  constexpr size_t kMaxReasonBytes = 128;

  if (record.key.size() > kMaxKeyBytes ||
      record.context_class.size() > kMaxContextClassBytes ||
      record.value.size() > kMaxValueBytes ||
      record.reason.size() > kMaxReasonBytes) {
    return false;
  }

  if (ContainsUnsafeTsvTextChar(record.action) ||
      ContainsUnsafeTsvTextChar(record.key) ||
      ContainsUnsafeTsvTextChar(record.context_class) ||
      ContainsUnsafeTsvTextChar(record.value) ||
      ContainsUnsafeTsvTextChar(record.reason)) {
    return false;
  }

  return IsValidUtf8ForFeedback(record.key) &&
         IsValidUtf8ForFeedback(record.context_class) &&
         IsValidUtf8ForFeedback(record.value) &&
         IsValidUtf8ForFeedback(record.reason);
}

// v2  accepted|rejected  key  context_class  value  reason
//
// Other rows (unversioned v1 rows and "accepted_rollback" rows left by
// earlier Zenz live correction) are skipped.
bool ParseFeedbackRecord(const std::vector<std::string>& fields,
                         ParsedFeedbackRecord* record) {
  if (fields.size() < 5 || fields[0] != "v2") {
    return false;
  }
  ParsedFeedbackRecord parsed;
  parsed.action = UnescapeTsv(fields[1]);
  parsed.key = UnescapeTsv(fields[2]);
  parsed.context_class = UnescapeTsv(fields[3]);
  parsed.value = UnescapeTsv(fields[4]);
  parsed.reason = fields.size() >= 6 ? UnescapeTsv(fields[5]) : "";
  if (!IsSafeFeedbackRecord(parsed)) {
    return false;
  }
  *record = std::move(parsed);
  return true;
}

struct Counts {
  int accepted = 0;
  int rejected = 0;  // Including manual blocks.
  int declined = 0;  // Not including manual blocks.
  bool hard_rejected = false;
};

void AddRecord(const ParsedFeedbackRecord& record, Counts* c) {
  if (record.action == "accepted") {
    ++c->accepted;
    return;
  }
  ++c->rejected;
  if (record.reason == kHardRejectReason) {
    c->hard_rejected = true;
  } else {
    ++c->declined;
  }
}

#if defined(_WIN32)
struct FeedbackFileStamp {
  bool exists = false;
  FILETIME last_write_time = {};
  uint64_t file_size = 0;
};

struct FeedbackRecordsCache {
  bool valid = false;
  std::wstring path;
  FeedbackFileStamp stamp;
  std::vector<ParsedFeedbackRecord> records;
};

std::mutex g_feedback_records_cache_mutex;
FeedbackRecordsCache g_feedback_records_cache;

bool SameFileTime(const FILETIME& lhs, const FILETIME& rhs) {
  return ::CompareFileTime(&lhs, &rhs) == 0;
}

bool SameFeedbackFileStamp(const FeedbackFileStamp& lhs,
                           const FeedbackFileStamp& rhs) {
  return lhs.exists == rhs.exists &&
         lhs.file_size == rhs.file_size &&
         SameFileTime(lhs.last_write_time, rhs.last_write_time);
}

FeedbackFileStamp GetFeedbackFileStamp(const std::wstring& path) {
  FeedbackFileStamp stamp;

  if (path.empty()) {
    return stamp;
  }

  WIN32_FILE_ATTRIBUTE_DATA data = {};
  if (!::GetFileAttributesExW(
          path.c_str(), GetFileExInfoStandard, &data)) {
    return stamp;
  }

  stamp.exists = true;
  stamp.last_write_time = data.ftLastWriteTime;
  stamp.file_size =
      (static_cast<uint64_t>(data.nFileSizeHigh) << 32) |
      static_cast<uint64_t>(data.nFileSizeLow);
  return stamp;
}

void InvalidateFeedbackRecordsCache() {
  std::lock_guard<std::mutex> lock(g_feedback_records_cache_mutex);
  g_feedback_records_cache = FeedbackRecordsCache();
}
#elif defined(__APPLE__)
struct FeedbackFileStamp {
  bool exists = false;
  time_t last_write_seconds = 0;
  long last_write_nanoseconds = 0;
  uint64_t file_size = 0;
};

struct FeedbackRecordsCache {
  bool valid = false;
  std::string path;
  FeedbackFileStamp stamp;
  std::vector<ParsedFeedbackRecord> records;
};

std::mutex g_feedback_records_cache_mutex;
FeedbackRecordsCache g_feedback_records_cache;

bool SameFeedbackFileStamp(const FeedbackFileStamp& lhs,
                           const FeedbackFileStamp& rhs) {
  return lhs.exists == rhs.exists &&
         lhs.file_size == rhs.file_size &&
         lhs.last_write_seconds == rhs.last_write_seconds &&
         lhs.last_write_nanoseconds == rhs.last_write_nanoseconds;
}

FeedbackFileStamp GetFeedbackFileStamp(absl::string_view path) {
  FeedbackFileStamp stamp;
  if (path.empty()) {
    return stamp;
  }

  const std::string path_string(path);
  struct stat info = {};
  if (::stat(path_string.c_str(), &info) != 0) {
    return stamp;
  }

  stamp.exists = true;
  stamp.last_write_seconds = info.st_mtimespec.tv_sec;
  stamp.last_write_nanoseconds = info.st_mtimespec.tv_nsec;
  stamp.file_size = static_cast<uint64_t>(info.st_size);
  return stamp;
}

void InvalidateFeedbackRecordsCache() {
  std::lock_guard<std::mutex> lock(g_feedback_records_cache_mutex);
  g_feedback_records_cache = FeedbackRecordsCache();
}
#else
void InvalidateFeedbackRecordsCache() {}
#endif

void WriteRecordToStream(const ParsedFeedbackRecord& record,
                         std::ostream* output) {
  *output << "v2" << '\t'
          << EscapeTsv(record.action) << '\t'
          << EscapeTsv(record.key) << '\t'
          << EscapeTsv(record.context_class) << '\t'
          << EscapeTsv(record.value) << '\t'
          << EscapeTsv(record.reason) << '\n';
}

void LoadRecordsFromStream(std::istream* input,
                           std::vector<ParsedFeedbackRecord>* records) {
  records->clear();
  std::string line;
  while (std::getline(*input, line)) {
    if (line.empty()) {
      continue;
    }

    std::vector<std::string> fields = SplitTab(line);
    StripUtf8BomFromFirstField(&fields);

    ParsedFeedbackRecord record;
    if (ParseFeedbackRecord(fields, &record)) {
      records->push_back(std::move(record));
    }
  }
}

std::vector<ParsedFeedbackRecord> LoadFeedbackRecords() {
#if defined(_WIN32)
  const std::wstring path_w = GetFeedbackPathWide();
  const FeedbackFileStamp stamp = GetFeedbackFileStamp(path_w);

  StoreDebugOutputWide(
      std::wstring(L"load feedback file ")
          .append(RedactedWidePathStats(L"path", path_w)));

  std::lock_guard<std::mutex> lock(g_feedback_records_cache_mutex);

  if (g_feedback_records_cache.valid &&
      g_feedback_records_cache.path == path_w &&
      SameFeedbackFileStamp(g_feedback_records_cache.stamp, stamp)) {
    return g_feedback_records_cache.records;
  }

  std::vector<ParsedFeedbackRecord> records;

  if (path_w.empty()) {
    g_feedback_records_cache.valid = true;
    g_feedback_records_cache.path = path_w;
    g_feedback_records_cache.stamp = stamp;
    g_feedback_records_cache.records.clear();
    return records;
  }

  if (!stamp.exists) {
    StoreDebugOutput("load skipped: file not found");
    g_feedback_records_cache.valid = true;
    g_feedback_records_cache.path = path_w;
    g_feedback_records_cache.stamp = stamp;
    g_feedback_records_cache.records.clear();
    return records;
  }

  std::ifstream file(path_w, std::ios::binary);
  if (!file) {
    StoreDebugOutput("load skipped: open failed");
    return records;
  }

  LoadRecordsFromStream(&file, &records);

  g_feedback_records_cache.valid = true;
  g_feedback_records_cache.path = path_w;
  g_feedback_records_cache.stamp = stamp;
  g_feedback_records_cache.records = records;

  return records;
#elif defined(__APPLE__)
  const std::string path = GetFeedbackPath();
  const FeedbackFileStamp stamp = GetFeedbackFileStamp(path);

  std::lock_guard<std::mutex> lock(g_feedback_records_cache_mutex);

  if (g_feedback_records_cache.valid &&
      g_feedback_records_cache.path == path &&
      SameFeedbackFileStamp(g_feedback_records_cache.stamp, stamp)) {
    return g_feedback_records_cache.records;
  }

  std::vector<ParsedFeedbackRecord> records;

  if (path.empty()) {
    g_feedback_records_cache.valid = true;
    g_feedback_records_cache.path = path;
    g_feedback_records_cache.stamp = stamp;
    g_feedback_records_cache.records.clear();
    return records;
  }

  if (!stamp.exists) {
    g_feedback_records_cache.valid = true;
    g_feedback_records_cache.path = path;
    g_feedback_records_cache.stamp = stamp;
    g_feedback_records_cache.records.clear();
    return records;
  }

  InputFileStream file(path, std::ios::in | std::ios::binary);
  if (!file) {
    return records;
  }

  LoadRecordsFromStream(&file, &records);

  g_feedback_records_cache.valid = true;
  g_feedback_records_cache.path = path;
  g_feedback_records_cache.stamp = stamp;
  g_feedback_records_cache.records = records;
  return records;
#else
  StoreDebugOutput(
      "load skipped: zenz feedback store persistence is unsupported");
  return {};
#endif
}

// Counts for one key/context_class, by value.
std::map<std::string, Counts> LoadCounts(absl::string_view key,
                                         absl::string_view context_class) {
  std::map<std::string, Counts> counts;
  for (const ParsedFeedbackRecord& record : LoadFeedbackRecords()) {
    if (record.key == key && record.context_class == context_class) {
      AddRecord(record, &counts[record.value]);
    }
  }
  return counts;
}

bool AppendRecord(absl::string_view action,
                  absl::string_view key,
                  absl::string_view context_class,
                  absl::string_view value,
                  absl::string_view reason) {
  ParsedFeedbackRecord record;
  record.action = std::string(action);
  record.key = std::string(key);
  record.context_class = std::string(context_class);
  record.value = std::string(value);
  record.reason = std::string(reason);

  if (!IsSafeFeedbackRecord(record)) {
    StoreDebugOutput(absl::StrCat(
        "append rejected invalid record action=", action,
        " ", RedactedStats("key", key),
        " context_class=", record.context_class,
        " ", RedactedStats("value", value),
        " reason=", reason));
    return false;
  }

#if defined(_WIN32)
  const std::wstring dir_w = GetFeedbackDirWide();
  const std::wstring path_w = GetFeedbackPathWideFromDir(dir_w);

  StoreDebugOutputWide(
      std::wstring(L"append feedback dir ")
          .append(RedactedWidePathStats(L"dir", dir_w)));
  StoreDebugOutputWide(
      std::wstring(L"append feedback path ")
          .append(RedactedWidePathStats(L"path", path_w)));

  if (dir_w.empty() || path_w.empty()) {
    StoreDebugOutput("append failed: empty path");
    return false;
  }

  const DWORD dir_attr = ::GetFileAttributesW(dir_w.c_str());
  if (dir_attr == INVALID_FILE_ATTRIBUTES ||
      !(dir_attr & FILE_ATTRIBUTE_DIRECTORY)) {
    if (!EnsureDirectoryExists(dir_w)) {
      StoreDebugOutput(
          "append failed: directory does not exist and cannot be created");
      return false;
    }
  }

  std::ofstream file(path_w, std::ios::binary | std::ios::app);
#elif defined(__APPLE__)
  const std::string path = GetFeedbackPath();
  if (path.empty()) {
    return false;
  }
  OutputFileStream file(path, std::ios::out | std::ios::binary | std::ios::app);
#else
  std::ofstream file;
#endif

  if (!file) {
#if defined(_WIN32)
    StoreDebugOutputWide(
        std::wstring(L"append open failed ")
            .append(RedactedWidePathStats(L"path", path_w)));
#else
    StoreDebugOutput("append open failed");
#endif
    return false;
  }

  WriteRecordToStream(record, &file);
  file.flush();

  if (!file) {
    StoreDebugOutput("append write/flush failed");
    return false;
  }

  InvalidateFeedbackRecordsCache();

  StoreDebugOutput(absl::StrCat(
      "append ok action=", action,
      " ", RedactedStats("key", key),
      " context_class=", record.context_class,
      " ", RedactedStats("value", value),
      " reason=", reason));
  return true;
}

}  // namespace

ZenzFeedbackDecision ZenzFeedbackStore::Decide(
    absl::string_view key, absl::string_view context_class,
    absl::string_view value) const {
  const std::map<std::string, Counts> counts = LoadCounts(key, context_class);
  const auto it = counts.find(std::string(value));
  ZenzFeedbackDecision decision;
  if (it != counts.end()) {
    decision.accepted_count = it->second.accepted;
    decision.rejected_count = it->second.rejected;
    decision.hard_rejected = it->second.hard_rejected;
  }
  return decision;
}

bool ZenzFeedbackStore::IsManuallyBlocked(
    absl::string_view key, absl::string_view context_class,
    absl::string_view value) const {
  return Decide(key, context_class, value).hard_rejected;
}

std::vector<ZenzFeedbackCandidate> ZenzFeedbackStore::GetAcceptedCandidates(
    absl::string_view key, absl::string_view context_class) const {
  struct Ranked {
    ZenzFeedbackCandidate candidate;
    int declined = 0;
    int score = 0;
  };
  std::vector<Ranked> ranked;
  for (const auto& [value, c] : LoadCounts(key, context_class)) {
    if (c.hard_rejected || c.accepted == 0 || c.declined > c.accepted) {
      continue;
    }
    Ranked r;
    r.candidate.value = value;
    r.candidate.accepted_count = c.accepted;
    r.candidate.rejected_count = c.rejected;
    r.declined = c.declined;
    r.score = c.accepted * kAcceptedWeight - c.declined * kDeclinedWeight;
    ranked.push_back(std::move(r));
  }

  std::sort(ranked.begin(), ranked.end(),
            [](const Ranked& a, const Ranked& b) {
              return std::make_tuple(-a.score, -a.candidate.accepted_count,
                                     a.declined, a.candidate.value) <
                     std::make_tuple(-b.score, -b.candidate.accepted_count,
                                     b.declined, b.candidate.value);
            });

  std::vector<ZenzFeedbackCandidate> candidates;
  candidates.reserve(ranked.size());
  for (Ranked& r : ranked) {
    candidates.push_back(std::move(r.candidate));
  }
  return candidates;
}

bool ZenzFeedbackStore::RecordAccepted(
    absl::string_view key,
    absl::string_view context_class,
    absl::string_view value) {
  return AppendRecord("accepted", key, context_class, value, "");
}

void ZenzFeedbackStore::RecordRejected(
    absl::string_view key,
    absl::string_view context_class,
    absl::string_view value,
    absl::string_view reason) {
  AppendRecord("rejected", key, context_class, value, reason);
}

bool ZenzFeedbackStore::RecordManualBlock(
    absl::string_view key, absl::string_view context_class,
    absl::string_view value) {
  if (IsManuallyBlocked(key, context_class, value)) {
    return true;
  }
  return AppendRecord("rejected", key, context_class, value,
                      kHardRejectReason);
}

void ZenzFeedbackStore::Clear() {
#if defined(_WIN32)
  const std::wstring path_w = GetFeedbackPathWide();
  if (!path_w.empty() && !::DeleteFileW(path_w.c_str()) &&
      ::GetLastError() != ERROR_FILE_NOT_FOUND) {
    StoreDebugOutput("clear failed");
  }
#elif defined(__APPLE__)
  const std::string path = GetFeedbackPath();
  if (!path.empty() && !FileUtil::UnlinkIfExists(path).ok()) {
    StoreDebugOutput("clear failed");
  }
#endif
  InvalidateFeedbackRecordsCache();
}

}  // namespace session
}  // namespace mozc
