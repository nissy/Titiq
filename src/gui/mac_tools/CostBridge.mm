// SPDX-License-Identifier: BSD-3-Clause
#import "gui/mac_tools/CostBridge.h"
#include "gui/dictionary_cost_inspector/cost_model.h"
#include "gui/dictionary_cost_inspector/query_client.h"

BOOL MKValidCostReading(NSString *reading, NSInteger limit) {
  if (limit < 1 || limit > 256) return NO;
  NSData *utf8 = [reading dataUsingEncoding:NSUTF8StringEncoding];
  return utf8 && mozc::gui::cost_inspector::ValidReading(
      {static_cast<const char *>(utf8.bytes), utf8.length}, static_cast<uint32_t>(limit));
}

NSDictionary<NSString *, id> *MKLookupCosts(NSString *reading, NSInteger limit) {
  using namespace mozc::gui::cost_inspector;
  if (limit < 1 || limit > 256) return @{@"message":@"件数は1〜256で指定してください。"};
  NSData *bytes = [reading dataUsingEncoding:NSUTF8StringEncoding];
  const auto outcome = QueryRunningMozcot(
      absl::string_view(static_cast<const char *>(bytes.bytes),bytes.length), static_cast<uint32_t>(limit));
  if (!outcome.ok()) {
    NSString *message;
    switch (outcome.status) {
      case QueryStatus::kInvalidInput: message = @"読みまたは件数指定が無効です。"; break;
      case QueryStatus::kInvalidTarget: message = @"サーバーの実行ファイルパスを確認できません。"; break;
      case QueryStatus::kServerUnavailable: message = @"Mozcotサーバーに接続できません。日本語入力が起動しているか確認してください（検索からサーバーは起動しません）。"; break;
      case QueryStatus::kPeerMismatch: message = @"接続先サーバーの実行ファイルまたはプロセスIDが一致しません。安全のため検索を中止しました。"; break;
      case QueryStatus::kTransportError: message = @"サーバーとの通信に失敗しました。検索内容は保存されていません。"; break;
      case QueryStatus::kMalformedResponse: message = @"サーバーからの応答を解釈できません。"; break;
      case QueryStatus::kServerRejected: message = @"サーバーが検索コマンドに対応していないか、検索を拒否しました。サーバーは再起動しません。"; break;
      default: message = @"この環境では読み取り専用検索をまだ利用できません。"; break;
    }
    return @{@"message":message};
  }
  NSMutableArray *rows = [NSMutableArray array];
  for (const auto &r : CopyRows(outcome.result)) {
    NSString *source = r.source == mozc::commands::DictionaryCostEntry::SYSTEM ? @"システム" :
        r.source == mozc::commands::DictionaryCostEntry::USER ? @"ユーザー" : @"不明";
    [rows addObject:@[source,@(r.reading.c_str()),@(r.value.c_str()),@(r.cost),@(r.lid),@(r.rid),@(r.attributes)]];
  }
  return @{@"rows":rows, @"systemTruncated":@(outcome.result.system_truncated()),
           @"userTruncated":@(outcome.result.user_truncated())};
}
