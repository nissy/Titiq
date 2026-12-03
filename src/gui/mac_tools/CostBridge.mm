// SPDX-License-Identifier: BSD-3-Clause
#import "gui/mac_tools/CostBridge.h"
#include "gui/dictionary_cost_inspector/cost_model.h"
#include "gui/dictionary_cost_inspector/query_client.h"

NSDictionary<NSString *, id> *MKLookupCosts(NSString *reading, NSInteger limit) {
  using namespace mozc::gui::cost_inspector;
  if (limit < 1 || limit > 256) return @{@"message":@"件数は1〜256で指定してください。"};
  NSData *bytes = [reading dataUsingEncoding:NSUTF8StringEncoding];
  const auto outcome = QueryRunningMozcot(
      absl::string_view(static_cast<const char *>(bytes.bytes),bytes.length), static_cast<uint32_t>(limit));
  if (!outcome.ok()) {
    NSString *message;
    switch (outcome.status) {
      case QueryStatus::kInvalidInput: message = @"読みまたは件数が無効です。"; break;
      case QueryStatus::kInvalidTarget: message = @"サーバーの実行ファイルを確認できません。"; break;
      case QueryStatus::kServerUnavailable: message = @"サーバーに接続できません。Mozcotの日本語入力が起動しているか確認してください。"; break;
      case QueryStatus::kPeerMismatch: message = @"接続先がMozcotサーバーと一致しません。"; break;
      case QueryStatus::kTransportError: message = @"サーバーとの通信に失敗しました。"; break;
      case QueryStatus::kMalformedResponse: message = @"サーバーの応答を読み取れません。"; break;
      case QueryStatus::kServerRejected: message = @"サーバーが辞書コスト検索を受け付けませんでした。"; break;
      default: message = @"この環境では辞書コスト検索を利用できません。"; break;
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
