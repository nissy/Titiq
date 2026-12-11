#ifndef MOZC_REWRITER_KANA_SLOT_REWRITER_H_
#define MOZC_REWRITER_KANA_SLOT_REWRITER_H_

#include <cstddef>

#include "converter/segments.h"
#include "request/conversion_request.h"
#include "rewriter/rewriter_interface.h"

namespace mozc {

// Keeps the reading's hiragana and full-width katakana on the first page of
// the conversion list: a segment whose reading is all hiragana ("ー"
// allowed) and whose list is longer than a page gets each of them that is
// not on the first page at the end of that page, hiragana first.  The
// candidates there move back one place each.  Those already on the first
// page stay where they are.  Positions count distinct values, as the
// candidate window shows them.
class KanaSlotRewriter : public RewriterInterface {
 public:
  KanaSlotRewriter() = default;

  int capability(const ConversionRequest& request) const override;
  bool Rewrite(const ConversionRequest& request,
               Segments* segments) const override;

  // The rule for one segment.  The engine applies it again after its own
  // reranking, which runs after the rewriters.  Applying it twice changes
  // nothing.  Returns true when the segment changed.
  static bool ApplyToSegment(size_t page_size, Segment* segment);
};

}  // namespace mozc

#endif  // MOZC_REWRITER_KANA_SLOT_REWRITER_H_
