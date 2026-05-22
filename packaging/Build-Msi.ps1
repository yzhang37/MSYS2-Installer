param(
    [string]$OutputDirectory,
    [string]$ToolsDirectory,
    [switch]$SkipToolDownload,
    [switch]$RunIceValidation
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptPath = $MyInvocation.MyCommand.Path
$PackagingDir = Split-Path -Parent $ScriptPath
$RepoRoot = Split-Path -Parent $PackagingDir
$InstallerPath = Join-Path $RepoRoot 'WindowsZshInstaller.ps1'
$WixVersion = '3.11.2'
$WixZipName = 'wix311-binaries.zip'
$WixDownloadUrl = 'https://github.com/wixtoolset/wix3/releases/download/wix3112rtm/wix311-binaries.zip'

if (-not (Test-Path -LiteralPath $InstallerPath)) {
    throw "Missing installer script: $InstallerPath"
}

if (-not $OutputDirectory) {
    $OutputDirectory = Join-Path $RepoRoot 'out'
}
if (-not $ToolsDirectory) {
    $ToolsDirectory = Join-Path $RepoRoot 'outside\tools'
}

function Get-InstallerVersion {
    $installerText = Get-Content -LiteralPath $InstallerPath -Raw
    if ($installerText -notmatch "\`$Script:InstallerVersion\s*=\s*'([^']+)'") {
        throw 'Could not read installer version.'
    }
    return $matches[1]
}

function ConvertTo-XmlAttribute {
    param([string]$Value)

    return [System.Security.SecurityElement]::Escape($Value)
}

function Get-RequiredFilePath {
    param([string]$RelativePath)

    $path = Join-Path $RepoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Missing required MSI source file: $path"
    }
    return $path
}

function Get-WixToolsetPath {
    $candidate = Get-Command -Name candle.exe -ErrorAction SilentlyContinue
    if ($candidate) {
        $toolRoot = Split-Path -Parent $candidate.Source
        $light = Join-Path $toolRoot 'light.exe'
        if (Test-Path -LiteralPath $light) {
            return $toolRoot
        }
    }

    $toolRoot = Join-Path $ToolsDirectory "wix-$WixVersion"
    $candle = Join-Path $toolRoot 'candle.exe'
    $light = Join-Path $toolRoot 'light.exe'
    if ((Test-Path -LiteralPath $candle) -and (Test-Path -LiteralPath $light)) {
        return $toolRoot
    }

    if ($SkipToolDownload) {
        throw "WiX Toolset was not found. Install WiX v3.11 or rerun without -SkipToolDownload."
    }

    New-Item -ItemType Directory -Force -Path $ToolsDirectory | Out-Null
    $zipPath = Join-Path $ToolsDirectory $WixZipName
    if (-not (Test-Path -LiteralPath $zipPath)) {
        Write-Host "Downloading WiX Toolset $WixVersion binaries..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $WixDownloadUrl -OutFile $zipPath -UseBasicParsing
    }

    if (Test-Path -LiteralPath $toolRoot) {
        Remove-Item -LiteralPath $toolRoot -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $toolRoot | Out-Null
    Expand-Archive -LiteralPath $zipPath -DestinationPath $toolRoot -Force

    if (-not ((Test-Path -LiteralPath $candle) -and (Test-Path -LiteralPath $light))) {
        throw "Downloaded WiX Toolset does not contain candle.exe and light.exe in $toolRoot."
    }

    return $toolRoot
}

function New-MsiSource {
    param(
        [string]$Version,
        [string]$BuildDirectory
    )

    $licensePath = Get-RequiredFilePath 'packaging\wix\License.rtf'
    $sources = @{
        Installer = Get-RequiredFilePath 'WindowsZshInstaller.ps1'
        InstallCmd = Get-RequiredFilePath 'Install.cmd'
        CleanCmd = Get-RequiredFilePath 'Clean.cmd'
        RepairCmd = Get-RequiredFilePath 'Repair.cmd'
        RestoreCmd = Get-RequiredFilePath 'Restore.cmd'
        Readme = Get-RequiredFilePath 'README.md'
        Plan = Get-RequiredFilePath 'PLAN.md'
        Experiments = Get-RequiredFilePath 'EXPERIMENTS.md'
        Agent = Get-RequiredFilePath 'AGENT.md'
        AssetsReadme = Get-RequiredFilePath 'assets\README.md'
        License = $licensePath
    }

    foreach ($key in @($sources.Keys)) {
        $sources[$key] = ConvertTo-XmlAttribute $sources[$key]
    }

    $ps = '&quot;[SystemFolder]WindowsPowerShell\v1.0\powershell.exe&quot; -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File &quot;[INSTALLFOLDER]WindowsZshInstaller.ps1&quot;'
    $quiet = '-Quiet -NoElevate'
    $wxs = @"
<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="*" Name="Windows Zsh Installer" Language="1033" Version="$Version" Manufacturer="Windows Zsh Installer" UpgradeCode="{6F2D3278-0A10-4C16-9B19-42BE0E16F3B8}">
    <Package InstallerVersion="500" Compressed="yes" InstallScope="perMachine" InstallPrivileges="elevated" Platform="x64" Description="Machine-wide MSYS2 zsh prompt installer" />
    <MajorUpgrade DowngradeErrorMessage="A newer version of Windows Zsh Installer is already installed." />
    <MediaTemplate EmbedCab="yes" />

    <Property Id="WIXUI_INSTALLDIR" Value="INSTALLFOLDER" />
    <Property Id="WZI_RESTORE" Value="0" Secure="yes" />

    <WixVariable Id="WixUILicenseRtf" Value="$($sources.License)" />
    <UIRef Id="WixUI_FeatureTree" />
    <UIRef Id="WixUI_ErrorProgressText" />

    <Condition Message="Windows Zsh Installer currently supports 64-bit Windows only.">VersionNT64</Condition>

    <Directory Id="TARGETDIR" Name="SourceDir">
      <Directory Id="ProgramFiles64Folder">
        <Directory Id="INSTALLFOLDER" Name="Windows Zsh Installer">
          <Directory Id="AssetsFolder" Name="assets" />
        </Directory>
      </Directory>
    </Directory>

    <DirectoryRef Id="INSTALLFOLDER">
      <Component Id="CoreFilesComponent" Guid="{9D658C31-D540-4C62-807E-2F686AF28E33}" Win64="yes">
        <File Id="WindowsZshInstallerPs1" Source="$($sources.Installer)" KeyPath="yes" />
        <File Id="InstallCmd" Source="$($sources.InstallCmd)" />
        <File Id="CleanCmd" Source="$($sources.CleanCmd)" />
        <File Id="RepairCmd" Source="$($sources.RepairCmd)" />
        <File Id="RestoreCmd" Source="$($sources.RestoreCmd)" />
        <File Id="ReadmeMd" Source="$($sources.Readme)" />
        <File Id="PlanMd" Source="$($sources.Plan)" />
        <File Id="ExperimentsMd" Source="$($sources.Experiments)" />
        <File Id="AgentMd" Source="$($sources.Agent)" />
      </Component>
      <Component Id="CmdShimFeatureMarker" Guid="{AE15EF2C-C9FA-469E-8C68-7E21A96B0A01}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="CmdShim" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="WindowsTerminalFeatureMarker" Guid="{36D67558-7AC3-462E-8F4E-0DC1AC5428E0}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="WindowsTerminalProfile" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="CommonGitFeatureMarker" Guid="{3F73A08C-DFF9-41AF-813B-2E78F09B9E91}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="CommonGit" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="CommonOpenSshFeatureMarker" Guid="{885AE013-6DD0-479B-9B04-6FC233E6E5D8}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="CommonOpenSsh" Type="integer" Value="1" KeyPath="yes" />
      </Component>
    </DirectoryRef>

    <DirectoryRef Id="AssetsFolder">
      <Component Id="AssetsReadmeComponent" Guid="{E65788ED-13AB-46B3-82B7-1BE099B7628B}" Win64="yes">
        <File Id="AssetsReadmeMd" Source="$($sources.AssetsReadme)" KeyPath="yes" />
      </Component>
    </DirectoryRef>

    <Feature Id="CoreFeature" Title="Windows Zsh Prompt" Description="Required machine-wide MSYS2 and zsh prompt installer files." Level="1" Absent="disallow" ConfigurableDirectory="INSTALLFOLDER" Display="expand">
      <ComponentRef Id="CoreFilesComponent" />
      <ComponentRef Id="AssetsReadmeComponent" />
      <Feature Id="WindowsIntegrationsFeature" Title="Windows Integrations" Description="Optional Windows shell and terminal integration." Level="1" Display="expand" AllowAdvertise="no">
        <Feature Id="CmdShimFeature" Title="zsh command shim" Description="Add zsh.cmd to the machine PATH for cmd.exe and PowerShell." Level="2" AllowAdvertise="no">
          <ComponentRef Id="CmdShimFeatureMarker" />
        </Feature>
        <Feature Id="WindowsTerminalFeature" Title="Windows Terminal profile" Description="Add a machine-wide Windows Terminal profile fragment when Windows Terminal is present." Level="2" AllowAdvertise="no">
          <ComponentRef Id="WindowsTerminalFeatureMarker" />
        </Feature>
      </Feature>
      <Feature Id="CommonToolsFeature" Title="Common Unix Tools" Description="Optional MSYS packages for interactive zsh users." Level="1" Display="expand" AllowAdvertise="no">
        <Feature Id="CommonGitFeature" Title="Git" Description="Install MSYS Git. This is not Git for Windows and is scoped to the MSYS2 environment." Level="2" AllowAdvertise="no">
          <ComponentRef Id="CommonGitFeatureMarker" />
        </Feature>
        <Feature Id="CommonOpenSshFeature" Title="OpenSSH" Description="Install MSYS OpenSSH for use inside the zsh prompt." Level="2" AllowAdvertise="no">
          <ComponentRef Id="CommonOpenSshFeatureMarker" />
        </Feature>
      </Feature>
    </Feature>

    <CustomAction Id="WZI_RestoreCore" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps restore $quiet" />
    <CustomAction Id="WZI_InstallCore" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps install $quiet" />
    <CustomAction Id="WZI_RepairCore" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps repair $quiet" />
    <CustomAction Id="WZI_AddCmdShim" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -AddCommandShim" />
    <CustomAction Id="WZI_RemoveCmdShim" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -RemoveCommandShim" />
    <CustomAction Id="WZI_AddWindowsTerminal" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -AddWindowsTerminalProfile" />
    <CustomAction Id="WZI_RemoveWindowsTerminal" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -RemoveWindowsTerminalProfile" />
    <CustomAction Id="WZI_AddCommonGit" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -AddCommonTool git" />
    <CustomAction Id="WZI_RemoveCommonGit" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -RemoveCommonTool git" />
    <CustomAction Id="WZI_AddCommonOpenSsh" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -AddCommonTool openssh" />
    <CustomAction Id="WZI_RemoveCommonOpenSsh" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps modify $quiet -RemoveCommonTool openssh" />
    <CustomAction Id="WZI_CleanCore" Directory="INSTALLFOLDER" Execute="deferred" Return="check" Impersonate="no" ExeCommand="$ps clean $quiet" />

    <InstallExecuteSequence>
      <Custom Action="WZI_RestoreCore" After="InstallFiles">WZI_RESTORE="1" AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_InstallCore" After="WZI_RestoreCore">NOT Installed AND NOT WIX_UPGRADE_DETECTED AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RepairCore" After="WZI_InstallCore">((Installed AND REINSTALL) OR WIX_UPGRADE_DETECTED) AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddCmdShim" After="WZI_RepairCore">&amp;CmdShimFeature=3 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_AddWindowsTerminal" After="WZI_AddCmdShim">&amp;WindowsTerminalFeature=3 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_AddCommonGit" After="WZI_AddWindowsTerminal">&amp;CommonGitFeature=3 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_AddCommonOpenSsh" After="WZI_AddCommonGit">&amp;CommonOpenSshFeature=3 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_RemoveCommonGit" After="WZI_AddCommonOpenSsh">Installed AND &amp;CommonGitFeature=2 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_RemoveCommonOpenSsh" After="WZI_RemoveCommonGit">Installed AND &amp;CommonOpenSshFeature=2 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_RemoveWindowsTerminal" After="WZI_RemoveCommonOpenSsh">Installed AND &amp;WindowsTerminalFeature=2 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_RemoveCmdShim" After="WZI_RemoveWindowsTerminal">Installed AND &amp;CmdShimFeature=2 AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_CleanCore" Before="RemoveFiles">REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE</Custom>
    </InstallExecuteSequence>
  </Product>
</Wix>
"@

    $wxsPath = Join-Path $BuildDirectory 'WindowsZshInstaller.wxs'
    [System.IO.File]::WriteAllText($wxsPath, $wxs, [System.Text.UTF8Encoding]::new($false))
    return $wxsPath
}

$version = Get-InstallerVersion
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$buildDirectory = Join-Path $OutputDirectory 'msi-build'
New-Item -ItemType Directory -Force -Path $buildDirectory | Out-Null

$wixRoot = Get-WixToolsetPath
$candle = Join-Path $wixRoot 'candle.exe'
$light = Join-Path $wixRoot 'light.exe'
$uiExtension = Join-Path $wixRoot 'WixUIExtension.dll'

if (-not (Test-Path -LiteralPath $uiExtension)) {
    throw "Missing WiX UI extension: $uiExtension"
}

$wxsPath = New-MsiSource -Version $version -BuildDirectory $buildDirectory
$wixObj = Join-Path $buildDirectory 'WindowsZshInstaller.wixobj'
$msiPath = Join-Path $OutputDirectory "WindowsZshInstaller-$version.msi"

if (Test-Path -LiteralPath $wixObj) {
    Remove-Item -LiteralPath $wixObj -Force
}
if (Test-Path -LiteralPath $msiPath) {
    Remove-Item -LiteralPath $msiPath -Force
}

& $candle -nologo -arch x64 -ext $uiExtension -out $wixObj $wxsPath
if ($LASTEXITCODE -ne 0) {
    throw "candle.exe failed with exit code $LASTEXITCODE."
}

$lightArguments = @('-nologo')
if (-not $RunIceValidation) {
    $lightArguments += '-sval'
}
$lightArguments += @('-ext', $uiExtension, '-cultures:en-us', '-out', $msiPath, $wixObj)

& $light @lightArguments
if ($LASTEXITCODE -ne 0) {
    throw "light.exe failed with exit code $LASTEXITCODE."
}

Write-Host $msiPath
