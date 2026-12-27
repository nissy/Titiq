#ifndef MOZC_BASE_CONVERSION_REVISION_H_
#define MOZC_BASE_CONVERSION_REVISION_H_

#include <atomic>
#include <cstdint>
#include <limits>
#include <optional>

namespace mozc {

// A process-wide stamp for reusing a conversion across calls. This guards
// eligibility only. Writers still use the individual stores' locks.
template <typename Domain>
class RevisionCounter final {
 public:
  class [[nodiscard]] Change final {
   public:
    Change() { Advance(1); }
    ~Change() { Advance(kStep - 1); }
    Change(const Change&) = delete;
    Change& operator=(const Change&) = delete;
  };

  static std::optional<uint64_t> Capture() {
    const uint64_t state = state_.load();
    if ((state & kWriters) != 0) return std::nullopt;
    return state;
  }

  static bool Current(uint64_t revision) {
    return (revision & kWriters) == 0 && state_.load() == revision;
  }

  static void Invalidate() { Advance(kStep); }

 private:
  // One atomic snapshot prevents a reader from missing a complete write
  // between sampling the generation and the active writer count. Each exit
  // increments the generation and drops one writer, in any nesting order.
  static constexpr uint64_t kStep = uint64_t{1} << 16;
  static constexpr uint64_t kWriters = kStep - 1;
  static constexpr uint64_t kDisabled = std::numeric_limits<uint64_t>::max();
  inline static std::atomic<uint64_t> state_{0};

  static void Advance(uint64_t delta) {
    uint64_t state = state_.load();
    while (state != kDisabled) {
      // Reserve the maximum writer count as permanently unavailable. Never
      // wrap either field and allow an old stamp to become current again.
      const uint64_t next =
          state > kDisabled - delta ? kDisabled : state + delta;
      const uint64_t desired =
          (next & kWriters) == kWriters ? kDisabled : next;
      if (state_.compare_exchange_weak(state, desired)) return;
    }
  }
};

using ConversionRevision = RevisionCounter<struct ConversionDomain>;

// A normal key invalidates display reuse, but Space must still be able to
// reproduce a checked conversion if the dictionaries have not changed.
class DictionarySnapshot final {
  using Revision = RevisionCounter<struct DictionaryDomain>;

 public:
  // Both stamps are unavailable throughout publication, including an
  // intermediate empty index during reconstruction of a large dictionary.
  class [[nodiscard]] Change final {
   private:
    ConversionRevision::Change conversion_;
    Revision::Change dictionary_;
  };

  bool Current() const { return stamp_ && Revision::Current(*stamp_); }

 private:
  std::optional<uint64_t> stamp_ = Revision::Capture();
};

}  // namespace mozc

#endif  // MOZC_BASE_CONVERSION_REVISION_H_
