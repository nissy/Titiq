// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "renderer/mac/mac_view_util.h"

#import <AppKit/AppKit.h>

#include "protocol/renderer_style.pb.h"
#include "testing/gunit.h"

namespace mozc::renderer::mac {
namespace {

RendererStyle::TextStyle Style(const char *name, int weight) {
  RendererStyle::TextStyle style;
  if (name) style.set_font_name(name);
  style.set_font_size(14);
  style.set_font_weight(weight);
  return style;
}

// #280, #282: a chosen family that is on this Mac is used with its weight;
// one that is not falls back to the system font, never to an arbitrary
// substitute. A family removed while running is checked on a Mac (#297).
TEST(MacViewUtilFontTest, InstalledFamilyKeepsItsWeight) {
  NSFont *font = MacViewUtil::ToNSFont(Style("Helvetica Neue", 700));
  EXPECT_TRUE([@"Helvetica Neue" isEqualToString:font.familyName]);
  EXPECT_TRUE([@"HelveticaNeue-Bold" isEqualToString:font.fontName]);
}

TEST(MacViewUtilFontTest, MissingFamilyUsesTheSystemFont) {
  NSFont *font = MacViewUtil::ToNSFont(Style("Titiq No Such Family", 400));
  EXPECT_TRUE([[NSFont systemFontOfSize:14].familyName isEqualToString:font.familyName]);
  EXPECT_EQ(14, font.pointSize);
}

TEST(MacViewUtilFontTest, SingleFontNameIsStillFound) {
  NSFont *font = MacViewUtil::ToNSFont(Style("HelveticaNeue-Italic", 400));
  EXPECT_TRUE([@"HelveticaNeue-Italic" isEqualToString:font.fontName]);
}

TEST(MacViewUtilFontTest, NoChoiceUsesTheSystemFont) {
  NSFont *font = MacViewUtil::ToNSFont(Style(nullptr, 400));
  EXPECT_TRUE([[NSFont systemFontOfSize:14].familyName isEqualToString:font.familyName]);
}

}  // namespace
}  // namespace mozc::renderer::mac
