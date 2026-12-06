# 実装後の確認

- 実装を終えたら、完了を報告する前に、変更箇所とその影響範囲に対応する lint とテストを必ず実行する。Swift の変更には SwiftLint を `--strict` で実行する。
- lint の指摘やテストの失敗があれば原因を確認し、修正後に再実行する。完了報告には実行した検査と結果を記載し、実行できなかった項目があれば、その項目と理由を明記する。

# CI

- CI の確認は手元でのみ行う。GitHub Actions には頼らず、`tools/check.zsh`（SwiftLint、buildifier、影響範囲の bazel test、verify.zsh）で確認する。
- GitHub Actions のワークフローは手動起動（workflow_dispatch）だけにしてあり、push や PR では動かない。自動起動を戻すときは、事前にユーザーに確認する。
