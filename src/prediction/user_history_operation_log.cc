// Copyright 2026, Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "prediction/user_history_operation_log.h"

#include <algorithm>
#include <cstdint>
#include <iterator>
#include <optional>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "absl/algorithm/container.h"
#include "prediction/user_history_contents.h"
#include "prediction/user_history_operation.h"

namespace mozc::prediction {
namespace {

using history_operation::AddWord;
using history_operation::Commit;
using history_operation::CommitPart;
using history_operation::ConfirmStoredCorrection;
using history_operation::CountShown;
using history_operation::DeleteWord;
using history_operation::LearnedEntry;
using history_operation::LearnEntries;
using history_operation::LearnInferredCorrection;
using history_operation::Operation;
using history_operation::PrecedingLink;
using history_operation::RecordManualCorrection;
using history_operation::RelearnRemaining;
using history_operation::TouchCorrections;

bool Learns(const Operation& operation) {
  return std::holds_alternative<Commit>(operation) ||
         std::holds_alternative<RelearnRemaining>(operation) ||
         std::holds_alternative<AddWord>(operation);
}

bool IsSameDeletion(const Operation& a, const Operation& b) {
  const auto* x = std::get_if<DeleteWord>(&a);
  const auto* y = std::get_if<DeleteWord>(&b);
  return x && y && x->key == y->key && x->value == y->value;
}

uint64_t Fingerprint(const LearnedEntry& entry) {
  return UserHistoryContents::Fingerprint(entry.key, entry.value);
}

}  // namespace

void OperationLog::Add(Operation operation) {
  if (!operations_.empty() && IsSameDeletion(operations_.back(), operation)) {
    // The later one finds the word deleted already.
    return;
  }
  if (Learns(operation) && ++learned_ > kMaxLearned) {
    operations_.erase(absl::c_find_if(operations_, Learns));
    --learned_;
    ++version_;
  }
  operations_.push_back(std::move(operation));
}

void OperationLog::AddPart(uint32_t revision, const CommitPart& part) {
  if (!operations_.empty()) {
    if (auto* last = std::get_if<Commit>(&operations_.back());
        last && last->revision == revision) {
      last->parts.push_back(part);
      ++version_;
      return;
    }
  }
  Add(Commit{.revision = revision, .parts = {part}});
}

std::vector<LearnedEntry> OperationLog::Withdraw(uint32_t revision,
                                                 const Kept& kept) {
  std::vector<LearnedEntry> removed;
  const auto it = std::find_if(operations_.rbegin(), operations_.rend(),
                               [&](const Operation& op) {
                                 const auto* commit = std::get_if<Commit>(&op);
                                 return commit && commit->revision == revision;
                               });
  if (it == operations_.rend()) return removed;
  ++version_;

  const auto withdraw_words = [&](std::vector<LearnedEntry>& entries,
                                  std::optional<PrecedingLink>& link) {
    std::vector<LearnedEntry> remaining;
    for (LearnedEntry& entry : entries) {
      (kept.words.contains(Fingerprint(entry)) ? remaining : removed)
          .push_back(std::move(entry));
    }
    entries = std::move(remaining);
    if (!link) return;
    if (link->spaced && !kept.words.contains(Fingerprint(*link->spaced))) {
      removed.push_back(*std::move(link->spaced));
      link->spaced.reset();
    }
    if (!kept.link) link.reset();
  };

  std::vector<CommitPart> parts;
  for (CommitPart& part : std::get<Commit>(*it).parts) {
    std::visit(
        [&](auto& p) {
          using T = std::decay_t<decltype(p)>;
          if constexpr (std::is_same_v<T, ConfirmStoredCorrection> ||
                        std::is_same_v<T, RecordManualCorrection>) {
            if (kept.correction) parts.push_back(std::move(p));
          } else if constexpr (std::is_same_v<T, LearnInferredCorrection>) {
            withdraw_words(p.entries, p.link);
            if (kept.correction) {
              parts.push_back(std::move(p));
            } else if (!p.entries.empty() || p.link) {
              parts.push_back(LearnEntries{.entries = std::move(p.entries),
                                           .link = std::move(p.link)});
            }
          } else if constexpr (std::is_same_v<T, LearnEntries>) {
            withdraw_words(p.entries, p.link);
            if (!p.entries.empty() || p.link) parts.push_back(std::move(p));
          } else if constexpr (std::is_same_v<T, CountShown>) {
            std::erase_if(p.shown, [&](const auto& shown) {
              return !kept.words.contains(
                  UserHistoryContents::Fingerprint(shown.first, shown.second));
            });
            if (!p.shown.empty()) parts.push_back(std::move(p));
          } else {
            // Undo leaves the order of use as it is. Nothing to keep.
            static_assert(std::is_same_v<T, TouchCorrections>);
          }
        },
        part);
  }
  if (parts.empty()) {
    operations_.erase(std::next(it).base());
    --learned_;
  } else {
    std::get<Commit>(*it).parts = std::move(parts);
  }
  return removed;
}

void OperationLog::Clear() {
  operations_.clear();
  learned_ = 0;
  ++version_;
}

bool OperationLog::HasClear() const {
  return absl::c_any_of(operations_, [](const Operation& operation) {
    return std::holds_alternative<history_operation::ClearCorrections>(
        operation);
  });
}

}  // namespace mozc::prediction
