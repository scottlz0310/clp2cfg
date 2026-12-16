<#
.SYNOPSIS
  公開済み GitHub Release を microsoft/winget-pkgs へ komac で更新提出する。

.DESCRIPTION
  GitHub Release の公開（draft 解除）と ZIP アセットの配置を待ってから、
  `gh auth token` の認証を引き継いで `komac update --submit` を実行する。
  外部リポジトリへの PR 提出はこのスクリプトの責務で、release.yml には含めない（Issue #38）。

.PARAMETER Tag
  対象タグ（例: v0.4.2）。省略時は最新の公開済み Release。

.PARAMETER DryRun
  PR を提出せず、komac の検証までで止める。

.PARAMETER TimeoutSeconds
  Release 公開とアセット配置を待つ上限秒数。
#>
[CmdletBinding()]
param(
    [string]$Tag,
    [switch]$DryRun,
    [ValidateRange(0, 7200)][int]$TimeoutSeconds = 1800,
    [ValidateRange(1, 600)][int]$PollIntervalSeconds = 15
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# gh と mise がこのリポジトリを基準に解決されるよう、実行場所に依存させない。
Set-Location (Split-Path -Parent $PSScriptRoot)

$PackageIdentifier = 'scottlz0310.clp2cfg'
$AssetName = 'clp2cfg-x86_64-pc-windows-msvc.zip'

function Invoke-Native {
    param([string]$Command, [string[]]$Arguments)
    $output = & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command $($Arguments -join ' ') が終了コード $LASTEXITCODE で失敗しました。"
    }
    $output
}

# komac だけに GitHub トークンを渡し、他の外部パッケージの実行環境には載せない。
function Invoke-Komac {
    param([string[]]$Arguments)
    $env:GITHUB_TOKEN = $githubToken
    try {
        Invoke-Native mise (@('exec', '--', 'komac') + $Arguments)
    } finally {
        Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
    }
}

if (-not $Tag) {
    $Tag = (Invoke-Native gh @('release', 'view', '--json', 'tagName', '--jq', '.tagName')) -join ''
}
if ($Tag -notmatch '^v(?<version>\d+\.\d+\.\d+)$') {
    throw "タグ '$Tag' は vMAJOR.MINOR.PATCH 形式ではありません。"
}
$version = $Matches['version']

$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
while ($true) {
    $release = (Invoke-Native gh @('release', 'view', $Tag, '--json', 'isDraft,assets,url')) -join '' | ConvertFrom-Json
    $asset = $release.assets | Where-Object { $_.name -eq $AssetName -and $_.state -eq 'uploaded' }
    if (-not $release.isDraft -and $asset) {
        break
    }
    if ((Get-Date) -ge $deadline) {
        throw "$TimeoutSeconds 秒以内に Release $Tag の公開と $AssetName の配置が完了しませんでした (isDraft=$($release.isDraft))。"
    }
    Write-Host "Release $Tag の公開を待機中..."
    Start-Sleep -Seconds $PollIntervalSeconds
}

$githubToken = (Invoke-Native gh @('auth', 'token')) -join ''

$outputDir = Join-Path ([IO.Path]::GetTempPath()) "clp2cfg-winget-$version"
if (Test-Path -LiteralPath $outputDir) {
    Remove-Item -LiteralPath $outputDir -Recurse -Force
}

try {
    $komacArgs = @(
        'update', $PackageIdentifier,
        '--version', $version,
        '--urls', $asset.url,
        '--release-notes-url', $release.url,
        '--exit', '--output', $outputDir
    )
    if ($DryRun) {
        $komacArgs += '--skip-pr-check'
    }
    Invoke-Komac $komacArgs

    $idPath = $PackageIdentifier.Replace('.', '/')
    $manifestDir = Join-Path $outputDir "manifests/$($PackageIdentifier.Substring(0, 1).ToLowerInvariant())/$idPath/$version"

    Invoke-Native bunx @('--bun', 'winget-verify-gate', 'check', $manifestDir, '--verify-sha256')

    if ($DryRun) {
        Write-Host "DryRun: 検証まで完了しました。提出はしません ($manifestDir)。"
    } else {
        Invoke-Komac @('submit', '--yes', $manifestDir)
    }
} finally {
    if (Test-Path -LiteralPath $outputDir) {
        Remove-Item -LiteralPath $outputDir -Recurse -Force
    }
}