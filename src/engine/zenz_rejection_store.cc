// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "engine/zenz_rejection_store.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/status/statusor.h"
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

std::string TemporaryPath(const std::string& path) { return path + ".tmp"; }

// A file that cannot be removed, as in a folder that cannot be changed, may
// still be emptied.
bool EraseFile(const std::string& path) {
  return FileUtil::UnlinkIfExists(path).ok() ||
         FileUtil::SetContents(path, "").ok();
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

bool ZenzRejectionStore::LoadLocked(const bool retry) {
  if (file_ == File::kRead || (file_ == File::kUnreadable && !retry)) {
    return false;
  }
  if (!ReadLocked()) {
    if (file_ == File::kUnread) {
      LOG(ERROR) << "The rejections of corrections cannot be read; they are "
                    "left as they are, and new ones are not saved.";
    }
    file_ = File::kUnreadable;
    return false;
  }
  file_ = File::kRead;
  // As if the file had been read before them. A decision whose owner is gone
  // is one that cannot be undone.
  const std::vector<Pending> pending = std::exchange(pending_, {});
  for (const Pending& decision : pending) {
    DecideLocked(decision.change, decision.reject, decision.owner.lock());
  }
  TrimLocked();
  return !pending.empty();
}

bool ZenzRejectionStore::ReadLocked() {
  entries_.clear();
  if (path_.empty()) {
    return true;
  }
  const absl::StatusOr<std::optional<std::string>> read =
      FileUtil::GetContentsIfExists(path_);
  if (!read.ok()) {
    return false;
  }
  const std::optional<std::string>& file = *read;
  if (!file.has_value() || file->size() > kMaxFileBytes) {
    return true;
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
    if (EffectiveLocked(change) == 0) {
      entries_.push_back({std::move(change), ++revision_});
    }
  }
  TrimLocked();
  return true;
}

void ZenzRejectionStore::TrimLocked() {
  if (entries_.size() <= kMaxEntries) {
    return;
  }
  const auto first_kept = entries_.end() - static_cast<ptrdiff_t>(kMaxEntries);
  for (auto it = entries_.begin(); it != first_kept; ++it) {
    active_.erase(it->change);
  }
  entries_.erase(entries_.begin(), first_kept);
}

bool ZenzRejectionStore::SaveLocked() {
  if (path_.empty()) {
    return true;
  }
  if (entries_.empty()) {
    return EraseFile(path_);
  }
  std::string content;
  for (const auto& [change, revision] : entries_) {
    content.append(change.reading)
        .append("\t")
        .append(change.mozc)
        .append("\t")
        .append(change.zenz)
        .append("\n");
  }
  const std::string temp = TemporaryPath(path_);
  if (!FileUtil::SetContents(temp, content).ok() ||
      !FileUtil::AtomicRename(temp, path_).ok()) {
    FileUtil::UnlinkOrLogError(temp);
    return false;
  }
  return true;
}

bool ZenzRejectionStore::Contains(const ZenzChange& change) {
  return ContainsAny({change});
}

bool ZenzRejectionStore::ContainsAny(const std::vector<ZenzChange>& changes) {
  std::lock_guard<std::mutex> lock(mu_);
  LoadLocked(/*retry=*/false);
  return std::ranges::any_of(changes, [&](const ZenzChange& change) {
    if (file_ != File::kUnreadable) {
      return EffectiveLocked(change) != 0;
    }
    const auto last =
        std::find_if(pending_.rbegin(), pending_.rend(),
                     [&](const Pending& p) { return p.change == change; });
    return last != pending_.rend() && last->reject;
  });
}

void ZenzRejectionStore::SealExpiredLocked() {
  for (auto it = active_.begin(); it != active_.end();) {
    auto& [baseline, decisions] = it->second;
    const auto expired =
        std::find_if(decisions.rbegin(), decisions.rend(),
                     [](const Decision& d) { return d.owner.expired(); });
    if (expired != decisions.rend()) {
      baseline = expired->rejection;
      decisions.erase(decisions.begin(), expired.base());
    }
    if (decisions.empty()) {
      it = active_.erase(it);
    } else {
      ++it;
    }
  }
}

uint64_t ZenzRejectionStore::EffectiveLocked(const ZenzChange& change) const {
  const auto it = std::ranges::find(entries_, change, &Entry::change);
  return it == entries_.end() ? 0 : it->revision;
}

bool ZenzRejectionStore::SetEffectiveLocked(const ZenzChange& change,
                                            uint64_t rejection) {
  const auto it = std::ranges::find(entries_, change, &Entry::change);
  if (it != entries_.end()) {
    // The in-memory ordering mark can change without writing the same TSV.
    if (rejection != 0 &&
        (it == entries_.begin() || std::prev(it)->revision < rejection) &&
        (std::next(it) == entries_.end() ||
         rejection < std::next(it)->revision)) {
      it->revision = rejection;
      return false;
    }
    entries_.erase(it);
    if (rejection == 0) {
      return true;
    }
  } else if (rejection == 0) {
    return false;
  }
  entries_.insert(
      std::ranges::lower_bound(entries_, rejection, {}, &Entry::revision),
      {change, rejection});
  return true;
}

bool ZenzRejectionStore::DecideLocked(const ZenzChange& change,
                                      const bool reject,
                                      const UndoReceipt& owner) {
  const uint64_t rejection = reject ? ++revision_ : 0;
  if (owner) {
    auto [active, inserted] = active_.try_emplace(change);
    if (inserted) {
      active->second.baseline = EffectiveLocked(change);
    }
    active->second.decisions.push_back({rejection, owner});
  } else {
    // Held without an undoable body. An earlier Undo must not cross it.
    active_.erase(change);
  }
  return SetEffectiveLocked(change, rejection);
}

void ZenzRejectionStore::HoldLocked(const ZenzChange& change, const bool reject,
                                    const UndoReceipt& owner) {
  pending_.push_back({change, reject, owner});
  if (pending_.size() > kMaxEntries) {
    pending_.erase(pending_.begin());
  }
}

ZenzRejectionStore::UndoReceipt ZenzRejectionStore::Record(
    const std::vector<ZenzChange>& rejected,
    const std::vector<ZenzChange>& lifted, bool undoable) {
  if (rejected.empty() && lifted.empty()) {
    return {};
  }
  std::lock_guard<std::mutex> lock(mu_);
  bool changed = LoadLocked(/*retry=*/true);
  SealExpiredLocked();
  UndoReceipt receipt;
  const auto apply = [&](const std::vector<ZenzChange>& changes, bool reject) {
    for (auto it = changes.begin(); it != changes.end(); ++it) {
      const ZenzChange& change = *it;
      if (!IsValidField(change.reading) || !IsValidField(change.mozc) ||
          !IsValidField(change.zenz) ||
          std::find(std::next(it), changes.end(), change) != changes.end() ||
          (reject && std::ranges::find(lifted, change) != lifted.end())) {
        continue;
      }
      if (undoable && !receipt) {
        receipt = std::make_shared<UndoToken>();
      }
      if (file_ == File::kUnreadable) {
        HoldLocked(change, reject, receipt);
      } else {
        changed |= DecideLocked(change, reject, receipt);
      }
    }
  };
  apply(rejected, true);
  apply(lifted, false);
  TrimLocked();
  if (changed) {
    SaveLocked();
  }
  return receipt;
}

void ZenzRejectionStore::Undo(const UndoReceipt& receipt) {
  if (!receipt) {
    return;
  }
  std::lock_guard<std::mutex> lock(mu_);
  bool changed = LoadLocked(/*retry=*/true);
  if (file_ == File::kUnreadable) {
    std::erase_if(pending_,
                  [&](const Pending& p) { return p.owner.lock() == receipt; });
    return;
  }
  SealExpiredLocked();
  std::vector<Entry> restored;
  for (auto it = active_.begin(); it != active_.end();) {
    auto& [baseline, decisions] = it->second;
    const bool was_latest = decisions.back().owner.lock() == receipt;
    std::erase_if(decisions,
                  [&](const Decision& d) { return d.owner.lock() == receipt; });
    if (was_latest) {
      const uint64_t rejection =
          decisions.empty() ? baseline : decisions.back().rejection;
      if (rejection != 0) {
        restored.push_back({it->first, rejection});
      } else {
        changed |= SetEffectiveLocked(it->first, 0);
      }
    }
    if (decisions.empty()) {
      it = active_.erase(it);
    } else {
      ++it;
    }
  }
  // Free slots for this same commit's removals first. If newer decisions
  // filled the store, do not evict somebody else's rejection to restore one.
  std::ranges::sort(restored, std::ranges::greater{}, &Entry::revision);
  for (const auto& [change, rejection] : restored) {
    if (entries_.size() < kMaxEntries || EffectiveLocked(change) != 0) {
      changed |= SetEffectiveLocked(change, rejection);
    } else {
      active_.erase(change);
    }
  }
  if (changed) {
    SaveLocked();
  }
}

bool ZenzRejectionStore::Clear() {
  std::lock_guard<std::mutex> lock(mu_);
  file_ = File::kRead;
  entries_.clear();
  active_.clear();
  pending_.clear();
  // A save that was cut off may have left the temporary file.
  const bool temp_erased = path_.empty() || EraseFile(TemporaryPath(path_));
  return SaveLocked() && temp_erased;
}

}  // namespace mozc::engine
