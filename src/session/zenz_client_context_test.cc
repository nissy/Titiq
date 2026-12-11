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

// What the application answered x what Titiq committed just before -> the
// text Zenz reads.
TEST(ZenzClientContextTest, DecidesFromTheApplicationAnswerFirst) {
  struct Row {
    const char* name;
    // nullptr: not sent.
    const char* preceding;
    const char* zenz;
    const char* committed;
    const char* expected;
  };
  const Row rows[] = {
      // The application gave text: it is used, committed text or not.
      {"text", "昨日は", "前の文。昨日は", "", "前の文。昨日は"},
      {"text, committed", "昨日は", "前の文。昨日は", "彼", "前の文。昨日は"},
      {"text, Mozc only", "昨日は", nullptr, "彼", "昨日は"},
      // The application said nothing is before the cursor: nothing, even
      // with text committed elsewhere just before.
      {"nothing", "", "", "", ""},
      {"nothing, committed", "", "", "彼", ""},
      {"nothing, Mozc only", "", nullptr, "彼", ""},
      // The application could not answer: what Titiq committed just before.
      {"no answer", nullptr, nullptr, "", ""},
      {"no answer, committed", nullptr, nullptr, "彼", "彼"},
  };
  for (const Row& row : rows) {
    commands::Context context;
    if (row.preceding != nullptr) {
      context.set_preceding_text(row.preceding);
    }
    if (row.zenz != nullptr) {
      context.set_zenz_preceding_text(row.zenz);
    }
    EXPECT_EQ(GetZenzPrecedingText(context, row.committed), row.expected)
        << row.name;
  }
}

}  // namespace
}  // namespace session
}  // namespace mozc
