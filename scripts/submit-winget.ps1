<#
.SYNOPSIS
  公開済み GitHub Release を microsoft/winget-pkgs へ komac で更新提出する。

.DESCRIPTION
  GitHub Release の公開（draft 解除）と ZIP アセットの配置を待ってから、
  komac でマニフェストを生成し、winget-verify-gate で検証した上で `komac submit` で提出する。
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

function Format-Duration {
    param([TimeSpan]$Span)
    if ($Span.TotalSeconds -lt 0) {
        $Span = [TimeSpan]::Zero
    }
    if ($Span.TotalHours -ge 1) {
        return ('{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds)
    }
    return ('{0:00}:{1:00}' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds)
}

function Get-ReleaseState {
    param([string]$TargetTag)
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & gh release view $TargetTag --json isDraft,assets,url,targetCommitish 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
    $text = ($raw | ForEach-Object { $_.ToString() }) -join "`n"
    if ($exitCode -eq 0) {
        return ($text | ConvertFrom-Json)
    }
    if ($text -match '(?i)release not found') {
        return $null
    }
    throw "gh release view $TargetTag が終了コード $exitCode で失敗しました: $text"
}

function Get-ReleaseWorkflowRun {
    param(
        [string]$Version,
        [string]$TargetCommitish
    )
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & gh run list --workflow release.yml --branch main --event push --limit 10 --json databaseId,headSha,status,conclusion,displayTitle,url 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
    if ($exitCode -ne 0) {
        return $null
    }
    $runs = @(($raw | ForEach-Object { $_.ToString() }) -join "`n" | ConvertFrom-Json)
    if ($TargetCommitish) {
        return ($runs | Where-Object { $_.headSha -eq $TargetCommitish } | Select-Object -First 1)
    }
    $pattern = "(?<!\d)$([regex]::Escape($Version))(?!\d)"
    return ($runs | Where-Object { $_.displayTitle -match $pattern } | Select-Object -First 1)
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

$startedAt = Get-Date
$deadline = $startedAt.AddSeconds($TimeoutSeconds)
$timeoutText = Format-Duration ([TimeSpan]::FromSeconds($TimeoutSeconds))
$failedConclusions = @('failure', 'cancelled', 'timed_out', 'action_required', 'startup_failure')

while ($true) {
    $release = Get-ReleaseState -TargetTag $Tag
    $asset = if ($null -ne $release) {
        @($release.assets) | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
    } else {
        $null
    }

    $elapsedText = Format-Duration ((Get-Date) - $startedAt)
    if ($null -ne $release -and -not $release.isDraft -and $null -ne $asset -and $asset.state -eq 'uploaded') {
        Write-Host "[$elapsedText / $timeoutText] Release $Tag の公開と $AssetName の配置を確認しました。"
        break
    }

    $targetSha = if ($null -ne $release -and $release.PSObject.Properties['targetCommitish']) {
        [string]$release.targetCommitish
    } else {
        ''
    }
    $workflowRun = Get-ReleaseWorkflowRun -Version $version -TargetCommitish $targetSha
    if ($null -ne $workflowRun -and $workflowRun.status -eq 'completed' -and $workflowRun.conclusion -in $failedConclusions) {
        throw "[$elapsedText / $timeoutText] release.yml が失敗しました (conclusion=$($workflowRun.conclusion)): $($workflowRun.url)"
    }

    $releaseDetail = if ($null -eq $release) {
        'Release 未作成'
    } else {
        $assetState = if ($null -eq $asset) { '未配置' } else { $asset.state }
        "isDraft=$($release.isDraft), asset=$assetState"
    }
    $runDetail = if ($null -eq $workflowRun) {
        ''
    } elseif ($workflowRun.status -eq 'completed') {
        " / release.yml: $($workflowRun.status) ($($workflowRun.conclusion))"
    } else {
        " / release.yml: $($workflowRun.status)"
    }
    $statusDetail = "$releaseDetail$runDetail"

    if ((Get-Date) -ge $deadline) {
        throw "[$elapsedText / $timeoutText] Release $Tag の公開と $AssetName の配置が完了しませんでした ($statusDetail)。"
    }
    Write-Host "[$elapsedText / $timeoutText] Release $Tag の公開を待機中... ($statusDetail)"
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
