// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "engine/zenz_rejection_store.h"

#include <algorithm>
#include <cstddef>
#include <mutex>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/status/status.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "base/file_util.h"
#include "base/system_util.h"

namespace mozc::engine {
namespace {

constexpr size_t kMaxFieldBytes = 256;
constexpr size_t kMaxFileBytes = 1024 * 1024;

bool IsValidField(absl::string_view field) {
  return !field.empty() && field.size() <= kMaxFieldBytes &&
         field.find_first_of("\t\r\n") == absl::string_view::npos;
}

// The change of a segment's content word, when the segment changed only
// there: what follows the content word (が of 方が) is the same on both
// sides. Mozc's candidates say where their content word ends; one side's
// split is taken when the other's text ends alike (Mozc may have 方が as one
// word where Zenz's conversion has 肩 + が).
std::optional<ZenzChange> ContentWordChange(const ZenzSegment& mozc,
                                            const ZenzSegment& zenz) {
  if (mozc.key != zenz.key) {
    return std::nullopt;
  }
  // The split that leaves the most after the content word.
  std::optional<ZenzChange> best;
  size_t best_rest = 0;
  for (const ZenzSegment* split : {&mozc, &zenz}) {
    if (split->content_key.empty() || split->content_value.empty() ||
        !split->key.starts_with(split->content_key) ||
        !split->value.starts_with(split->content_value)) {
      continue;
    }
    const absl::string_view rest_value =
        absl::string_view(split->value).substr(split->content_value.size());
    if (!absl::string_view(mozc.value).ends_with(rest_value) ||
        !absl::string_view(zenz.value).ends_with(rest_value) ||
        mozc.value.size() <= rest_value.size() ||
        zenz.value.size() <= rest_value.size()) {
      continue;
    }
    ZenzChange change{
        split->content_key,
        mozc.value.substr(0, mozc.value.size() - rest_value.size()),
        zenz.value.substr(0, zenz.value.size() - rest_value.size())};
    if (change.mozc != change.zenz &&
        (!best.has_value() || rest_value.size() > best_rest)) {
      best = std::move(change);
      best_rest = rest_value.size();
    }
  }
  return best;
}

}  // namespace

std::vector<ZenzChange> ZenzChangesBetween(
    const std::vector<ZenzSegment>& mozc,
    const std::vector<ZenzSegment>& zenz) {
  return ZenzChangesOf(ZenzPlacedChangesBetween(mozc, zenz));
}

std::vector<ZenzChange> ZenzChangesOf(
    const std::vector<ZenzPlacedChange>& placed) {
  std::vector<ZenzChange> changes;
  changes.reserve(placed.size());
  for (const ZenzPlacedChange& change : placed) {
    changes.push_back(change.change);
  }
  return changes;
}

std::vector<ZenzPlacedChange> ZenzPlacedChangesBetween(
    const std::vector<ZenzSegment>& mozc,
    const std::vector<ZenzSegment>& zenz) {
  std::vector<ZenzPlacedChange> changes;
  size_t i = 0, j = 0;
  size_t offset = 0;
  while (i < mozc.size() && j < zenz.size()) {
    // The shortest run of segments on each side that ends where the other
    // side's does, in the reading.
    const size_t i_begin = i, j_begin = j;
    size_t a = mozc[i++].key.size();
    size_t b = zenz[j++].key.size();
    while (a != b) {
      if (a < b) {
        if (i == mozc.size()) return changes;  // The readings differ.
        a += mozc[i++].key.size();
      } else {
        if (j == zenz.size()) return changes;
        b += zenz[j++].key.size();
      }
    }
    const size_t begin = offset;
    offset += a;
    ZenzChange change;
    std::string mozc_value, zenz_value;
    for (size_t k = i_begin; k < i; ++k) {
      change.reading.append(mozc[k].key);
      mozc_value.append(mozc[k].value);
    }
    for (size_t k = j_begin; k < j; ++k) {
      zenz_value.append(zenz[k].value);
    }
    if (mozc_value == zenz_value) {
      continue;
    }
    std::optional<ZenzChange> content;
    if (i - i_begin == 1 && j - j_begin == 1) {
      content = ContentWordChange(mozc[i_begin], zenz[j_begin]);
    }
    if (content.has_value()) {
      change = *std::move(content);
    } else {
      change.mozc = std::move(mozc_value);
      change.zenz = std::move(zenz_value);
    }
    changes.push_back({std::move(change), begin, offset});
  }
  return changes;
}

bool ZenzSegmentsShow(const std::vector<ZenzSegment>& segments,
                      const ZenzPlacedChange& placed,
                      const std::string_view surface,
                      const std::string_view other) {
  std::string shown;
  size_t offset = 0;
  for (const ZenzSegment& segment : segments) {
    if (offset >= placed.end) {
      break;
    }
    const size_t next = offset + segment.key.size();
    if (offset < placed.begin) {
      if (next > placed.begin) {
        return false;  // Split differently.
      }
    } else {
      shown += segment.value;
    }
    offset = next;
  }
  if (offset != placed.end || shown.empty()) {
    return false;
  }
  if (placed.change.reading.size() == placed.end - placed.begin) {
    return shown == surface;
  }
  // A content word's change: what follows the word may be anything.
  return absl::string_view(shown).starts_with(surface) &&
         !(other.size() > surface.size() &&
           absl::string_view(shown).starts_with(other));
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
    // A row of another form (an earlier one had no reading) is passed over,
    // and goes with the next write.
    if (fields.size() != 3 || !IsValidField(fields[0]) ||
        !IsValidField(fields[1]) || !IsValidField(fields[2])) {
      continue;
    }
    ZenzChange change{std::string(fields[0]), std::string(fields[1]),
                      std::string(fields[2])};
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
    content.append(change.reading)
        .append("\t")
        .append(change.mozc)
        .append("\t")
        .append(change.zenz)
        .append("\n");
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
    if (std::find(entries_.begin(), entries_.end(), change) !=
        entries_.end()) {
      return true;
    }
  }
  return false;
}

std::vector<ZenzChange> ZenzRejectionStore::Add(
    const std::vector<ZenzChange>& changes) {
  std::lock_guard<std::mutex> lock(mu_);
  LoadLocked();
  std::vector<ZenzChange> added;
  bool changed = false;
  for (const ZenzChange& change : changes) {
    if (!IsValidField(change.reading) || !IsValidField(change.mozc) ||
        !IsValidField(change.zenz)) {
      continue;
    }
    auto it = std::find(entries_.begin(), entries_.end(), change);
    if (it == entries_.end()) {
      added.push_back(change);
      entries_.push_back(change);
      changed = true;
    } else if (it + 1 != entries_.end()) {
      // Turned down again: the most recent.
      entries_.erase(it);
      entries_.push_back(change);
      changed = true;
    }
  }
  if (entries_.size() > kMaxEntries) {
    entries_.erase(entries_.begin(),
                   entries_.end() - static_cast<ptrdiff_t>(kMaxEntries));
  }
  if (changed) {
    SaveLocked();
  }
  return added;
}

std::vector<ZenzChange> ZenzRejectionStore::Remove(
    const std::vector<ZenzChange>& changes) {
  std::lock_guard<std::mutex> lock(mu_);
  LoadLocked();
  std::vector<ZenzChange> removed;
  for (const ZenzChange& change : changes) {
    auto it = std::find(entries_.begin(), entries_.end(), change);
    if (it != entries_.end()) {
      removed.push_back(*it);
      entries_.erase(it);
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
  ++generation_;
  SaveLocked();
}

uint64_t ZenzRejectionStore::Generation() {
  std::lock_guard<std::mutex> lock(mu_);
  return generation_;
}

}  // namespace mozc::engine
