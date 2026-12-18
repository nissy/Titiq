// SPDX-License-Identifier: BSD-3-Clause
#import "gui/mac_tools/DictionaryBridge.h"
#include "base/system_util.h"
#include "client/client.h"
#include "client/client_mock.h"
#include "dictionary/user_dictionary_storage.h"
#include "testing/file_size_limit.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

namespace mozc {
namespace {
class NativeDictionaryTest : public testing::TestWithTempUserProfile,
                             public client::ClientFactoryInterface {
 protected:
  void SetUp() override { client::ClientFactory::SetClientFactory(this); }
  void TearDown() override { client::ClientFactory::SetClientFactory(nullptr); }
  std::unique_ptr<client::ClientInterface> NewClient() override {
    auto c = std::make_unique<::testing::NiceMock<client::ClientMock>>();
    ON_CALL(*c, PingServer()).WillByDefault(::testing::Return(true));
    ON_CALL(*c, Reload()).WillByDefault([this]() { ++reloads; return true; });
    return c;
  }
  int reloads = 0;
};

TEST_F(NativeDictionaryTest, OldDictionaryAndLockSurviveEditMoveExportAndReopen) {
  uint64_t original;
  {
    UserDictionaryStorage storage;
    ASSERT_TRUE(storage.Lock());
    auto id = storage.CreateDictionary("既存辞書");
    ASSERT_TRUE(id.ok());
    original = *id;
    auto *entry = storage.GetUserDictionary(original)->add_entries();
    entry->set_key("ことば"); entry->set_value("言葉"); entry->set_locale("ja");
    entry->GetReflection()->MutableUnknownFields(entry)->AddVarint(20000,42);
    ASSERT_TRUE(storage.Save().ok());
  }
  MKDictionary *editor = [[MKDictionary alloc] init];
  MKDictionary *registerWord = [[MKDictionary alloc] init];
  ASSERT_EQ([editor open], nil);
  EXPECT_NE([registerWord open], nil);
  ASSERT_EQ([editor create:@"移動先"], nil);
  const uint64_t dest = [editor.dictionaries.lastObject[@"id"] unsignedLongLongValue];
  ASSERT_EQ([editor writeEntry:original index:0 reading:@"ことば" word:@"言葉" pos:@"名詞" comment:@"編集済"], nil);
  ASSERT_EQ([editor writeEntry:original index:-1 reading:@"こうもく" word:@"項目" pos:@"名詞" comment:@""], nil);
  ASSERT_NE([editor rename:original name:@"移動先"], nil);
  NSIndexSet *selected = [NSIndexSet indexSetWithIndex:0];
  ASSERT_EQ([editor moveEntries:original indices:selected to:dest], nil);
  ASSERT_EQ([editor updateEntries:dest indices:selected pos:nil comment:@"変更"], nil);
  ASSERT_EQ([editor rename:dest name:@"新しい辞書名"], nil);
  NSURL *dir = [NSURL fileURLWithPath:@(SystemUtil::GetUserProfileDirectory().c_str())];
  NSURL *tsv = [dir URLByAppendingPathComponent:@"words.txt"];
  ASSERT_EQ([editor exportDictionary:dest file:tsv], nil);
  EXPECT_TRUE([[NSString stringWithContentsOfURL:tsv encoding:NSUTF8StringEncoding error:nil] containsString:@"言葉"]);
  ASSERT_EQ([editor removeEntries:original indices:selected], nil);
  ASSERT_EQ([editor removeDictionary:original], nil);
  [editor close];
  ASSERT_EQ([registerWord open], nil);
  EXPECT_EQ(registerWord.dictionaries.count, 1u);
  ASSERT_EQ([registerWord writeEntry:dest index:-1 reading:@"にほん" word:@"日本" pos:@"名詞" comment:@""], nil);
  ASSERT_NE([registerWord writeEntry:dest index:-1 reading:@"" word:@"無効" pos:@"名詞" comment:@""], nil);
  [registerWord close];
  UserDictionaryStorage disk;
  ASSERT_TRUE(disk.Load().ok());
  auto *dict = disk.GetUserDictionary(dest);
  ASSERT_NE(dict,nullptr);
  ASSERT_EQ(dict->entries_size(),2);
  const auto &entry = dict->entries(0);
  EXPECT_EQ(entry.locale(),"ja");
  EXPECT_EQ(entry.comment(),"変更");
  const auto &unknown = entry.GetReflection()->GetUnknownFields(entry);
  ASSERT_EQ(unknown.field_count(),1);
  EXPECT_EQ(unknown.field(0).varint(),42);
  EXPECT_EQ(dict->entries(1).value(),"日本");
  EXPECT_EQ(reloads,9);
}

TEST_F(NativeDictionaryTest, ImportsSupportedEncodingsAndRejectsDamagedStorage) {
  MKDictionary *editor = [[MKDictionary alloc] init];
  ASSERT_EQ([editor open], nil);
  NSURL *dir = [NSURL fileURLWithPath:@(SystemUtil::GetUserProfileDirectory().c_str())];
  NSURL *file = [dir URLByAppendingPathComponent:@"source.txt"];
  NSString *entry = @"あお\t青\t名詞\t色\r\n";
  const NSStringEncoding encodings[] = {NSUTF8StringEncoding,NSUnicodeStringEncoding,
      CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingDOSJapanese)};
  for (int i = 0; i < 3; ++i) {
    ASSERT_TRUE([[entry dataUsingEncoding:encodings[i]] writeToURL:file atomically:YES]);
    NSString *name = [NSString stringWithFormat:@"取込%d",i];
    ASSERT_EQ([editor importFile:file dictionary:0 newName:name format:1 encoding:0], nil);
    auto id = [editor.dictionaries.lastObject[@"id"] unsignedLongLongValue];
    ASSERT_EQ([editor entries:id].count,1u);
    EXPECT_TRUE([[[editor entries:id][0] objectAtIndex:1] isEqual:@"青"]);
    ASSERT_EQ([editor importFile:file dictionary:id newName:@"" format:1 encoding:i+1], nil);
    EXPECT_EQ([editor entries:id].count,1u);
  }
  [editor close];
  NSURL *db = [dir URLByAppendingPathComponent:@"user_dictionary.db"];
  NSData *broken = [@"invalid" dataUsingEncoding:NSUTF8StringEncoding];
  ASSERT_TRUE([broken writeToURL:db atomically:YES]);
  EXPECT_NE([editor open], nil);
  EXPECT_NE([editor create:@"上書き防止"], nil);
  EXPECT_TRUE([[NSData dataWithContentsOfURL:db] isEqual:broken]);
}

// #308: a failed export keeps the earlier file, reports the failure and
// leaves no temporary file next to it.
TEST_F(NativeDictionaryTest, FailedExportKeepsTheEarlierFile) {
  MKDictionary *editor = [[MKDictionary alloc] init];
  ASSERT_EQ([editor open], nil);
  ASSERT_EQ([editor create:@"書き出し"], nil);
  const uint64_t id = [editor.dictionaries.lastObject[@"id"] unsignedLongLongValue];
  ASSERT_EQ([editor writeEntry:id index:-1 reading:@"ことば" word:@"言葉" pos:@"名詞" comment:@""], nil);
  NSFileManager *fm = NSFileManager.defaultManager;
  NSURL *dir = [NSURL fileURLWithPath:@(SystemUtil::GetUserProfileDirectory().c_str())];
  dir = [dir URLByAppendingPathComponent:@"export" isDirectory:YES];
  ASSERT_TRUE([fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]);
  NSURL *file = [dir URLByAppendingPathComponent:@"words.txt"];
  NSData *earlier = [@"いぜん\t以前\t名詞\t\n" dataUsingEncoding:NSUTF8StringEncoding];
  ASSERT_TRUE([earlier writeToURL:file atomically:NO]);
  NSString *failure = nil;
  bool limited = false;
  {
    testing::ScopedFileSizeLimit limit(1);
    limited = limit.ok();
    failure = [editor exportDictionary:id file:file];
  }
  ASSERT_TRUE(limited);
  EXPECT_NE(failure, nil);
  EXPECT_TRUE([[NSData dataWithContentsOfURL:file] isEqualToData:earlier]);
  EXPECT_TRUE([[fm contentsOfDirectoryAtPath:dir.path error:nil] isEqualToArray:@[ @"words.txt" ]]);
  ASSERT_EQ([editor exportDictionary:id file:file], nil);
  EXPECT_TRUE([[NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:nil] containsString:@"言葉"]);
  [editor close];
}

}  // namespace

}  // namespace mozc
