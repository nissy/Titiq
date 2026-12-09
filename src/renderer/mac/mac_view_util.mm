// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "renderer/mac/mac_view_util.h"

#include <algorithm>

#include "base/coordinates.h"
#include "protocol/renderer_style.pb.h"
#include "renderer/renderer_style_handler.h"

namespace {

NSFontWeight ToNSFontWeight(int renderer_weight) {
  const int weight = std::clamp(renderer_weight, 100, 900);

  if (weight < 150) {
    return NSFontWeightUltraLight;
  }
  if (weight < 250) {
    return NSFontWeightThin;
  }
  if (weight < 350) {
    return NSFontWeightLight;
  }
  if (weight < 450) {
    return NSFontWeightRegular;
  }
  if (weight < 550) {
    return NSFontWeightMedium;
  }
  if (weight < 650) {
    return NSFontWeightSemibold;
  }
  if (weight < 750) {
    return NSFontWeightBold;
  }
  if (weight < 850) {
    return NSFontWeightHeavy;
  }
  return NSFontWeightBlack;
}

}  // namespace

namespace mozc {
namespace renderer {
namespace mac {

namespace {
// Whether |name| is a font family on this Mac. Text is laid out for every
// row on every key, so a family that was found is remembered.
bool IsInstalledFamily(NSString *name) {
  static NSCache<NSString *, NSNumber *> *known = [[NSCache alloc] init];
  if (NSNumber *answer = [known objectForKey:name]) return answer.boolValue;
  const bool installed =
      [NSFontManager.sharedFontManager availableMembersOfFontFamily:name].count != 0;
  // Only a family that was found: one installed later is found then.
  if (installed) [known setObject:@YES forKey:name];
  return installed;
}
}  // namespace

NSFont *MacViewUtil::ToNSFont(const RendererStyle::TextStyle &style) {
  const CGFloat font_size =
      std::max<CGFloat>(1.0, static_cast<CGFloat>(style.font_size()));
  const NSFontWeight font_weight = ToNSFontWeight(style.font_weight());

  NSString *name = style.has_font_name() && !style.font_name().empty()
                       ? [NSString stringWithUTF8String:style.font_name().c_str()]
                       : nil;
  // A descriptor for a family that is not installed (a font removed after it
  // was chosen) would give an arbitrary substitute, so the family is looked
  // up first. Without it the name may still be that of a single font; failing
  // that the system font is used, as for no choice.
  if (name != nil && IsInstalledFamily(name)) {
    NSFontDescriptor *descriptor = [NSFontDescriptor fontDescriptorWithFontAttributes:@{
      NSFontFamilyAttribute : name,
      NSFontTraitsAttribute : @{NSFontWeightTrait : @(font_weight)}
    }];
    if (NSFont *font = [NSFont fontWithDescriptor:descriptor size:font_size]) return font;
  }
  if (name != nil) {
    if (NSFont *font = [NSFont fontWithName:name size:font_size]) return font;
  }
  return [NSFont systemFontOfSize:font_size weight:font_weight];
}

NSPoint MacViewUtil::ToNSPoint(const mozc::Point &point) { return NSMakePoint(point.x, point.y); }

mozc::Point MacViewUtil::ToPoint(const NSPoint &nspoint) {
  return mozc::Point(nspoint.x, nspoint.y);
}

NSSize MacViewUtil::ToNSSize(const mozc::Size &size) { return NSMakeSize(size.width, size.height); }

mozc::Size MacViewUtil::ToSize(const NSSize &nssize) {
  return mozc::Size(nssize.width, nssize.height);
}

NSRect MacViewUtil::ToNSRect(const mozc::Rect &rect) {
  return NSMakeRect(rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
}

mozc::Rect MacViewUtil::ToRect(const NSRect &nsrect) {
  return mozc::Rect(ToPoint(nsrect.origin), ToSize(nsrect.size));
}

NSSize MacViewUtil::applyTheme(const NSSize &size, const RendererStyle::TextStyle &style) {
  return NSMakeSize(size.width + style.left_padding() + style.right_padding(), size.height);
}

CGFloat MacViewUtil::PanelScale(const RendererStyle &style) {
  static const double standard = [] {
    RendererStyle base;
    RendererStyleHandler::GetDefaultRendererStyle(&base);
    return base.candidate_style().font_size();
  }();
  const double size = style.candidate_style().font_size();
  return standard > 0 && size > 0 ? size / standard : 1.0;
}

NSColor *MacViewUtil::MacViewUtil::ToNSColor(
    const mozc::renderer::RendererStyle::RGBAColor &color) {
  return [NSColor colorWithCalibratedRed:color.r() / 255.0
                                   green:color.g() / 255.0
                                    blue:color.b() / 255.0
                                   alpha:color.a()];
}

NSAttributedString *MacViewUtil::ToNSAttributedString(
    const std::string &str,
    const RendererStyle::TextStyle &style) {
  NSString *nsstr = [NSString stringWithUTF8String:str.c_str()];
  NSFont *font = ToNSFont(style);

  NSMutableDictionary *attributes =
      [NSMutableDictionary dictionaryWithObject:font
                                         forKey:NSFontAttributeName];

  if (style.has_foreground_color()) {
    [attributes setObject:ToNSColor(style.foreground_color())
                   forKey:NSForegroundColorAttributeName];
  }

  return [[NSAttributedString alloc] initWithString:nsstr
                                         attributes:attributes];
}
}  // namespace mac
}  // namespace renderer
}  // namespace mozc
