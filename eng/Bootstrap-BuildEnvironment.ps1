param(
    [string]$CommonFilesRoot,
    [string]$WixToolsetPath,
    [switch]$InstallMissing,
    [switch]$CheckOnly,
    [switch]$SkipParserChecks
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptPath = $MyInvocation.MyCommand.Path
$EngDir = Split-Path -Parent $ScriptPath
$RepoRoot = Split-Path -Parent $EngDir
$WixVersion = '3.11.2'
$WixZipName = 'wix311-binaries.zip'
$WixDownloadUrl = 'https://github.com/wixtoolset/wix3/releases/download/wix3112rtm/wix311-binaries.zip'

function Write-CheckResult {
    param(
        [string]$Name,
        [bool]$Ok,
        [string]$Detail
    )

    $status = if ($Ok) { 'OK' } else { 'FAIL' }
    Write-Host ("[{0}] {1}: {2}" -f $status, $Name, $Detail)
}

function Resolve-FullPath {
    param([string]$Path)

    if (-not $Path) {
        return $null
    }
    return [System.IO.Path]::GetFullPath($Path)
}

function Get-DefaultCommonFilesRoot {
    if ($CommonFilesRoot) {
        return (Resolve-FullPath $CommonFilesRoot)
    }
    if ($env:WZI_COMMON_FILES) {
        return (Resolve-FullPath $env:WZI_COMMON_FILES)
    }
    if ($env:USERPROFILE) {
        return (Join-Path $env:USERPROFILE 'Projects\Common Files')
    }
    return $null
}

function Test-WixToolsetRoot {
    param([string]$Path)

    if (-not $Path) {
        return $false
    }
    $candle = Join-Path $Path 'candle.exe'
    $light = Join-Path $Path 'light.exe'
    return ((Test-Path -LiteralPath $candle) -and (Test-Path -LiteralPath $light))
}

function Find-WixToolsetRoot {
    $roots = [System.Collections.Generic.List[string]]::new()

    if ($WixToolsetPath) {
        $roots.Add((Resolve-FullPath $WixToolsetPath))
    }

    $candleCommand = Get-Command -Name candle.exe -ErrorAction SilentlyContinue
    if ($candleCommand) {
        $roots.Add((Split-Path -Parent $candleCommand.Source))
    }

    $commonRoot = Get-DefaultCommonFilesRoot
    if ($commonRoot) {
        $roots.Add((Join-Path $commonRoot "wix-$WixVersion"))
    }

    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($base) {
            $roots.Add((Join-Path $base 'WiX Toolset v3.11\bin'))
        }
    }

    foreach ($root in @($roots.ToArray() | Where-Object { $_ } | Select-Object -Unique)) {
        if (Test-WixToolsetRoot -Path $root) {
            return $root
        }
    }

    return $null
}

function Assert-ChildPath {
    param(
        [string]$Path,
        [string]$ExpectedParent
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $fullParent = [System.IO.Path]::GetFullPath($ExpectedParent).TrimEnd('\')
    if (-not $fullPath.StartsWith($fullParent, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to modify path outside Common Files root: $Path"
    }
}

function Install-WixToolset {
    $commonRoot = Get-DefaultCommonFilesRoot
    if (-not $commonRoot) {
        throw 'Common Files root could not be resolved. Set WZI_COMMON_FILES or pass -CommonFilesRoot.'
    }

    New-Item -ItemType Directory -Force -Path $commonRoot | Out-Null
    $zipPath = Join-Path $commonRoot $WixZipName
    $toolRoot = Join-Path $commonRoot "wix-$WixVersion"
    Assert-ChildPath -Path $zipPath -ExpectedParent $commonRoot
    Assert-ChildPath -Path $toolRoot -ExpectedParent $commonRoot

    if (-not (Test-Path -LiteralPath $zipPath)) {
        Write-Host "Downloading WiX Toolset $WixVersion portable binaries to $zipPath"
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $WixDownloadUrl -OutFile $zipPath -UseBasicParsing
    } else {
        Write-Host "Using cached WiX archive: $zipPath"
    }

    if (Test-Path -LiteralPath $toolRoot) {
        Remove-Item -LiteralPath $toolRoot -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $toolRoot | Out-Null
    Expand-Archive -LiteralPath $zipPath -DestinationPath $toolRoot -Force

    if (-not (Test-WixToolsetRoot -Path $toolRoot)) {
        throw "WiX archive did not produce candle.exe and light.exe under $toolRoot."
    }

    return $toolRoot
}

function Test-PowerShellSyntax {
    param([string]$RelativePath)

    $path = Join-Path $RepoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $path)) {
        Write-CheckResult -Name "Parser $RelativePath" -Ok $false -Detail 'missing file'
        return $false
    }

    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors) | Out-Null
    if ($errors -and $errors.Count -gt 0) {
        Write-CheckResult -Name "Parser $RelativePath" -Ok $false -Detail ($errors[0].Message)
        return $false
    }

    Write-CheckResult -Name "Parser $RelativePath" -Ok $true -Detail 'syntax ok'
    return $true
}

$failed = $false
$commonFiles = Get-DefaultCommonFilesRoot
if ($commonFiles) {
    Write-CheckResult -Name 'Common Files root' -Ok $true -Detail $commonFiles
} else {
    Write-CheckResult -Name 'Common Files root' -Ok $false -Detail 'set WZI_COMMON_FILES or pass -CommonFilesRoot'
    $failed = $true
}

$wixRoot = Find-WixToolsetRoot
if (-not $wixRoot -and $InstallMissing -and -not $CheckOnly) {
    $wixRoot = Install-WixToolset
}

if ($wixRoot) {
    Write-CheckResult -Name 'WiX Toolset' -Ok $true -Detail $wixRoot
} else {
    Write-CheckResult -Name 'WiX Toolset' -Ok $false -Detail "WiX v$WixVersion not found"
    $failed = $true
}

$outDir = Join-Path $RepoRoot 'out'
try {
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    Write-CheckResult -Name 'Output directory' -Ok $true -Detail $outDir
} catch {
    Write-CheckResult -Name 'Output directory' -Ok $false -Detail $_.Exception.Message
    $failed = $true
}

if (-not $SkipParserChecks) {
    foreach ($script in @(
        'WindowsZshInstaller.ps1',
        'packaging\Build-Msi.ps1',
        'packaging\New-ReleasePackage.ps1',
        'resources\en-US\strings.psd1'
    )) {
        if (-not (Test-PowerShellSyntax -RelativePath $script)) {
            $failed = $true
        }
    }
}

if ($failed) {
    Write-Host ''
    Write-Host 'Build environment is not ready.'
    Write-Host 'To install missing portable build tools into Common Files, run:'
    Write-Host '  .\eng\Bootstrap-BuildEnvironment.ps1 -InstallMissing'
    exit 1
}

Write-Host ''
Write-Host 'Build environment is ready.'
Write-Host 'Next command:'
if ($wixRoot) {
    Write-Host ("  .\packaging\Build-Msi.ps1 -WixToolsetPath '{0}'" -f $wixRoot)
} else {
    Write-Host '  .\packaging\Build-Msi.ps1'
}