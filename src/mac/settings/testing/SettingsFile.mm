// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#import "mac/settings/testing/SettingsSession.h"
#include <memory>
#include <string>
#include "base/hash.h"
#include "google/protobuf/json/json.h"
#include "google/protobuf/util/message_differencer.h"
#include "protocol/config.pb.h"

NSString* MKTableFingerprint(NSData* data) {
  return [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(
      mozc::CityFingerprint({static_cast<const char*>(data.bytes), data.length}))];
}

// Construct the expected file from the previous binary message, including
// unknown fields. Replace only the leaves explicitly named by the test.
NSString* MKSettingsFileDifference(NSData* before, NSData* after,
                                   NSDictionary<NSString*, id>* changes) {
  mozc::config::Config expected, actual;
  if (!before.length || !after.length ||
      !expected.ParseFromArray(before.bytes, before.length) ||
      !actual.ParseFromArray(after.bytes, after.length)) return @"invalid config1.db";
  for (NSString* key in changes) {
    NSArray<NSString*>* path = [key componentsSeparatedByString:@"."];
    google::protobuf::Message* parent = &expected;
    for (NSUInteger i = 0; i + 1 < path.count; ++i) {
      auto* field = parent->GetDescriptor()->FindFieldByName(path[i].UTF8String);
      if (!field || field->is_repeated() || !field->message_type()) return key;
      parent = parent->GetReflection()->MutableMessage(parent, field);
    }
    NSString* leaf = path.lastObject;
    auto* field = parent->GetDescriptor()->FindFieldByName(leaf.UTF8String);
    if (!field) return key;
    NSData* json = [NSJSONSerialization dataWithJSONObject:@{leaf:changes[key]} options:0 error:nil];
    std::unique_ptr<google::protobuf::Message> value(parent->New());
    if (!json || !google::protobuf::json::JsonStringToMessage(
          {static_cast<const char*>(json.bytes), json.length}, value.get()).ok()) return key;
    parent->GetReflection()->SwapFields(parent, value.get(), {field});
  }
  google::protobuf::util::MessageDifferencer differ;
  differ.IgnoreField(mozc::config::GeneralConfig::descriptor()->FindFieldByName("last_modified_time"));
  std::string differences;
  differ.ReportDifferencesToString(&differences);
  if (differ.Compare(expected, actual)) return nil;
  return [NSString stringWithUTF8String:differences.c_str()];
}
