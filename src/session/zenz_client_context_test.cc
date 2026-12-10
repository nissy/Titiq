#include "session/zenz_client_context.h"

#include "protocol/commands.pb.h"
#include "testing/gunit.h"

namespace mozc {
namespace session {
namespace {

TEST(ZenzClientContextTest, FallsBackToGenericContextWhenExtendedIsUnset) {
  commands::Context context;
  context.set_preceding_text("generic-left");

  EXPECT_EQ(GetZenzPrecedingText(context, ""), "generic-left");
}

TEST(ZenzClientContextTest, ExtendedContextOverridesGenericContext) {
  commands::Context context;
  context.set_preceding_text("generic-left");
  context.set_zenz_preceding_text("extended-left");

  EXPECT_EQ(GetZenzPrecedingText(context, ""), "extended-left");
  EXPECT_EQ(context.preceding_text(), "generic-left");
}

TEST(ZenzClientContextTest, ExplicitEmptyExtendedValueSuppressesFallback) {
  commands::Context context;
  context.set_preceding_text("generic-left");
  context.set_zenz_preceding_text("");
  ASSERT_TRUE(context.has_zenz_preceding_text());

  EXPECT_TRUE(GetZenzPrecedingText(context, "").empty());
}

TEST(ZenzClientContextTest, ClientTextComesBeforeCommittedText) {
  commands::Context context;
  context.set_preceding_text("昨日は");

  EXPECT_EQ(GetZenzPrecedingText(context, "彼"), "昨日は");
}

TEST(ZenzClientContextTest, CommittedTextFillsInForASilentClient) {
  commands::Context context;
  EXPECT_EQ(GetZenzPrecedingText(context, "彼"), "彼");
  EXPECT_EQ(GetZenzPrecedingText(context, ""), "");

  context.set_zenz_preceding_text("");
  EXPECT_EQ(GetZenzPrecedingText(context, "彼"), "彼");
}

}  // namespace
}  // namespace session
}  // namespace mozc
