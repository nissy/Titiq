#include "session/zenz_confidence_gate.h"

#include "testing/gunit.h"

namespace mozc::session {
namespace {

TEST(ZenzConfidenceGateTest, NeedsMoreForShortReadingWithoutContext) {
  EXPECT_EQ(ZenzConfidenceMarginFor("うつだ", false),
            kZenzConfidenceMarginShortWithoutContext);
  EXPECT_EQ(ZenzConfidenceMarginFor("うつだ", true), kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("きょうはいいてんきです", false),
            kZenzConfidenceMargin);
  EXPECT_EQ(ZenzConfidenceMarginFor("かんりめいがら", false),
            kZenzConfidenceMarginShortWithoutContext);
}

}  // namespace
}  // namespace mozc::session
