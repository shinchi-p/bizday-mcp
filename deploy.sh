#!/usr/bin/env bash
# MCPサーバーを Lambda(arm64) + Function URL にデプロイする。
#
#   ./deploy.sh create   ... 初回。関数を作って Function URL を有効にする
#   ./deploy.sh update   ... 2回目以降。コードだけ入れ替える
#   ./deploy.sh url      ... Function URL を表示する
#   ./deploy.sh delete   ... 関数を消す(実験が終わったら必ず実行)
#
# 前提: AWS CLI が設定済みで、個人の検証用アカウントを指していること。

set -euo pipefail

FUNC=${FUNC:-bizday-mcp}
REGION=${REGION:-ap-northeast-1}
ROLE_NAME=${ROLE_NAME:-${FUNC}-role}

# Lambda Web Adapter のレイヤーARN。
# 公開のSSMパラメータは無いので、バージョンを直接指定する。
# 最新版は https://github.com/aws/aws-lambda-web-adapter の README を参照。
ADAPTER_LAYER_VERSION=${ADAPTER_LAYER_VERSION:-30}

adapter_layer() {
  echo "arn:aws:lambda:${REGION}:753240598075:layer:LambdaAdapterLayerArm64:${ADAPTER_LAYER_VERSION}"
}

# 実行ロールを用意する。すでにあれば作らない。
ensure_role() {
  if aws iam get-role --role-name "$ROLE_NAME" > /dev/null 2>&1; then
    aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text
    return
  fi

  echo "実行ロールを作成します: $ROLE_NAME" >&2
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Principal": {"Service": "lambda.amazonaws.com"},
        "Action": "sts:AssumeRole"
      }]
    }' > /dev/null

  aws iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

  # ロールが Lambda から使えるようになるまで少し待つ。
  echo "ロールの反映を待ちます(10秒)" >&2
  sleep 10

  aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text
}

build() {
  make build
}

create() {
  build
  local role_arn layer_arn
  role_arn=$(ensure_role)
  layer_arn=$(adapter_layer)
  echo "Web Adapter レイヤー: $layer_arn" >&2

  aws lambda create-function \
    --region "$REGION" \
    --function-name "$FUNC" \
    --runtime provided.al2023 \
    --architectures arm64 \
    --handler bootstrap \
    --role "$role_arn" \
    --zip-file fileb://function.zip \
    --timeout 30 \
    --memory-size 256 \
    --layers "$layer_arn" \
    --environment 'Variables={PORT=8080,AWS_LWA_PORT=8080}' \
    > /dev/null

  aws lambda wait function-active --region "$REGION" --function-name "$FUNC"

  # Function URL を認証なしで公開する。
  # api.anthropic.com から到達させるために必要。
  aws lambda create-function-url-config \
    --region "$REGION" \
    --function-name "$FUNC" \
    --auth-type NONE \
    > /dev/null

  # Function URL の呼び出しには2つの権限が要る。
  # InvokeFunctionUrl だけだと Forbidden になる。
  aws lambda add-permission \
    --region "$REGION" \
    --function-name "$FUNC" \
    --statement-id FunctionURLAllowPublicAccess \
    --action lambda:InvokeFunctionUrl \
    --principal '*' \
    --function-url-auth-type NONE \
    > /dev/null

  # こちらは --function-url-auth-type を付けるとエラーになる。
  aws lambda add-permission \
    --region "$REGION" \
    --function-name "$FUNC" \
    --statement-id FunctionURLAllowPublicInvoke \
    --action lambda:InvokeFunction \
    --principal '*' \
    > /dev/null

  # リソースベースポリシーの反映に数秒かかる。
  echo "権限の反映を待ちます(10秒)" >&2
  sleep 10

  url
}

update() {
  build
  aws lambda update-function-code \
    --region "$REGION" \
    --function-name "$FUNC" \
    --zip-file fileb://function.zip \
    > /dev/null
  aws lambda wait function-updated --region "$REGION" --function-name "$FUNC"
  echo "コードを更新しました" >&2
  url
}

url() {
  local u
  u=$(aws lambda get-function-url-config \
    --region "$REGION" --function-name "$FUNC" \
    --query FunctionUrl --output text)
  # 末尾のスラッシュを落として /mcp を付ける。
  echo "MCP_URL=${u%/}/mcp"
}

delete() {
  aws lambda delete-function-url-config --region "$REGION" --function-name "$FUNC" 2>/dev/null || true
  aws lambda delete-function --region "$REGION" --function-name "$FUNC"
  echo "関数を削除しました: $FUNC" >&2
  echo "ロール $ROLE_NAME は残しています。不要なら手で消してください。" >&2
}

case "${1:-}" in
  create) create ;;
  update) update ;;
  url)    url ;;
  delete) delete ;;
  *)
    echo "使い方: $0 {create|update|url|delete}" >&2
    exit 1
    ;;
esac
