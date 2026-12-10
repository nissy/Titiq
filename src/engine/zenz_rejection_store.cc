// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "engine/zenz_rejection_store.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "absl/status/status.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "base/file_util.h"
#include "base/system_util.h"
#include "base/util.h"

namespace mozc::engine {
namespace {

constexpr size_t kMaxFieldBytes = 256;
constexpr size_t kMaxFileBytes = 1024 * 1024;

bool IsWordChar(char32_t c) {
  // Kanji (with 々), katakana (with ー): the characters a word is made of
  // where a difference may fall inside it.
  return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) ||
         c == 0x3005 || (c >= 0x30A1 && c <= 0x30FA) || c == 0x30FC;
}

bool IsValidField(absl::string_view field) {
  return !field.empty() && field.size() <= kMaxFieldBytes &&
         field.find_first_of("\t\r\n") == absl::string_view::npos;
}

// Whether `change` is `entry` with the same words around it on both sides
// (最近方 → 最近肩 is 方 → 肩).
bool Covers(const ZenzChange& entry, const ZenzChange& change) {
  if (change.mozc.size() < entry.mozc.size() ||
      change.zenz.size() < entry.zenz.size()) {
    return false;
  }
  const size_t extra = change.mozc.size() - entry.mozc.size();
  for (size_t before = 0; before <= extra; ++before) {
    if (change.mozc.compare(before, entry.mozc.size(), entry.mozc) != 0) {
      continue;
    }
    const absl::string_view prefix(change.mozc.data(), before);
    const absl::string_view suffix(change.mozc.data() + before +
                                       entry.mozc.size(),
                                   extra - before);
    if (change.zenz.size() == prefix.size() + entry.zenz.size() +
                                  suffix.size() &&
        absl::string_view(change.zenz).substr(0, prefix.size()) == prefix &&
        absl::string_view(change.zenz).substr(prefix.size(),
                                              entry.zenz.size()) ==
            entry.zenz &&
        absl::string_view(change.zenz).substr(prefix.size() +
                                              entry.zenz.size()) == suffix) {
      return true;
    }
  }
  return false;
}

}  // namespace

std::vector<ZenzChange> DiffZenzFix(absl::string_view mozc_value,
                                    absl::string_view zenz_value) {
  const std::u32string a = Util::Utf8ToUtf32(mozc_value);
  const std::u32string b = Util::Utf8ToUtf32(zenz_value);
  // Longest common subsequence: the characters the two texts share.
  const size_t n = a.size(), m = b.size();
  std::vector<std::vector<uint16_t>> lcs(n + 1, std::vector<uint16_t>(m + 1));
  for (size_t i = n; i-- > 0;) {
    for (size_t j = m; j-- > 0;) {
      lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1
                               : std::max(lcs[i + 1][j], lcs[i][j + 1]);
    }
  }
  // Runs of differing characters, as [begin, end) on both sides.
  struct Run {
    size_t a_begin, a_end, b_begin, b_end;
  };
  std::vector<Run> runs;
  size_t i = 0, j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && a[i] == b[j]) {
      ++i;
      ++j;
      continue;
    }
    Run run{i, i, j, j};
    while ((i < n || j < m) && !(i < n && j < m && a[i] == b[j])) {
      if (j >= m || (i < n && lcs[i + 1][j] >= lcs[i][j + 1])) {
        ++i;
      } else {
        ++j;
      }
    }
    run.a_end = i;
    run.b_end = j;
    runs.push_back(run);
  }
  // Widen each run to the whole words it cuts, on both sides alike: the
  // shared characters before and after it, while they are word characters.
  std::vector<ZenzChange> changes;
  for (Run run : runs) {
    while (run.a_begin > 0 && run.b_begin > 0 &&
           a[run.a_begin - 1] == b[run.b_begin - 1] &&
           IsWordChar(a[run.a_begin - 1])) {
      --run.a_begin;
      --run.b_begin;
    }
    while (run.a_end < n && run.b_end < m && a[run.a_end] == b[run.b_end] &&
           IsWordChar(a[run.a_end])) {
      ++run.a_end;
      ++run.b_end;
    }
    ZenzChange change{
        Util::Utf32ToUtf8(a.substr(run.a_begin, run.a_end - run.a_begin)),
        Util::Utf32ToUtf8(b.substr(run.b_begin, run.b_end - run.b_begin))};
    if (!changes.empty() && changes.back() == change) {
      continue;
    }
    changes.push_back(std::move(change));
  }
  return changes;
}

ZenzRejectionStore::ZenzRejectionStore(std::string path)
    : path_(std::move(path)) {}

ZenzRejectionStore& ZenzRejectionStore::Instance() {
  static ZenzRejectionStore* const store = [] {
    const std::string profile = SystemUtil::GetUserProfileDirectory();
    return new ZenzRejectionStore(
        profile.empty() ? std::string()
                        : FileUtil::JoinPath(profile, "zenz_rejections.tsv"));
  }();
  return *store;
}

void ZenzRejectionStore::LoadLocked() {
  if (loaded_) {
    return;
  }
  loaded_ = true;
  entries_.clear();
  if (path_.empty() || !FileUtil::FileExists(path_).ok()) {
    return;
  }
  const absl::StatusOr<std::string> file = FileUtil::GetContents(path_);
  if (!file.ok() || file->size() > kMaxFileBytes) {
    return;
  }
  for (absl::string_view row :
       absl::StrSplit(*file, '\n', absl::SkipEmpty())) {
    const std::vector<absl::string_view> fields = absl::StrSplit(row, '\t');
    if (fields.size() != 2 || !IsValidField(fields[0]) ||
        !IsValidField(fields[1])) {
      continue;
    }
    ZenzChange change{std::string(fields[0]), std::string(fields[1])};
    if (std::find(entries_.begin(), entries_.end(), change) ==
        entries_.end()) {
      entries_.push_back(std::move(change));
    }
  }
  if (entries_.size() > kMaxEntries) {
    entries_.erase(entries_.begin(),
                   entries_.end() - static_cast<ptrdiff_t>(kMaxEntries));
  }
}

void ZenzRejectionStore::SaveLocked() {
  if (path_.empty()) {
    return;
  }
  if (entries_.empty()) {
    FileUtil::UnlinkIfExists(path_).IgnoreError();
    return;
  }
  std::string content;
  for (const ZenzChange& change : entries_) {
    content.append(change.mozc).append("\t").append(change.zenz).append("\n");
  }
  const std::string temp = path_ + ".tmp";
  if (!FileUtil::SetContents(temp, content).ok() ||
      !FileUtil::AtomicRename(temp, path_).ok()) {
    FileUtil::UnlinkOrLogError(temp);
  }
}

bool ZenzRejectionStore::Contains(const ZenzChange& change) {
  return ContainsAny({change});
}

bool ZenzRejectionStore::ContainsAny(const std::vector<ZenzChange>& changes) {
  std::lock_guard<std::mutex> lock(mu_);
  LoadLocked();
  for (const ZenzChange& change : changes) {
    for (const ZenzChange& entry : entries_) {
      if (Covers(entry, change)) {
        return true;
      }
    }
  }
  return false;
}

std::vector<ZenzChange> ZenzRejectionStore::Add(
    const std::vector<ZenzChange>& changes) {
  std::lock_guard<std::mutex> lock(mu_);
  LoadLocked();
  std::vector<ZenzChange> added;
  for (const ZenzChange& change : changes) {
    if (!IsValidField(change.mozc) || !IsValidField(change.zenz)) {
      continue;
    }
    auto it = std::find(entries_.begin(), entries_.end(), change);
    if (it != entries_.end()) {
      entries_.erase(it);
    } else {
      added.push_back(change);
    }
    entries_.push_back(change);
  }
  if (entries_.size() > kMaxEntries) {
    entries_.erase(entries_.begin(),
                   entries_.end() - static_cast<ptrdiff_t>(kMaxEntries));
  }
  SaveLocked();
  return added;
}

std::vector<ZenzChange> ZenzRejectionStore::Remove(
    const std::vector<ZenzChange>& changes) {
  std::lock_guard<std::mutex> lock(mu_);
  LoadLocked();
  std::vector<ZenzChange> removed;
  for (const ZenzChange& change : changes) {
    for (auto it = entries_.begin(); it != entries_.end();) {
      if (Covers(*it, change)) {
        removed.push_back(*it);
        it = entries_.erase(it);
      } else {
        ++it;
      }
    }
  }
  if (!removed.empty()) {
    SaveLocked();
  }
  return removed;
}

void ZenzRejectionStore::Clear() {
  std::lock_guard<std::mutex> lock(mu_);
  loaded_ = true;
  entries_.clear();
  SaveLocked();
}

}  // namespace mozc::engine
