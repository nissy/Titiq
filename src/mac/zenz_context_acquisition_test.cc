// Copyright 2026
// Licensed under the same terms as Mozc.

#include "mac/zenz_context_acquisition.h"

#include <utility>
#include <vector>

#include "testing/gunit.h"

namespace mozc::mac {
namespace {

// The rows of the read plan: cursor position x units -> ranges read in order.
struct PlanRow {
  size_t location;
  size_t units;
  std::vector<std::pair<size_t, size_t>> reads;  // {location, length}
};

std::vector<std::pair<size_t, size_t>> Plan(size_t location, size_t units) {
  std::vector<std::pair<size_t, size_t>> out;
  for (const ZenzContextNativeRange& r : PlanPrecedingReads(location, units)) {
    out.emplace_back(r.location, r.length);
  }
  return out;
}

TEST(ZenzContextAcquisitionTest, PlansReadsFromTheCursorOnly) {
  const PlanRow rows[] = {
      // At position 0 the application says there is nothing before.
      {0, 49, {}},
      // Fewer units than asked at the start of the text.
      {10, 49, {{0, 10}}},
      // The usual read: 24 characters for Zenz.
      {2679, 49, {{2630, 49}}},
      // Mozc's own 20 units when Zenz asks for nothing.
      {30, 20, {{10, 20}}},
      // Exactly the web-view limit: one read.
      {500, 100, {{400, 100}}},
      // Longer than a web view keeps: read again with 100 units.
      {500, 257, {{243, 257}, {400, 100}}},
      {150, 257, {{0, 150}, {50, 100}}},
      // Short text before the cursor needs no second read.
      {80, 257, {{0, 80}}},
      {100, 257, {{0, 100}}},
  };
  for (const PlanRow& row : rows) {
    EXPECT_EQ(Plan(row.location, row.units), row.reads)
        << "location=" << row.location << " units=" << row.units;
  }
}

TEST(ZenzContextAcquisitionTest, ReadUnitsCoverMozcAndZenz) {
  // Mozc alone.
  EXPECT_EQ(GetPrecedingReadUtf16Units(0), 20u);
  // Each character may take two UTF-16 units, plus one unit of padding.
  EXPECT_EQ(GetPrecedingReadUtf16Units(1), 20u);
  EXPECT_EQ(GetPrecedingReadUtf16Units(24), 49u);
  EXPECT_EQ(GetPrecedingReadUtf16Units(128), 257u);
  // The server request is clamped.
  EXPECT_EQ(GetPrecedingReadUtf16Units(4096), 257u);
}

TEST(ZenzContextAcquisitionTest, TakesTrailingUnicodeCharacters) {
  constexpr char kText[] =
      "\xE7\x94\xB2\xF0\xA0\xAE\x9F\xE4\xB9\x99\xE4\xB8\x99";
  constexpr char kLastTwo[] = "\xE4\xB9\x99\xE4\xB8\x99";

  EXPECT_EQ(TakeTrailingZenzContextCharacters(kText, 2), kLastTwo);
  EXPECT_EQ(TakeTrailingZenzContextCharacters(kText, 99), kText);
  EXPECT_EQ(TakeTrailingZenzContextCharacters(kText, 0), "");
}

}  // namespace
}  // namespace mozc::mac
