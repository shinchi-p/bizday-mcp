# MCPサーバーを Lambda(arm64) + Function URL にデプロイする。
#
#   .\deploy.ps1 create   ... 初回。関数を作って Function URL を有効にする
#   .\deploy.ps1 update   ... 2回目以降。コードだけ入れ替える
#   .\deploy.ps1 url      ... Function URL を表示する
#   .\deploy.ps1 delete   ... 関数を消す(実験が終わったら必ず実行)
#
# 前提: AWS CLI が設定済みで、個人の検証用アカウントを指していること。

param(
    [Parameter(Position = 0)]
    [ValidateSet('create', 'update', 'url', 'delete', 'build')]
    [string]$Command
)

$ErrorActionPreference = 'Stop'

$Func     = if ($env:FUNC)      { $env:FUNC }      else { 'bizday-mcp' }
$Region   = if ($env:REGION)    { $env:REGION }    else { 'ap-northeast-1' }
$RoleName = if ($env:ROLE_NAME) { $env:ROLE_NAME } else { "$Func-role" }

# Compress-Archive は Unix のパーミッションを保持しないため、
# bootstrap に実行権限が付かず Lambda が起動に失敗する。
# ここでは ExternalAttributes に 100755 を書き込んで zip を作る。
function New-LambdaZip {
    param([string]$BinaryPath, [string]$ZipPath)

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }

    # .NET のカレントディレクトリは PowerShell のそれと別物なので、
    # 相対パスを渡すと C:\Windows\system32 に書こうとして失敗する。絶対パスに直す。
    $BinaryPath = (Resolve-Path $BinaryPath).Path
    $ZipPath = Join-Path (Get-Location).Path (Split-Path -Leaf $ZipPath)

    $zip = [System.IO.Compression.ZipFile]::Open(
        $ZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry = $zip.CreateEntry(
            'bootstrap', [System.IO.Compression.CompressionLevel]::Optimal)

        # 上位16bitがUnixのモード。0o100755 = 0x81ED
        $entry.ExternalAttributes = 0x81ED -shl 16

        $src = [System.IO.File]::OpenRead($BinaryPath)
        try {
            $dst = $entry.Open()
            try { $src.CopyTo($dst) } finally { $dst.Dispose() }
        } finally { $src.Dispose() }
    } finally {
        $zip.Dispose()
    }
}

function Invoke-Build {
    Write-Host 'ビルドしています(linux/arm64)' -ForegroundColor Cyan

    $env:GOOS = 'linux'
    $env:GOARCH = 'arm64'
    $env:CGO_ENABLED = '0'
    try {
        go build -ldflags '-s -w' -o bootstrap .
        if ($LASTEXITCODE -ne 0) { throw 'go build に失敗しました' }
    } finally {
        Remove-Item Env:GOOS, Env:GOARCH, Env:CGO_ENABLED -ErrorAction SilentlyContinue
    }

    New-LambdaZip -BinaryPath 'bootstrap' -ZipPath 'function.zip'
    $size = [math]::Round((Get-Item function.zip).Length / 1MB, 1)
    Write-Host "できました: function.zip ($size MB)" -ForegroundColor Green
}

# Lambda Web Adapter のレイヤーARN。
# 公開のSSMパラメータは無いので、バージョンを直接指定する。
# 最新版は https://github.com/aws/aws-lambda-web-adapter の README を参照。
$AdapterLayerVersion = if ($env:ADAPTER_LAYER_VERSION) { $env:ADAPTER_LAYER_VERSION } else { '30' }

function Get-AdapterLayer {
    return "arn:aws:lambda:${Region}:753240598075:layer:LambdaAdapterLayerArm64:$AdapterLayerVersion"
}

# 実行ロールを用意する。すでにあれば作らない。
function Get-OrCreateRole {
    aws iam get-role --role-name $RoleName 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        return (aws iam get-role --role-name $RoleName --query Role.Arn --output text)
    }

    Write-Host "実行ロールを作成します: $RoleName" -ForegroundColor Cyan

    # PowerShell から JSON を渡すと引用符が壊れやすいので、一時ファイル経由にする。
    $trust = @'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "lambda.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
'@
    $tmp = New-TemporaryFile
    Set-Content -Path $tmp -Value $trust -Encoding ascii

    aws iam create-role --role-name $RoleName `
        --assume-role-policy-document "file://$tmp" | Out-Null
    Remove-Item $tmp -Force

    aws iam attach-role-policy --role-name $RoleName `
        --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

    Write-Host 'ロールの反映を待ちます(10秒)' -ForegroundColor Cyan
    Start-Sleep -Seconds 10

    return (aws iam get-role --role-name $RoleName --query Role.Arn --output text)
}

function Show-Url {
    $u = aws lambda get-function-url-config `
        --region $Region --function-name $Func `
        --query FunctionUrl --output text
    $u = $u.TrimEnd('/')
    Write-Host ''
    Write-Host '実験スクリプトにはこれを渡してください:' -ForegroundColor Green
    Write-Host "`$env:MCP_URL = `"$u/mcp`""
}

function Invoke-Create {
    Invoke-Build
    $roleArn = Get-OrCreateRole
    $layerArn = Get-AdapterLayer
    Write-Host "Web Adapter レイヤー: $layerArn" -ForegroundColor Cyan

    aws lambda create-function `
        --region $Region `
        --function-name $Func `
        --runtime provided.al2023 `
        --architectures arm64 `
        --handler bootstrap `
        --role $roleArn `
        --zip-file fileb://function.zip `
        --timeout 30 `
        --memory-size 256 `
        --layers $layerArn `
        --environment 'Variables={PORT=8080,AWS_LWA_PORT=8080}' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '関数の作成に失敗しました' }

    aws lambda wait function-active --region $Region --function-name $Func

    # Function URL を認証なしで公開する。
    # api.anthropic.com から到達させるために必要。
    aws lambda create-function-url-config `
        --region $Region `
        --function-name $Func `
        --auth-type NONE | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Function URL の作成に失敗しました' }

    # Function URL の呼び出しには2つの権限が要る。
    # InvokeFunctionUrl だけだと Forbidden になる。
    aws lambda add-permission `
        --region $Region `
        --function-name $Func `
        --statement-id FunctionURLAllowPublicAccess `
        --action lambda:InvokeFunctionUrl `
        --principal "*" `
        --function-url-auth-type NONE | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'InvokeFunctionUrl の権限付与に失敗しました' }

    # こちらは --function-url-auth-type を付けるとエラーになる。
    aws lambda add-permission `
        --region $Region `
        --function-name $Func `
        --statement-id FunctionURLAllowPublicInvoke `
        --action lambda:InvokeFunction `
        --principal "*" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'InvokeFunction の権限付与に失敗しました' }

    # リソースベースポリシーの反映に数秒かかる。
    Write-Host '権限の反映を待ちます(10秒)' -ForegroundColor Cyan
    Start-Sleep -Seconds 10

    Show-Url
}

function Invoke-Update {
    Invoke-Build
    aws lambda update-function-code `
        --region $Region `
        --function-name $Func `
        --zip-file fileb://function.zip | Out-Null
    aws lambda wait function-updated --region $Region --function-name $Func
    Write-Host 'コードを更新しました' -ForegroundColor Green
    Show-Url
}

function Invoke-Delete {
    aws lambda delete-function-url-config --region $Region --function-name $Func 2>$null
    aws lambda delete-function --region $Region --function-name $Func
    Write-Host "関数を削除しました: $Func" -ForegroundColor Green
    Write-Host "ロール $RoleName は残しています。不要なら手で消してください。"
}

switch ($Command) {
    'build'  { Invoke-Build }
    'create' { Invoke-Create }
    'update' { Invoke-Update }
    'url'    { Show-Url }
    'delete' { Invoke-Delete }
    default  {
        Write-Host '使い方: .\deploy.ps1 {create|update|url|delete|build}'
    }
}
