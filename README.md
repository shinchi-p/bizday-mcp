# bizday-mcp

営業日計算を提供するMCPサーバーです。Goで、SDKを使わずに書いています。

次の記事のサンプルコードです。

[Go言語でMCPサーバーを書いてみて理解する（SDK未使用）](https://qiita.com/shinchi-p/items/d40243fbab2a394d02ca)

公式SDK（[modelcontextprotocol/go-sdk](https://github.com/modelcontextprotocol/go-sdk)）が
あるので、本番ではそちらを使ってください。ここでは、MCPが何をしているのかを見るために
JSON-RPC 2.0 を直接扱っています。

## 何をするサーバーか

`add_business_days` というツールを1つ提供します。起算日と営業日数を渡すと、
土日・祝日・会社の休業日を除いた日付を返します。

```
2026-12-28 の 3 営業日後は 2027-01-07 です。
除外した休業日:
- 2026-12-29 (年末年始休業)
- 2026-12-30 (年末年始休業)
- 2026-12-31 (年末年始休業)
- 2027-01-01 (元日)
- 2027-01-02 (土曜日)
- 2027-01-03 (日曜日)
- 2027-01-04 (年末年始休業)
```

休業日は `main.go` の `closedDays` に直接書いています。AIが推測で埋められない情報を
明示的に持つ、というのがこのサーバーの役目です。

## ローカルで動かす

```sh
make local      # :8080 で起動
```

```sh
curl -s -X POST localhost:8080/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

## AIから呼ばせる

Anthropic の Messages API から使う場合、サーバーはパブリックなURLに公開されている
必要があります。Lambda Web Adapter を使うと、このコードを変えずに Lambda で動きます。

```sh
./deploy.sh create          # PowerShell は .\deploy.ps1 create
./deploy.sh delete          # 実験が終わったら必ず消す
```

認証なしの公開エンドポイントになります。放置しないでください。

公開したら、`client/` から呼び出せます。MCPあり・なしの両方を流して比較します。

```sh
export ANTHROPIC_API_KEY=...
export MCP_URL=https://xxxxx.lambda-url.ap-northeast-1.on.aws/mcp
cd client && go run .
```

## 構成

```
.
├── main.go         # MCPサーバー本体
├── Makefile        # ビルドとzip化
├── deploy.sh       # Lambdaへのデプロイ(bash)
├── deploy.ps1      # Lambdaへのデプロイ(PowerShell)
└── client
    └── main.go     # Messages API から呼び出して比較する
```

## ライセンス

MIT License