param(
    [string]$OutputDirectory
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptPath = $MyInvocation.MyCommand.Path
$PackagingDir = Split-Path -Parent $ScriptPath
$RepoRoot = Split-Path -Parent $PackagingDir
$InstallerPath = Join-Path $RepoRoot 'WindowsZshInstaller.ps1'

if (-not (Test-Path -LiteralPath $InstallerPath)) {
    throw "Missing installer script: $InstallerPath"
}

$installerText = Get-Content -LiteralPath $InstallerPath -Raw
if ($installerText -notmatch "\`$Script:InstallerVersion\s*=\s*'([^']+)'") {
    throw 'Could not read installer version.'
}

$version = $matches[1]
if (-not $OutputDirectory) {
    $OutputDirectory = Join-Path $RepoRoot 'out'
}

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

$stageRoot = Join-Path ([System.IO.Path]::GetTempPath()) "WindowsZshInstaller-package-$version"
if (Test-Path -LiteralPath $stageRoot) {
    Remove-Item -LiteralPath $stageRoot -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null

$packageRoot = Join-Path $stageRoot "WindowsZshInstaller-$version"
New-Item -ItemType Directory -Force -Path $packageRoot | Out-Null

$files = @(
    'WindowsZshInstaller.ps1',
    'Install.cmd',
    'Clean.cmd',
    'Repair.cmd',
    'Restore.cmd',
    'README.md',
    'PLAN.md',
    'EXPERIMENTS.md',
    'AGENTS.md',
    '.gitignore'
)

foreach ($file in $files) {
    $source = Join-Path $RepoRoot $file
    if (Test-Path -LiteralPath $source) {
        Copy-Item -LiteralPath $source -Destination (Join-Path $packageRoot $file) -Force
    }
}

foreach ($dir in @('assets', 'packaging', 'resources')) {
    $source = Join-Path $RepoRoot $dir
    if (Test-Path -LiteralPath $source) {
        Copy-Item -LiteralPath $source -Destination (Join-Path $packageRoot $dir) -Recurse -Force
    }
}

$msiPath = Join-Path $OutputDirectory "WindowsZshInstaller-$version.msi"
if (Test-Path -LiteralPath $msiPath) {
    Copy-Item -LiteralPath $msiPath -Destination (Join-Path $packageRoot (Split-Path -Leaf $msiPath)) -Force
} else {
    Write-Warning "No matching MSI found at $msiPath. The script package will not be able to self-register in Apps & Features unless an MSI is placed beside it."
}

$zipPath = Join-Path $OutputDirectory "WindowsZshInstaller-$version.zip"
if (Test-Path -LiteralPath $zipPath) {
    Remove-Item -LiteralPath $zipPath -Force
}

Compress-Archive -LiteralPath $packageRoot -DestinationPath $zipPath -CompressionLevel Optimal
Write-Host $zipPath
