param(
    [string]$OutputDirectory,
    [string]$ToolsDirectory,
    [string]$WixToolsetPath,
    [string]$VersionOverride,
    [string]$Culture = 'en-US',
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
    if ($env:WZI_COMMON_FILES) {
        $ToolsDirectory = $env:WZI_COMMON_FILES
    } elseif ($env:USERPROFILE) {
        $ToolsDirectory = Join-Path $env:USERPROFILE 'Projects\Common Files'
    } else {
        $ToolsDirectory = $null
    }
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

function Get-ResourceStringsPath {
    param([string]$CultureName)

    $path = Join-Path $RepoRoot (Join-Path (Join-Path 'resources' $CultureName) 'strings.psd1')
    if (Test-Path -LiteralPath $path) {
        return $path
    }

    if ($CultureName -ne 'en-US') {
        $fallback = Join-Path $RepoRoot 'resources\en-US\strings.psd1'
        if (Test-Path -LiteralPath $fallback) {
            return $fallback
        }
    }

    throw "Missing string resources for culture '$CultureName': $path"
}

function Get-MsiLanguageId {
    param([string]$CultureName)

    $languageIds = @{
        'en-US' = '1033'
    }
    if ($languageIds.ContainsKey($CultureName)) {
        return $languageIds[$CultureName]
    }

    throw "MSI culture '$CultureName' does not have a Windows Installer language id mapping yet."
}

function Get-LocalizedStringTable {
    param([string]$CultureName)

    $path = Get-ResourceStringsPath -CultureName $CultureName
    $strings = Import-PowerShellDataFile -LiteralPath $path
    if (-not $strings -or $strings.Count -eq 0) {
        throw "String resource file is empty: $path"
    }
    return $strings
}

function New-WixLocalizationFile {
    param(
        [string]$CultureName,
        [System.Collections.IDictionary]$Strings,
        [string]$BuildDirectory
    )

    $wxlPath = Join-Path $BuildDirectory "WindowsZshInstaller.$($CultureName.ToLowerInvariant()).wxl"
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('<?xml version="1.0" encoding="utf-8"?>')
    $lines.Add(('<WixLocalization Culture="{0}" xmlns="http://schemas.microsoft.com/wix/2006/localization">' -f (ConvertTo-XmlAttribute $CultureName.ToLowerInvariant())))
    foreach ($key in @($Strings.Keys | Sort-Object)) {
        $id = [string]$key
        if ($id -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            throw "Invalid WiX localization id '$id' in string resources."
        }
        $value = ConvertTo-XmlAttribute ([string]$Strings[$key])
        $lines.Add(('  <String Id="{0}">{1}</String>' -f $id, $value))
    }
    $lines.Add('</WixLocalization>')
    [System.IO.File]::WriteAllLines($wxlPath, $lines, [System.Text.UTF8Encoding]::new($false))
    return $wxlPath
}

function Get-RequiredFilePath {
    param([string]$RelativePath)

    $path = Join-Path $RepoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Missing required MSI source file: $path"
    }
    return $path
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

function Assert-ToolCachePath {
    param(
        [string]$Path,
        [string]$ExpectedParent
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $fullParent = [System.IO.Path]::GetFullPath($ExpectedParent).TrimEnd('\')
    if (-not $fullPath.StartsWith($fullParent, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to modify tool cache path outside shared tools directory: $Path"
    }
}

function Get-WixToolsetPath {
    if ($WixToolsetPath) {
        if (Test-WixToolsetRoot -Path $WixToolsetPath) {
            return ([System.IO.Path]::GetFullPath($WixToolsetPath))
        }
        throw "-WixToolsetPath does not contain candle.exe and light.exe: $WixToolsetPath"
    }

    $candidate = Get-Command -Name candle.exe -ErrorAction SilentlyContinue
    if ($candidate) {
        $toolRoot = Split-Path -Parent $candidate.Source
        if (Test-WixToolsetRoot -Path $toolRoot) {
            return $toolRoot
        }
    }

    if ($ToolsDirectory) {
        $toolRoot = Join-Path $ToolsDirectory "wix-$WixVersion"
        if (Test-WixToolsetRoot -Path $toolRoot) {
            return $toolRoot
        }
    }

    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $base) {
            continue
        }
        $installedRoot = Join-Path $base 'WiX Toolset v3.11\bin'
        if (Test-WixToolsetRoot -Path $installedRoot) {
            return $installedRoot
        }
    }

    if (-not $ToolsDirectory) {
        throw "WiX Toolset v$WixVersion was not found and no shared tools directory could be resolved. Set WZI_COMMON_FILES, pass -ToolsDirectory, pass -WixToolsetPath, or run .\eng\Bootstrap-BuildEnvironment.ps1 -InstallMissing."
    }

    $toolRoot = Join-Path $ToolsDirectory "wix-$WixVersion"
    $candle = Join-Path $toolRoot 'candle.exe'
    $light = Join-Path $toolRoot 'light.exe'

    if ($SkipToolDownload) {
        throw "WiX Toolset v$WixVersion was not found. Run .\eng\Bootstrap-BuildEnvironment.ps1 -InstallMissing, pass -WixToolsetPath, or rerun without -SkipToolDownload to download portable WiX into the shared tools directory: $ToolsDirectory"
    }

    New-Item -ItemType Directory -Force -Path $ToolsDirectory | Out-Null
    $zipPath = Join-Path $ToolsDirectory $WixZipName
    Assert-ToolCachePath -Path $zipPath -ExpectedParent $ToolsDirectory
    Assert-ToolCachePath -Path $toolRoot -ExpectedParent $ToolsDirectory

    if (-not (Test-Path -LiteralPath $zipPath)) {
        Write-Host "Downloading WiX Toolset $WixVersion binaries to $zipPath..."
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
        [string]$BuildDirectory,
        [string]$CultureName
    )

    $languageId = Get-MsiLanguageId -CultureName $CultureName
    $localizedStrings = Get-LocalizedStringTable -CultureName $CultureName
    $wxlPath = New-WixLocalizationFile -CultureName $CultureName -Strings $localizedStrings -BuildDirectory $BuildDirectory

    $licensePath = Get-RequiredFilePath 'packaging\wix\License.rtf'
    $sources = @{
        Installer = Get-RequiredFilePath 'WindowsZshInstaller.ps1'
        InstallCmd = Get-RequiredFilePath 'Install.cmd'
        CleanCmd = Get-RequiredFilePath 'Clean.cmd'
        RepairCmd = Get-RequiredFilePath 'Repair.cmd'
        RestoreCmd = Get-RequiredFilePath 'Restore.cmd'
        Readme = Get-RequiredFilePath 'README.md'
        AssetsReadme = Get-RequiredFilePath 'assets\README.md'
        ResourcesEnUsStrings = Get-RequiredFilePath 'resources\en-US\strings.psd1'
        License = $licensePath
    }

    foreach ($key in @($sources.Keys)) {
        $sources[$key] = ConvertTo-XmlAttribute $sources[$key]
    }

    $ps = '&quot;[System64Folder]WindowsPowerShell\v1.0\powershell.exe&quot; -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File &quot;[INSTALLFOLDER]WindowsZshInstaller.ps1&quot;'
    $quiet = '-Quiet -NoElevate -MsiManaged'
    $featureStateChangeConditions = @(
        '&amp;CommonGitFeature=3',
        'Installed AND &amp;CommonGitFeature=2',
        '&amp;CommonOpenSshFeature=3',
        'Installed AND &amp;CommonOpenSshFeature=2',
        '&amp;EnvMsysFeature=3',
        'Installed AND &amp;EnvMsysFeature=2',
        '&amp;EnvMingw32Feature=3',
        'Installed AND &amp;EnvMingw32Feature=2',
        '&amp;EnvMingw64Feature=3',
        'Installed AND &amp;EnvMingw64Feature=2',
        '&amp;EnvClang64Feature=3',
        'Installed AND &amp;EnvClang64Feature=2',
        '&amp;EnvClangArm64Feature=3',
        'Installed AND &amp;EnvClangArm64Feature=2',
        '&amp;CmdShimFeature=3',
        'Installed AND &amp;CmdShimFeature=2',
        '&amp;ExplorerContextMenuFeature=3',
        'Installed AND &amp;ExplorerContextMenuFeature=2',
        '&amp;ShAssociationFeature=3',
        'Installed AND &amp;ShAssociationFeature=2',
        '&amp;WindowsTerminalFeature=3',
        'Installed AND &amp;WindowsTerminalFeature=2'
    )
    $writeInstallStateCondition = @(
        'NOT Installed',
        'WIX_UPGRADE_DETECTED',
        'WZI_ADOPT_EXISTING="1"',
        'WZI_RESTORE="1"',
        'REINSTALL'
    ) + $featureStateChangeConditions
    $writeInstallStateCondition = 'NOT REMOVE~="ALL" AND (' + ($writeInstallStateCondition -join ' OR ') + ')'
    $wxs = @"
<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="*" Name="!(loc.ProductName)" Language="$languageId" Version="$Version" Manufacturer="!(loc.ManufacturerName)" UpgradeCode="{6F2D3278-0A10-4C16-9B19-42BE0E16F3B8}">
    <Package InstallerVersion="500" Compressed="yes" InstallScope="perMachine" InstallPrivileges="elevated" Platform="x64" Description="!(loc.MsiPackageDescription)" />
    <MajorUpgrade AllowSameVersionUpgrades="yes" DowngradeErrorMessage="!(loc.MsiDowngradeError)" />
    <MediaTemplate EmbedCab="yes" />

    <Property Id="WIXUI_INSTALLDIR" Value="INSTALLFOLDER" />
    <Property Id="WZI_RESTORE" Value="0" Secure="yes" />
    <Property Id="WZI_ADOPT_EXISTING" Value="0" Secure="yes" />
    <Property Id="WZI_SKIP_CLEAN" Value="0" Secure="yes" />
    <Property Id="WZI_VERIFY_ACTION_BUTTON" Value="!(loc.MsiVerifyRemoveButton)" />
    <Property Id="WZI_UI_SHORTCUT" Value="1" />
    <Property Id="MsiLogging" Value="voicewarmupx" />
    <Property Id="QtExec64CmdLine" Value="cmd.exe /c exit /b 0" />

    <WixVariable Id="WixUILicenseRtf" Value="$($sources.License)" />
    <UIRef Id="WixUI_FeatureTree" />
    <UIRef Id="WixUI_ErrorProgressText" />
    <CustomActionRef Id="QtExec64" />
    <UI>
      <ProgressText Action="WZI_RestoreCore">!(loc.MsiProgressRestoreCore)</ProgressText>
      <ProgressText Action="WZI_PrepareOptLayout">!(loc.MsiProgressPrepareOptLayout)</ProgressText>
      <ProgressText Action="WZI_DownloadMsys2">!(loc.MsiProgressDownloadMsys2)</ProgressText>
      <ProgressText Action="WZI_ExtractMsys2">!(loc.MsiProgressExtractMsys2)</ProgressText>
      <ProgressText Action="WZI_ConfigureMsys2Runtime">!(loc.MsiProgressConfigureMsys2Runtime)</ProgressText>
      <ProgressText Action="WZI_FirstRunMsys2">!(loc.MsiProgressFirstRunMsys2)</ProgressText>
      <ProgressText Action="WZI_UpdateMsys2Core">!(loc.MsiProgressUpdateMsys2Core)</ProgressText>
      <ProgressText Action="WZI_UpdateMsys2Packages">!(loc.MsiProgressUpdateMsys2Packages)</ProgressText>
      <ProgressText Action="WZI_InstallZsh">!(loc.MsiProgressInstallZsh)</ProgressText>
      <ProgressText Action="WZI_CleanPackageCache">!(loc.MsiProgressCleanPackageCache)</ProgressText>
      <ProgressText Action="WZI_ConfigureZsh">!(loc.MsiProgressConfigureZsh)</ProgressText>
      <ProgressText Action="WZI_CreateShortcut">!(loc.MsiProgressCreateShortcut)</ProgressText>
      <ProgressText Action="WZI_WriteInstallState">!(loc.MsiProgressWriteInstallState)</ProgressText>
      <ProgressText Action="WZI_RepairCore">!(loc.MsiProgressRepairCore)</ProgressText>
      <ProgressText Action="WZI_AddCmdShim">!(loc.MsiProgressAddCmdShim)</ProgressText>
      <ProgressText Action="WZI_RemoveCmdShim">!(loc.MsiProgressRemoveCmdShim)</ProgressText>
      <ProgressText Action="WZI_AddWindowsTerminal">!(loc.MsiProgressAddWindowsTerminal)</ProgressText>
      <ProgressText Action="WZI_RemoveWindowsTerminal">!(loc.MsiProgressRemoveWindowsTerminal)</ProgressText>
      <ProgressText Action="WZI_AddExplorerContextMenu">!(loc.MsiProgressAddExplorerContextMenu)</ProgressText>
      <ProgressText Action="WZI_RemoveExplorerContextMenu">!(loc.MsiProgressRemoveExplorerContextMenu)</ProgressText>
      <ProgressText Action="WZI_AddShAssociation">!(loc.MsiProgressAddShAssociation)</ProgressText>
      <ProgressText Action="WZI_RemoveShAssociation">!(loc.MsiProgressRemoveShAssociation)</ProgressText>
      <ProgressText Action="WZI_AddEnvMsys">!(loc.MsiProgressAddEnvMsys)</ProgressText>
      <ProgressText Action="WZI_RemoveEnvMsys">!(loc.MsiProgressRemoveEnvMsys)</ProgressText>
      <ProgressText Action="WZI_AddEnvMingw32">!(loc.MsiProgressAddEnvMingw32)</ProgressText>
      <ProgressText Action="WZI_RemoveEnvMingw32">!(loc.MsiProgressRemoveEnvMingw32)</ProgressText>
      <ProgressText Action="WZI_AddEnvMingw64">!(loc.MsiProgressAddEnvMingw64)</ProgressText>
      <ProgressText Action="WZI_RemoveEnvMingw64">!(loc.MsiProgressRemoveEnvMingw64)</ProgressText>
      <ProgressText Action="WZI_AddEnvClang64">!(loc.MsiProgressAddEnvClang64)</ProgressText>
      <ProgressText Action="WZI_RemoveEnvClang64">!(loc.MsiProgressRemoveEnvClang64)</ProgressText>
      <ProgressText Action="WZI_AddEnvClangArm64">!(loc.MsiProgressAddEnvClangArm64)</ProgressText>
      <ProgressText Action="WZI_RemoveEnvClangArm64">!(loc.MsiProgressRemoveEnvClangArm64)</ProgressText>
      <ProgressText Action="WZI_AddCommonGit">!(loc.MsiProgressAddCommonGit)</ProgressText>
      <ProgressText Action="WZI_RemoveCommonGit">!(loc.MsiProgressRemoveCommonGit)</ProgressText>
      <ProgressText Action="WZI_AddCommonOpenSsh">!(loc.MsiProgressAddCommonOpenSsh)</ProgressText>
      <ProgressText Action="WZI_RemoveCommonOpenSsh">!(loc.MsiProgressRemoveCommonOpenSsh)</ProgressText>
      <ProgressText Action="WZI_CleanCore">!(loc.MsiProgressCleanCore)</ProgressText>

      <Dialog Id="WziFriendlySetupDlg" Width="370" Height="270" Title="[ProductName] Setup">
        <Control Id="BannerBitmap" Type="Bitmap" X="0" Y="0" Width="370" Height="44" TabSkip="no" Text="WixUI_Bmp_Banner" />
        <Control Id="Title" Type="Text" X="15" Y="6" Width="250" Height="15" Transparent="yes" NoPrefix="yes" Text="{\WixUI_Font_Title}!(loc.MsiFriendlyTitle)" />
        <Control Id="Description" Type="Text" X="25" Y="23" Width="280" Height="15" Transparent="yes" NoPrefix="yes" Text="!(loc.MsiFriendlyDescription)" />
        <Control Id="BannerLine" Type="Line" X="0" Y="44" Width="370" Height="0" />

        <Control Id="ShortcutCheckBox" Type="CheckBox" X="55" Y="64" Width="270" Height="17" Property="WZI_UI_SHORTCUT" CheckBoxValue="1" Disabled="yes" Text="!(loc.MsiFriendlyShortcut)" />
        <Control Id="CmdShimCheckBox" Type="CheckBox" X="55" Y="87" Width="270" Height="17" Property="WZI_UI_CMD_SHIM" CheckBoxValue="1" Text="!(loc.MsiFriendlyCmdShim)" />
        <Control Id="WindowsTerminalCheckBox" Type="CheckBox" X="55" Y="110" Width="270" Height="17" Property="WZI_UI_WINDOWS_TERMINAL" CheckBoxValue="1" Text="!(loc.MsiFriendlyWindowsTerminal)" />
        <Control Id="GitCheckBox" Type="CheckBox" X="55" Y="133" Width="270" Height="17" Property="WZI_UI_GIT" CheckBoxValue="1" Text="!(loc.MsiFriendlyGit)" />
        <Control Id="OpenSshCheckBox" Type="CheckBox" X="55" Y="156" Width="270" Height="17" Property="WZI_UI_OPENSSH" CheckBoxValue="1" Text="!(loc.MsiFriendlyOpenSsh)" />

        <Control Id="OptNote" Type="Text" X="55" Y="184" Width="280" Height="24" Text="!(loc.MsiFriendlyOptNote)" />
        <Control Id="AdvancedCheckBox" Type="CheckBox" X="55" Y="212" Width="270" Height="17" Property="WZI_UI_ADVANCED" CheckBoxValue="1" Text="!(loc.MsiFriendlyAdvanced)" />

        <Control Id="BottomLine" Type="Line" X="0" Y="234" Width="370" Height="0" />
        <Control Id="Back" Type="PushButton" X="180" Y="243" Width="56" Height="17" Text="!(loc.WixUIBack)" />
        <Control Id="Next" Type="PushButton" X="236" Y="243" Width="56" Height="17" Default="yes" Text="!(loc.WixUINext)" />
        <Control Id="Cancel" Type="PushButton" X="304" Y="243" Width="56" Height="17" Cancel="yes" Text="!(loc.WixUICancel)">
          <Publish Event="SpawnDialog" Value="CancelDlg">1</Publish>
        </Control>
      </Dialog>

      <Dialog Id="WziSummaryDlg" Width="370" Height="270" Title="[ProductName] Setup">
        <Control Id="BannerBitmap" Type="Bitmap" X="0" Y="0" Width="370" Height="44" TabSkip="no" Text="WixUI_Bmp_Banner" />
        <Control Id="Title" Type="Text" X="15" Y="6" Width="250" Height="15" Transparent="yes" NoPrefix="yes" Text="{\WixUI_Font_Title}!(loc.MsiSummaryTitle)" />
        <Control Id="Description" Type="Text" X="25" Y="23" Width="280" Height="15" Transparent="yes" NoPrefix="yes" Text="!(loc.MsiSummaryDescription)" />
        <Control Id="BannerLine" Type="Line" X="0" Y="44" Width="370" Height="0" />

        <Control Id="RequiredHeader" Type="Text" X="55" Y="58" Width="285" Height="17" Text="!(loc.MsiSummaryRequiredHeader)" />
        <Control Id="Msys2Line" Type="Text" X="75" Y="78" Width="250" Height="12" Text="!(loc.MsiSummaryMsys2Line)" />
        <Control Id="ZshLine" Type="Text" X="75" Y="93" Width="250" Height="12" Text="!(loc.MsiSummaryZshLine)" />
        <Control Id="ShortcutLine" Type="Text" X="75" Y="108" Width="250" Height="12" Text="!(loc.MsiSummaryShortcutLine)" />
        <Control Id="OptLine" Type="Text" X="75" Y="123" Width="260" Height="12" Text="!(loc.MsiSummaryOptLine)" />

        <Control Id="OptionalHeader" Type="Text" X="55" Y="145" Width="285" Height="17" Text="!(loc.MsiSummaryOptionalHeader)" />
        <Control Id="NoOptionalLine" Type="Text" X="75" Y="165" Width="250" Height="12" Hidden="yes" Text="!(loc.MsiSummaryNoOptional)">
          <Condition Action="show">NOT WZI_UI_CMD_SHIM="1" AND NOT WZI_UI_WINDOWS_TERMINAL="1" AND NOT WZI_UI_GIT="1" AND NOT WZI_UI_OPENSSH="1" AND NOT WZI_UI_ADVANCED_SELECTED="1"</Condition>
          <Condition Action="hide">WZI_UI_CMD_SHIM="1" OR WZI_UI_WINDOWS_TERMINAL="1" OR WZI_UI_GIT="1" OR WZI_UI_OPENSSH="1" OR WZI_UI_ADVANCED_SELECTED="1"</Condition>
        </Control>
        <Control Id="CmdShimLine" Type="Text" X="75" Y="165" Width="250" Height="12" Hidden="yes" Text="!(loc.MsiSummaryCmdShimLine)">
          <Condition Action="show">WZI_UI_CMD_SHIM="1"</Condition>
          <Condition Action="hide">NOT WZI_UI_CMD_SHIM="1"</Condition>
        </Control>
        <Control Id="WindowsTerminalLine" Type="Text" X="75" Y="180" Width="250" Height="12" Hidden="yes" Text="!(loc.MsiSummaryWindowsTerminalLine)">
          <Condition Action="show">WZI_UI_WINDOWS_TERMINAL="1"</Condition>
          <Condition Action="hide">NOT WZI_UI_WINDOWS_TERMINAL="1"</Condition>
        </Control>
        <Control Id="GitLine" Type="Text" X="75" Y="195" Width="250" Height="12" Hidden="yes" Text="!(loc.MsiSummaryGitLine)">
          <Condition Action="show">WZI_UI_GIT="1"</Condition>
          <Condition Action="hide">NOT WZI_UI_GIT="1"</Condition>
        </Control>
        <Control Id="OpenSshLine" Type="Text" X="75" Y="210" Width="250" Height="12" Hidden="yes" Text="!(loc.MsiSummaryOpenSshLine)">
          <Condition Action="show">WZI_UI_OPENSSH="1"</Condition>
          <Condition Action="hide">NOT WZI_UI_OPENSSH="1"</Condition>
        </Control>
        <Control Id="AdvancedLine" Type="Text" X="75" Y="225" Width="250" Height="12" Hidden="yes" Text="!(loc.MsiSummaryAdvancedLine)">
          <Condition Action="show">WZI_UI_ADVANCED_SELECTED="1"</Condition>
          <Condition Action="hide">NOT WZI_UI_ADVANCED_SELECTED="1"</Condition>
        </Control>

        <Control Id="BottomLine" Type="Line" X="0" Y="234" Width="370" Height="0" />
        <Control Id="Back" Type="PushButton" X="180" Y="243" Width="56" Height="17" Text="!(loc.WixUIBack)" />
        <Control Id="Install" Type="PushButton" X="236" Y="243" Width="56" Height="17" Hidden="yes" Disabled="yes" ElevationShield="yes" Text="!(loc.MsiSummaryInstallButton)">
          <Condition Action="show">1</Condition>
          <Condition Action="enable">1</Condition>
          <Condition Action="default">1</Condition>
        </Control>
        <Control Id="Cancel" Type="PushButton" X="304" Y="243" Width="56" Height="17" Cancel="yes" Text="!(loc.WixUICancel)">
          <Publish Event="SpawnDialog" Value="CancelDlg">1</Publish>
        </Control>
      </Dialog>

      <Dialog Id="WziMaintenanceTypeDlg" Width="370" Height="270" Title="[ProductName] Setup">
        <Control Id="BannerBitmap" Type="Bitmap" X="0" Y="0" Width="370" Height="44" TabSkip="no" Text="WixUI_Bmp_Banner" />
        <Control Id="Title" Type="Text" X="15" Y="6" Width="330" Height="15" Transparent="yes" NoPrefix="yes" Text="{\WixUI_Font_Title}!(loc.MsiMaintenanceTitle)" />
        <Control Id="Description" Type="Text" X="25" Y="23" Width="330" Height="15" Transparent="yes" NoPrefix="yes" Text="!(loc.MsiMaintenanceDescription)" />
        <Control Id="BannerLine" Type="Line" X="0" Y="44" Width="370" Height="0" />

        <Control Id="ChangeButton" Type="PushButton" X="59" Y="58" Width="56" Height="17" Text="!(loc.MsiMaintenanceChangeButton)" />
        <Control Id="ChangeText" Type="Text" X="125" Y="55" Width="220" Height="28" Text="!(loc.MsiMaintenanceChangeText)" />

        <Control Id="RepairButton" Type="PushButton" X="59" Y="103" Width="56" Height="17" Text="!(loc.MsiMaintenanceRepairButton)" />
        <Control Id="RepairText" Type="Text" X="125" Y="100" Width="220" Height="36" Text="!(loc.MsiMaintenanceRepairText)" />

        <Control Id="RestoreButton" Type="PushButton" X="59" Y="153" Width="56" Height="17" ElevationShield="yes" Text="!(loc.MsiMaintenanceRestoreButton)" />
        <Control Id="RestoreText" Type="Text" X="125" Y="145" Width="220" Height="46" Text="!(loc.MsiMaintenanceRestoreText)" />

        <Control Id="RemoveButton" Type="PushButton" X="59" Y="207" Width="56" Height="17" Text="!(loc.MsiMaintenanceRemoveButton)" />
        <Control Id="RemoveText" Type="Text" X="125" Y="204" Width="220" Height="24" Text="!(loc.MsiMaintenanceRemoveText)" />

        <Control Id="BottomLine" Type="Line" X="0" Y="234" Width="370" Height="0" />
        <Control Id="Back" Type="PushButton" X="180" Y="243" Width="56" Height="17" Text="!(loc.WixUIBack)" />
        <Control Id="Next" Type="PushButton" X="236" Y="243" Width="56" Height="17" Disabled="yes" Text="!(loc.WixUINext)" />
        <Control Id="Cancel" Type="PushButton" X="304" Y="243" Width="56" Height="17" Cancel="yes" Text="!(loc.WixUICancel)">
          <Publish Event="SpawnDialog" Value="CancelDlg">1</Publish>
        </Control>
      </Dialog>

      <Dialog Id="WziRestoreConfirmDlg" Width="370" Height="270" Title="[ProductName] Setup">
        <Control Id="BannerBitmap" Type="Bitmap" X="0" Y="0" Width="370" Height="44" TabSkip="no" Text="WixUI_Bmp_Banner" />
        <Control Id="Title" Type="Text" X="15" Y="6" Width="330" Height="15" Transparent="yes" NoPrefix="yes" Text="{\WixUI_Font_Title}!(loc.MsiRestoreConfirmTitle)" />
        <Control Id="Description" Type="Text" X="25" Y="23" Width="330" Height="15" Transparent="yes" NoPrefix="yes" Text="!(loc.MsiRestoreConfirmDescription)" />
        <Control Id="BannerLine" Type="Line" X="0" Y="44" Width="370" Height="0" />

        <Control Id="WarningHeader" Type="Text" X="55" Y="68" Width="285" Height="18" Text="!(loc.MsiRestoreWarningHeader)" />
        <Control Id="WarningText" Type="Text" X="55" Y="92" Width="285" Height="72" Text="!(loc.MsiRestoreWarningText)" />
        <Control Id="SecondWarning" Type="Text" X="55" Y="174" Width="285" Height="36" Text="!(loc.MsiRestoreSecondWarning)" />

        <Control Id="BottomLine" Type="Line" X="0" Y="234" Width="370" Height="0" />
        <Control Id="Back" Type="PushButton" X="180" Y="243" Width="56" Height="17" Text="!(loc.WixUIBack)" />
        <Control Id="Remove" Type="PushButton" X="236" Y="243" Width="56" Height="17" Hidden="yes" Disabled="yes" ElevationShield="yes" Text="!(loc.MsiRestoreButton)">
          <Condition Action="show">ALLUSERS</Condition>
          <Condition Action="enable">1</Condition>
          <Condition Action="default">1</Condition>
        </Control>
        <Control Id="Cancel" Type="PushButton" X="304" Y="243" Width="56" Height="17" Cancel="yes" Text="!(loc.WixUICancel)">
          <Publish Event="SpawnDialog" Value="CancelDlg">1</Publish>
        </Control>
      </Dialog>

      <Publish Dialog="LicenseAgreementDlg" Control="Next" Event="NewDialog" Value="WziFriendlySetupDlg" Order="3">LicenseAccepted = "1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Back" Event="NewDialog" Value="LicenseAgreementDlg">1</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="AddLocal" Value="CmdShimFeature" Order="1">WZI_UI_CMD_SHIM="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="Remove" Value="CmdShimFeature" Order="2">NOT WZI_UI_CMD_SHIM="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="AddLocal" Value="WindowsTerminalFeature" Order="3">WZI_UI_WINDOWS_TERMINAL="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="Remove" Value="WindowsTerminalFeature" Order="4">NOT WZI_UI_WINDOWS_TERMINAL="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="AddLocal" Value="CommonGitFeature" Order="5">WZI_UI_GIT="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="Remove" Value="CommonGitFeature" Order="6">NOT WZI_UI_GIT="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="AddLocal" Value="CommonOpenSshFeature" Order="7">WZI_UI_OPENSSH="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="Remove" Value="CommonOpenSshFeature" Order="8">NOT WZI_UI_OPENSSH="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="NewDialog" Value="WziSummaryDlg" Order="20">NOT WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="WziFriendlySetupDlg" Control="Next" Event="NewDialog" Value="CustomizeDlg" Order="21">WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_CMD_SHIM" Value="1" Order="1">&amp;CmdShimFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_CMD_SHIM" Value="{}" Order="2">NOT &amp;CmdShimFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_WINDOWS_TERMINAL" Value="1" Order="3">&amp;WindowsTerminalFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_WINDOWS_TERMINAL" Value="{}" Order="4">NOT &amp;WindowsTerminalFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_GIT" Value="1" Order="5">&amp;CommonGitFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_GIT" Value="{}" Order="6">NOT &amp;CommonGitFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_OPENSSH" Value="1" Order="7">&amp;CommonOpenSshFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_OPENSSH" Value="{}" Order="8">NOT &amp;CommonOpenSshFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_ADVANCED_SELECTED" Value="1" Order="9">&amp;ExplorerContextMenuFeature=3 OR &amp;ShAssociationFeature=3 OR &amp;EnvMsysFeature=3 OR &amp;EnvMingw32Feature=3 OR &amp;EnvMingw64Feature=3 OR &amp;EnvClang64Feature=3 OR &amp;EnvClangArm64Feature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Property="WZI_UI_ADVANCED_SELECTED" Value="{}" Order="10">NOT (&amp;ExplorerContextMenuFeature=3 OR &amp;ShAssociationFeature=3 OR &amp;EnvMsysFeature=3 OR &amp;EnvMingw32Feature=3 OR &amp;EnvMingw64Feature=3 OR &amp;EnvClang64Feature=3 OR &amp;EnvClangArm64Feature=3)</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Event="NewDialog" Value="WziSummaryDlg" Order="20">WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="CustomizeDlg" Control="Next" Event="NewDialog" Value="VerifyReadyDlg" Order="21">NOT WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_CMD_SHIM" Value="1" Order="1">&amp;CmdShimFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_CMD_SHIM" Value="{}" Order="2">NOT &amp;CmdShimFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_WINDOWS_TERMINAL" Value="1" Order="3">&amp;WindowsTerminalFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_WINDOWS_TERMINAL" Value="{}" Order="4">NOT &amp;WindowsTerminalFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_GIT" Value="1" Order="5">&amp;CommonGitFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_GIT" Value="{}" Order="6">NOT &amp;CommonGitFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_OPENSSH" Value="1" Order="7">&amp;CommonOpenSshFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Property="WZI_UI_OPENSSH" Value="{}" Order="8">NOT &amp;CommonOpenSshFeature=3</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Event="NewDialog" Value="WziMaintenanceTypeDlg" Order="20">Installed AND WixUI_InstallMode="Change"</Publish>
      <Publish Dialog="CustomizeDlg" Control="Back" Event="NewDialog" Value="WziFriendlySetupDlg" Order="21">NOT Installed</Publish>
      <Publish Dialog="WziSummaryDlg" Control="Back" Event="NewDialog" Value="CustomizeDlg" Order="1">WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="WziSummaryDlg" Control="Back" Event="NewDialog" Value="WziFriendlySetupDlg" Order="2">NOT WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="WziSummaryDlg" Control="Install" Event="EndDialog" Value="Return">1</Publish>
      <Publish Dialog="VerifyReadyDlg" Control="Back" Event="NewDialog" Value="CustomizeDlg" Order="3">WZI_UI_ADVANCED="1"</Publish>
      <Publish Dialog="MaintenanceWelcomeDlg" Control="Next" Event="NewDialog" Value="WziMaintenanceTypeDlg" Order="2">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="Back" Event="NewDialog" Value="MaintenanceWelcomeDlg">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="ChangeButton" Property="WixUI_InstallMode" Value="Change" Order="1">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="ChangeButton" Event="NewDialog" Value="CustomizeDlg" Order="2">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RepairButton" Property="WixUI_InstallMode" Value="Repair" Order="1">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RepairButton" Property="WZI_VERIFY_ACTION_BUTTON" Value="!(loc.MsiVerifyRepairButton)" Order="2">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RepairButton" Event="NewDialog" Value="VerifyReadyDlg" Order="3">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RestoreButton" Property="WZI_RESTORE" Value="1" Order="1">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RestoreButton" Event="NewDialog" Value="WziRestoreConfirmDlg" Order="2">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RemoveButton" Property="WixUI_InstallMode" Value="Remove" Order="1">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RemoveButton" Property="WZI_VERIFY_ACTION_BUTTON" Value="!(loc.MsiVerifyRemoveButton)" Order="2">1</Publish>
      <Publish Dialog="WziMaintenanceTypeDlg" Control="RemoveButton" Event="NewDialog" Value="VerifyReadyDlg" Order="3">1</Publish>
      <Publish Dialog="WziRestoreConfirmDlg" Control="Back" Property="WZI_RESTORE" Value="{}" Order="1">1</Publish>
      <Publish Dialog="WziRestoreConfirmDlg" Control="Back" Event="NewDialog" Value="WziMaintenanceTypeDlg" Order="2">1</Publish>
      <Publish Dialog="WziRestoreConfirmDlg" Control="Remove" Property="WZI_RESTORE" Value="1" Order="1">1</Publish>
      <Publish Dialog="WziRestoreConfirmDlg" Control="Remove" Event="EndDialog" Value="Return" Order="2">1</Publish>
      <Publish Dialog="VerifyReadyDlg" Control="Back" Event="NewDialog" Value="WziMaintenanceTypeDlg" Order="2">Installed AND NOT PATCH AND NOT WZI_UI_ADVANCED="1"</Publish>
    </UI>

    <Condition Message="Windows Zsh Installer currently supports 64-bit Windows only.">VersionNT64</Condition>

    <Directory Id="TARGETDIR" Name="SourceDir">
      <Directory Id="ProgramFiles64Folder">
        <Directory Id="INSTALLFOLDER" Name="Windows Zsh Installer">
          <Directory Id="AssetsFolder" Name="assets" />
          <Directory Id="ResourcesFolder" Name="resources">
            <Directory Id="ResourcesEnUsFolder" Name="en-US" />
          </Directory>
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
      </Component>
      <Component Id="CmdShimFeatureMarker" Guid="{AE15EF2C-C9FA-469E-8C68-7E21A96B0A01}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="CmdShim" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="WindowsTerminalFeatureMarker" Guid="{36D67558-7AC3-462E-8F4E-0DC1AC5428E0}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="WindowsTerminalProfile" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="ExplorerContextMenuFeatureMarker" Guid="{ADB91EFB-434D-48A1-A33D-060BCA2FCCD4}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="ExplorerContextMenu" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="ShAssociationFeatureMarker" Guid="{AD00EA5B-0E82-4F1A-B1EF-4584A37478CE}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="ShAssociation" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="EnvMsysFeatureMarker" Guid="{D415E288-BC42-457D-A022-8CAC579E096C}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="EnvMSYS" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="EnvMingw32FeatureMarker" Guid="{7EB51616-BD4C-42CF-BDBD-76AE46DF04D4}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="EnvMINGW32" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="EnvMingw64FeatureMarker" Guid="{0B49314F-BD6B-478D-85A4-E0748C1EC7C7}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="EnvMINGW64" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="EnvClang64FeatureMarker" Guid="{24AE7A62-3255-45C4-9D9C-50EDD04FAD8B}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="EnvCLANG64" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Id="EnvClangArm64FeatureMarker" Guid="{53D43D26-77B4-452C-8FA2-0C0A9C1F49BB}" Win64="yes">
        <RegistryValue Root="HKLM" Key="Software\WindowsZshInstaller\MSI" Name="EnvCLANGARM64" Type="integer" Value="1" KeyPath="yes" />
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

    <DirectoryRef Id="ResourcesEnUsFolder">
      <Component Id="ResourcesEnUsStringsComponent" Guid="{BC72E1C4-6912-4D05-BEAE-43A9500C2995}" Win64="yes">
        <File Id="ResourcesEnUsStringsPsd1" Source="$($sources.ResourcesEnUsStrings)" KeyPath="yes" />
      </Component>
    </DirectoryRef>

    <Feature Id="CoreFeature" Title="!(loc.MsiFeatureCoreTitle)" Description="!(loc.MsiFeatureCoreDescription)" Level="1" Absent="disallow" ConfigurableDirectory="INSTALLFOLDER" Display="expand">
      <ComponentRef Id="CoreFilesComponent" />
      <ComponentRef Id="AssetsReadmeComponent" />
      <ComponentRef Id="ResourcesEnUsStringsComponent" />
      <Feature Id="WindowsIntegrationsFeature" Title="!(loc.MsiFeatureWindowsIntegrationsTitle)" Description="!(loc.MsiFeatureWindowsIntegrationsDescription)" Level="1" Display="expand" AllowAdvertise="no">
        <Feature Id="CmdShimFeature" Title="!(loc.MsiFeatureCmdShimTitle)" Description="!(loc.MsiFeatureCmdShimDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="CmdShimFeatureMarker" />
        </Feature>
        <Feature Id="WindowsTerminalFeature" Title="!(loc.MsiFeatureWindowsTerminalTitle)" Description="!(loc.MsiFeatureWindowsTerminalDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="WindowsTerminalFeatureMarker" />
        </Feature>
        <Feature Id="ExplorerContextMenuFeature" Title="!(loc.MsiFeatureExplorerContextMenuTitle)" Description="!(loc.MsiFeatureExplorerContextMenuDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="ExplorerContextMenuFeatureMarker" />
        </Feature>
        <Feature Id="ShAssociationFeature" Title="!(loc.MsiFeatureShAssociationTitle)" Description="!(loc.MsiFeatureShAssociationDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="ShAssociationFeatureMarker" />
        </Feature>
      </Feature>
      <Feature Id="EnvironmentProfilesFeature" Title="!(loc.MsiFeatureEnvironmentProfilesTitle)" Description="!(loc.MsiFeatureEnvironmentProfilesDescription)" Level="1" Display="expand" AllowAdvertise="no">
        <Feature Id="EnvMsysFeature" Title="!(loc.MsiFeatureEnvMsysTitle)" Description="!(loc.MsiFeatureEnvMsysDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="EnvMsysFeatureMarker" />
        </Feature>
        <Feature Id="EnvMingw32Feature" Title="!(loc.MsiFeatureEnvMingw32Title)" Description="!(loc.MsiFeatureEnvMingw32Description)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="EnvMingw32FeatureMarker" />
        </Feature>
        <Feature Id="EnvMingw64Feature" Title="!(loc.MsiFeatureEnvMingw64Title)" Description="!(loc.MsiFeatureEnvMingw64Description)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="EnvMingw64FeatureMarker" />
        </Feature>
        <Feature Id="EnvClang64Feature" Title="!(loc.MsiFeatureEnvClang64Title)" Description="!(loc.MsiFeatureEnvClang64Description)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="EnvClang64FeatureMarker" />
        </Feature>
        <Feature Id="EnvClangArm64Feature" Title="!(loc.MsiFeatureEnvClangArm64Title)" Description="!(loc.MsiFeatureEnvClangArm64Description)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="EnvClangArm64FeatureMarker" />
        </Feature>
      </Feature>
      <Feature Id="CommonToolsFeature" Title="!(loc.MsiFeatureCommonToolsTitle)" Description="!(loc.MsiFeatureCommonToolsDescription)" Level="1" Display="expand" AllowAdvertise="no">
        <Feature Id="CommonGitFeature" Title="!(loc.MsiFeatureCommonGitTitle)" Description="!(loc.MsiFeatureCommonGitDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="CommonGitFeatureMarker" />
        </Feature>
        <Feature Id="CommonOpenSshFeature" Title="!(loc.MsiFeatureCommonOpenSshTitle)" Description="!(loc.MsiFeatureCommonOpenSshDescription)" Level="2" AllowAdvertise="no">
          <ComponentRef Id="CommonOpenSshFeatureMarker" />
        </Feature>
      </Feature>
    </Feature>

    <CustomAction Id="SetWZI_RestoreCore" Property="WZI_RestoreCore" Value="$ps clean $quiet" />
    <CustomAction Id="SetWZI_PrepareOptLayout" Property="WZI_PrepareOptLayout" Value="$ps phase $quiet -PhaseName prepare-opt" />
    <CustomAction Id="SetWZI_DownloadMsys2" Property="WZI_DownloadMsys2" Value="$ps phase $quiet -PhaseName download-msys2" />
    <CustomAction Id="SetWZI_ExtractMsys2" Property="WZI_ExtractMsys2" Value="$ps phase $quiet -PhaseName extract-msys2" />
    <CustomAction Id="SetWZI_ConfigureMsys2Runtime" Property="WZI_ConfigureMsys2Runtime" Value="$ps phase $quiet -PhaseName configure-msys2-runtime" />
    <CustomAction Id="SetWZI_FirstRunMsys2" Property="WZI_FirstRunMsys2" Value="$ps phase $quiet -PhaseName first-run-msys2" />
    <CustomAction Id="SetWZI_UpdateMsys2Core" Property="WZI_UpdateMsys2Core" Value="$ps phase $quiet -PhaseName update-msys2-core" />
    <CustomAction Id="SetWZI_UpdateMsys2Packages" Property="WZI_UpdateMsys2Packages" Value="$ps phase $quiet -PhaseName update-msys2-packages" />
    <CustomAction Id="SetWZI_InstallZsh" Property="WZI_InstallZsh" Value="$ps phase $quiet -PhaseName install-zsh" />
    <CustomAction Id="SetWZI_RepairCore" Property="WZI_RepairCore" Value="$ps repair $quiet" />
    <CustomAction Id="SetWZI_AddCommonGit" Property="WZI_AddCommonGit" Value="$ps modify $quiet -AddCommonTool git" />
    <CustomAction Id="SetWZI_AddCommonOpenSsh" Property="WZI_AddCommonOpenSsh" Value="$ps modify $quiet -AddCommonTool openssh" />
    <CustomAction Id="SetWZI_RemoveCommonGit" Property="WZI_RemoveCommonGit" Value="$ps modify $quiet -RemoveCommonTool git" />
    <CustomAction Id="SetWZI_RemoveCommonOpenSsh" Property="WZI_RemoveCommonOpenSsh" Value="$ps modify $quiet -RemoveCommonTool openssh" />
    <CustomAction Id="SetWZI_CleanPackageCache" Property="WZI_CleanPackageCache" Value="$ps phase $quiet -PhaseName clean-package-cache" />
    <CustomAction Id="SetWZI_ConfigureZsh" Property="WZI_ConfigureZsh" Value="$ps phase $quiet -PhaseName configure-zsh" />
    <CustomAction Id="SetWZI_CreateShortcut" Property="WZI_CreateShortcut" Value="$ps phase $quiet -PhaseName create-shortcut" />
    <CustomAction Id="SetWZI_AddEnvMsys" Property="WZI_AddEnvMsys" Value="$ps modify $quiet -AddEnvironmentProfile msys" />
    <CustomAction Id="SetWZI_AddEnvMingw32" Property="WZI_AddEnvMingw32" Value="$ps modify $quiet -AddEnvironmentProfile mingw32" />
    <CustomAction Id="SetWZI_AddEnvMingw64" Property="WZI_AddEnvMingw64" Value="$ps modify $quiet -AddEnvironmentProfile mingw64" />
    <CustomAction Id="SetWZI_AddEnvClang64" Property="WZI_AddEnvClang64" Value="$ps modify $quiet -AddEnvironmentProfile clang64" />
    <CustomAction Id="SetWZI_AddEnvClangArm64" Property="WZI_AddEnvClangArm64" Value="$ps modify $quiet -AddEnvironmentProfile clangarm64" />
    <CustomAction Id="SetWZI_RemoveEnvMsys" Property="WZI_RemoveEnvMsys" Value="$ps modify $quiet -RemoveEnvironmentProfile msys" />
    <CustomAction Id="SetWZI_RemoveEnvMingw32" Property="WZI_RemoveEnvMingw32" Value="$ps modify $quiet -RemoveEnvironmentProfile mingw32" />
    <CustomAction Id="SetWZI_RemoveEnvMingw64" Property="WZI_RemoveEnvMingw64" Value="$ps modify $quiet -RemoveEnvironmentProfile mingw64" />
    <CustomAction Id="SetWZI_RemoveEnvClang64" Property="WZI_RemoveEnvClang64" Value="$ps modify $quiet -RemoveEnvironmentProfile clang64" />
    <CustomAction Id="SetWZI_RemoveEnvClangArm64" Property="WZI_RemoveEnvClangArm64" Value="$ps modify $quiet -RemoveEnvironmentProfile clangarm64" />
    <CustomAction Id="SetWZI_AddCmdShim" Property="WZI_AddCmdShim" Value="$ps modify $quiet -AddCommandShim" />
    <CustomAction Id="SetWZI_AddExplorerContextMenu" Property="WZI_AddExplorerContextMenu" Value="$ps modify $quiet -AddExplorerContextMenu" />
    <CustomAction Id="SetWZI_AddShAssociation" Property="WZI_AddShAssociation" Value="$ps modify $quiet -AddShAssociation" />
    <CustomAction Id="SetWZI_AddWindowsTerminal" Property="WZI_AddWindowsTerminal" Value="$ps modify $quiet -AddWindowsTerminalProfile" />
    <CustomAction Id="SetWZI_RemoveWindowsTerminal" Property="WZI_RemoveWindowsTerminal" Value="$ps modify $quiet -RemoveWindowsTerminalProfile" />
    <CustomAction Id="SetWZI_RemoveShAssociation" Property="WZI_RemoveShAssociation" Value="$ps modify $quiet -RemoveShAssociation" />
    <CustomAction Id="SetWZI_RemoveExplorerContextMenu" Property="WZI_RemoveExplorerContextMenu" Value="$ps modify $quiet -RemoveExplorerContextMenu" />
    <CustomAction Id="SetWZI_RemoveCmdShim" Property="WZI_RemoveCmdShim" Value="$ps modify $quiet -RemoveCommandShim" />
    <CustomAction Id="SetWZI_WriteInstallState" Property="WZI_WriteInstallState" Value="$ps phase $quiet -PhaseName write-state" />
    <CustomAction Id="SetWZI_CleanCore" Property="WZI_CleanCore" Value="$ps clean $quiet" />
    <CustomAction Id="WZI_RestoreCore" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_PrepareOptLayout" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_DownloadMsys2" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_ExtractMsys2" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_ConfigureMsys2Runtime" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_FirstRunMsys2" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_UpdateMsys2Core" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_UpdateMsys2Packages" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_InstallZsh" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_CleanPackageCache" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_ConfigureZsh" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_CreateShortcut" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_WriteInstallState" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RepairCore" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddCmdShim" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveCmdShim" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddWindowsTerminal" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveWindowsTerminal" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddExplorerContextMenu" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveExplorerContextMenu" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddShAssociation" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveShAssociation" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddEnvMsys" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveEnvMsys" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddEnvMingw32" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveEnvMingw32" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddEnvMingw64" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveEnvMingw64" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddEnvClang64" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveEnvClang64" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddEnvClangArm64" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveEnvClangArm64" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddCommonGit" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveCommonGit" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_AddCommonOpenSsh" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_RemoveCommonOpenSsh" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />
    <CustomAction Id="WZI_CleanCore" BinaryKey="WixCA" DllEntry="CAQuietExec64" Execute="deferred" Return="check" Impersonate="no" />

    <InstallExecuteSequence>
      <Custom Action="SetWZI_RestoreCore" Before="WZI_RestoreCore">WZI_RESTORE="1" AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="SetWZI_PrepareOptLayout" Before="WZI_PrepareOptLayout">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_DownloadMsys2" Before="WZI_DownloadMsys2">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_ExtractMsys2" Before="WZI_ExtractMsys2">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_ConfigureMsys2Runtime" Before="WZI_ConfigureMsys2Runtime">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_FirstRunMsys2" Before="WZI_FirstRunMsys2">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_UpdateMsys2Core" Before="WZI_UpdateMsys2Core">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_UpdateMsys2Packages" Before="WZI_UpdateMsys2Packages">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_InstallZsh" Before="WZI_InstallZsh">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_RepairCore" Before="WZI_RepairCore">((Installed AND REINSTALL) OR WIX_UPGRADE_DETECTED OR WZI_ADOPT_EXISTING="1") AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddCommonGit" Before="WZI_AddCommonGit">&amp;CommonGitFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddCommonOpenSsh" Before="WZI_AddCommonOpenSsh">&amp;CommonOpenSshFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveCommonGit" Before="WZI_RemoveCommonGit">Installed AND &amp;CommonGitFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveCommonOpenSsh" Before="WZI_RemoveCommonOpenSsh">Installed AND &amp;CommonOpenSshFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_CleanPackageCache" Before="WZI_CleanPackageCache">(NOT Installed OR WZI_RESTORE="1" OR &amp;CommonGitFeature=3 OR &amp;CommonOpenSshFeature=3) AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_ConfigureZsh" Before="WZI_ConfigureZsh">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_CreateShortcut" Before="WZI_CreateShortcut">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="SetWZI_AddEnvMsys" Before="WZI_AddEnvMsys">&amp;EnvMsysFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddEnvMingw32" Before="WZI_AddEnvMingw32">&amp;EnvMingw32Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddEnvMingw64" Before="WZI_AddEnvMingw64">&amp;EnvMingw64Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddEnvClang64" Before="WZI_AddEnvClang64">&amp;EnvClang64Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddEnvClangArm64" Before="WZI_AddEnvClangArm64">&amp;EnvClangArm64Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveEnvMsys" Before="WZI_RemoveEnvMsys">Installed AND &amp;EnvMsysFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveEnvMingw32" Before="WZI_RemoveEnvMingw32">Installed AND &amp;EnvMingw32Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveEnvMingw64" Before="WZI_RemoveEnvMingw64">Installed AND &amp;EnvMingw64Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveEnvClang64" Before="WZI_RemoveEnvClang64">Installed AND &amp;EnvClang64Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveEnvClangArm64" Before="WZI_RemoveEnvClangArm64">Installed AND &amp;EnvClangArm64Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddCmdShim" Before="WZI_AddCmdShim">&amp;CmdShimFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddExplorerContextMenu" Before="WZI_AddExplorerContextMenu">&amp;ExplorerContextMenuFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddShAssociation" Before="WZI_AddShAssociation">&amp;ShAssociationFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_AddWindowsTerminal" Before="WZI_AddWindowsTerminal">&amp;WindowsTerminalFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveWindowsTerminal" Before="WZI_RemoveWindowsTerminal">Installed AND &amp;WindowsTerminalFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveShAssociation" Before="WZI_RemoveShAssociation">Installed AND &amp;ShAssociationFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveExplorerContextMenu" Before="WZI_RemoveExplorerContextMenu">Installed AND &amp;ExplorerContextMenuFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_RemoveCmdShim" Before="WZI_RemoveCmdShim">Installed AND &amp;CmdShimFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="SetWZI_WriteInstallState" Before="WZI_WriteInstallState">$writeInstallStateCondition</Custom>
      <Custom Action="SetWZI_CleanCore" Before="WZI_CleanCore">REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE AND NOT WZI_SKIP_CLEAN="1"</Custom>
<Custom Action="WZI_RestoreCore" After="InstallFiles">WZI_RESTORE="1" AND NOT REMOVE~="ALL"</Custom>
      <Custom Action="WZI_PrepareOptLayout" After="WZI_RestoreCore">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_DownloadMsys2" After="WZI_PrepareOptLayout">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_ExtractMsys2" After="WZI_DownloadMsys2">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_ConfigureMsys2Runtime" After="WZI_ExtractMsys2">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_FirstRunMsys2" After="WZI_ConfigureMsys2Runtime">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_UpdateMsys2Core" After="WZI_FirstRunMsys2">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_UpdateMsys2Packages" After="WZI_UpdateMsys2Core">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_InstallZsh" After="WZI_UpdateMsys2Packages">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_RepairCore" After="WZI_InstallZsh">((Installed AND REINSTALL) OR WIX_UPGRADE_DETECTED OR WZI_ADOPT_EXISTING="1") AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddCommonGit" After="WZI_RepairCore">&amp;CommonGitFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddCommonOpenSsh" After="WZI_AddCommonGit">&amp;CommonOpenSshFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveCommonGit" After="WZI_AddCommonOpenSsh">Installed AND &amp;CommonGitFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveCommonOpenSsh" After="WZI_RemoveCommonGit">Installed AND &amp;CommonOpenSshFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_CleanPackageCache" After="WZI_RemoveCommonOpenSsh">(NOT Installed OR WZI_RESTORE="1" OR &amp;CommonGitFeature=3 OR &amp;CommonOpenSshFeature=3) AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_ConfigureZsh" After="WZI_CleanPackageCache">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_CreateShortcut" After="WZI_ConfigureZsh">((NOT Installed AND NOT WIX_UPGRADE_DETECTED) OR WZI_RESTORE="1") AND NOT REMOVE~="ALL" AND NOT WZI_ADOPT_EXISTING="1"</Custom>
      <Custom Action="WZI_AddEnvMsys" After="WZI_CreateShortcut">&amp;EnvMsysFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddEnvMingw32" After="WZI_AddEnvMsys">&amp;EnvMingw32Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddEnvMingw64" After="WZI_AddEnvMingw32">&amp;EnvMingw64Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddEnvClang64" After="WZI_AddEnvMingw64">&amp;EnvClang64Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddEnvClangArm64" After="WZI_AddEnvClang64">&amp;EnvClangArm64Feature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveEnvMsys" After="WZI_AddEnvClangArm64">Installed AND &amp;EnvMsysFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveEnvMingw32" After="WZI_RemoveEnvMsys">Installed AND &amp;EnvMingw32Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveEnvMingw64" After="WZI_RemoveEnvMingw32">Installed AND &amp;EnvMingw64Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveEnvClang64" After="WZI_RemoveEnvMingw64">Installed AND &amp;EnvClang64Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveEnvClangArm64" After="WZI_RemoveEnvClang64">Installed AND &amp;EnvClangArm64Feature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddCmdShim" After="WZI_RemoveEnvClangArm64">&amp;CmdShimFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddExplorerContextMenu" After="WZI_AddCmdShim">&amp;ExplorerContextMenuFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddShAssociation" After="WZI_AddExplorerContextMenu">&amp;ShAssociationFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_AddWindowsTerminal" After="WZI_AddShAssociation">&amp;WindowsTerminalFeature=3 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveWindowsTerminal" After="WZI_AddWindowsTerminal">Installed AND &amp;WindowsTerminalFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveShAssociation" After="WZI_RemoveWindowsTerminal">Installed AND &amp;ShAssociationFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveExplorerContextMenu" After="WZI_RemoveShAssociation">Installed AND &amp;ExplorerContextMenuFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_RemoveCmdShim" After="WZI_RemoveExplorerContextMenu">Installed AND &amp;CmdShimFeature=2 AND NOT REMOVE~="ALL" AND NOT WZI_RESTORE="1"</Custom>
      <Custom Action="WZI_WriteInstallState" After="WZI_RemoveCmdShim">$writeInstallStateCondition</Custom>
      <Custom Action="WZI_CleanCore" Before="RemoveFiles">REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE AND NOT WZI_SKIP_CLEAN="1"</Custom>
    </InstallExecuteSequence>
  </Product>
</Wix>
"@

    $wxsPath = Join-Path $BuildDirectory 'WindowsZshInstaller.wxs'
    [System.IO.File]::WriteAllText($wxsPath, $wxs, [System.Text.UTF8Encoding]::new($false))
    return [pscustomobject]@{
        WxsPath = $wxsPath
        WxlPath = $wxlPath
        Culture = $CultureName.ToLowerInvariant()
    }
}

function Invoke-MsiDatabaseStatement {
    param(
        [object]$Database,
        [string]$Sql
    )

    $view = $Database.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $Database, @($Sql))
    try {
        $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null) | Out-Null
    } finally {
        $view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) | Out-Null
    }
}

function Disable-StockWixFeatureTreeInstallNavigation {
    param([string]$MsiPath)

    $installer = New-Object -ComObject WindowsInstaller.Installer
    $database = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($MsiPath, 1))

    try {
        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'LicenseAgreementDlg' AND Control_ = 'Next' AND Event = 'NewDialog' AND Argument = 'CustomizeDlg'"

        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'CustomizeDlg' AND Control_ = 'Back' AND Event = 'NewDialog' AND Argument = 'LicenseAgreementDlg'"

        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'CustomizeDlg' AND Control_ = 'Back' AND Event = 'NewDialog' AND Argument = 'MaintenanceTypeDlg'"

        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'CustomizeDlg' AND Control_ = 'Next' AND Event = 'NewDialog' AND Argument = 'VerifyReadyDlg' AND Condition = '1'"

        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'MaintenanceWelcomeDlg' AND Control_ = 'Next' AND Event = 'NewDialog' AND Argument = 'MaintenanceTypeDlg'"

        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'VerifyReadyDlg' AND Control_ = 'Back' AND Event = 'NewDialog' AND Argument = 'MaintenanceTypeDlg'"

        Invoke-MsiDatabaseStatement -Database $database -Sql "UPDATE Control SET Text = '[WZI_VERIFY_ACTION_BUTTON] ' WHERE Dialog_ = 'VerifyReadyDlg' AND Control = 'Remove'"
        Invoke-MsiDatabaseStatement -Database $database -Sql "UPDATE Control SET Text = '[WZI_VERIFY_ACTION_BUTTON] ' WHERE Dialog_ = 'VerifyReadyDlg' AND Control = 'RemoveNoShield'"
        Invoke-MsiDatabaseStatement -Database $database -Sql "UPDATE Control SET Attributes = 0 WHERE Dialog_ = 'VerifyReadyDlg' AND Control = 'Repair'"

        foreach ($control in @('Remove', 'RemoveNoShield', 'Repair')) {
            foreach ($action in @('Show', 'Enable', 'Default')) {
                Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlCondition WHERE Dialog_ = 'VerifyReadyDlg' AND Control_ = '$control' AND Action = '$action'"
            }
        }

        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'Remove', 'Show', '(WixUI_InstallMode = `"Remove`" OR WixUI_InstallMode = `"Repair`") AND ALLUSERS')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'Remove', 'Enable', 'WixUI_InstallMode = `"Remove`" OR WixUI_InstallMode = `"Repair`"')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'Remove', 'Default', 'WixUI_InstallMode = `"Repair`"')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'Show', 'WixUI_InstallMode = `"Remove`" AND NOT ALLUSERS')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'Enable', 'WixUI_InstallMode = `"Remove`"')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'Repair', 'Show', 'WixUI_InstallMode = `"Repair`" AND NOT ALLUSERS')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'Repair', 'Enable', 'WixUI_InstallMode = `"Repair`"')"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlCondition (Dialog_, Control_, Action, Condition) VALUES ('VerifyReadyDlg', 'Repair', 'Default', 'WixUI_InstallMode = `"Repair`" AND NOT ALLUSERS')"

        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'VerifyReadyDlg' AND Control_ = 'Remove'"
        Invoke-MsiDatabaseStatement -Database $database -Sql "DELETE FROM ControlEvent WHERE Dialog_ = 'VerifyReadyDlg' AND Control_ = 'RemoveNoShield'"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'Remove', 'All', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace <> 1', 1)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'EndDialog', 'Return', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace <> 1', 2)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'SpawnDialog', 'OutOfRbDiskDlg', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND (PROMPTROLLBACKCOST=`"P`" OR NOT PROMPTROLLBACKCOST)', 3)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'EndDialog', 'Return', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND PROMPTROLLBACKCOST=`"D`"', 4)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'EnableRollback', 'False', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND PROMPTROLLBACKCOST=`"D`"', 5)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'SpawnDialog', 'OutOfDiskDlg', 'WixUI_InstallMode = `"Remove`" AND ((OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 1) OR (OutOfDiskSpace = 1 AND PROMPTROLLBACKCOST=`"F`"))', 6)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'ReinstallMode', 'ecmus', 'WixUI_InstallMode = `"Repair`" AND OutOfDiskSpace <> 1', 11)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'Reinstall', 'All', 'WixUI_InstallMode = `"Repair`" AND OutOfDiskSpace <> 1', 12)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'EndDialog', 'Return', 'WixUI_InstallMode = `"Repair`" AND OutOfDiskSpace <> 1', 13)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'SpawnDialog', 'OutOfRbDiskDlg', 'WixUI_InstallMode = `"Repair`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND (PROMPTROLLBACKCOST=`"P`" OR NOT PROMPTROLLBACKCOST)', 14)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'EndDialog', 'Return', 'WixUI_InstallMode = `"Repair`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND PROMPTROLLBACKCOST=`"D`"', 15)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'EnableRollback', 'False', 'WixUI_InstallMode = `"Repair`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND PROMPTROLLBACKCOST=`"D`"', 16)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'Remove', 'SpawnDialog', 'OutOfDiskDlg', 'WixUI_InstallMode = `"Repair`" AND ((OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 1) OR (OutOfDiskSpace = 1 AND PROMPTROLLBACKCOST=`"F`"))', 17)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'Remove', 'All', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace <> 1', 1)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'EndDialog', 'Return', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace <> 1', 2)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'SpawnDialog', 'OutOfRbDiskDlg', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND (PROMPTROLLBACKCOST=`"P`" OR NOT PROMPTROLLBACKCOST)', 3)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'EndDialog', 'Return', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND PROMPTROLLBACKCOST=`"D`"', 4)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'EnableRollback', 'False', 'WixUI_InstallMode = `"Remove`" AND OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 0 AND PROMPTROLLBACKCOST=`"D`"', 5)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "INSERT INTO ControlEvent (Dialog_, Control_, Event, Argument, Condition, Ordering) VALUES ('VerifyReadyDlg', 'RemoveNoShield', 'SpawnDialog', 'OutOfDiskDlg', 'WixUI_InstallMode = `"Remove`" AND ((OutOfDiskSpace = 1 AND OutOfNoRbDiskSpace = 1) OR (OutOfDiskSpace = 1 AND PROMPTROLLBACKCOST=`"F`"))', 6)"
        Invoke-MsiDatabaseStatement -Database $database -Sql "UPDATE Control SET X = 180, Width = 56 WHERE Dialog_ = 'VerifyReadyDlg' AND Control = 'Back'"

        foreach ($control in @('Install', 'InstallNoShield', 'Change', 'ChangeNoShield', 'Repair', 'Remove', 'RemoveNoShield', 'Update', 'UpdateNoShield')) {
            Invoke-MsiDatabaseStatement -Database $database -Sql "UPDATE Control SET X = 236, Width = 56 WHERE Dialog_ = 'VerifyReadyDlg' AND Control = '$control'"
        }

        $database.GetType().InvokeMember('Commit', 'InvokeMethod', $null, $database, $null) | Out-Null
    } finally {
        [Runtime.InteropServices.Marshal]::FinalReleaseComObject($database) | Out-Null
        [Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer) | Out-Null
    }
}

$version = Get-InstallerVersion
if ($VersionOverride) {
    if ($VersionOverride -notmatch '^\d+\.\d+\.\d+$') {
        throw "MSI VersionOverride must be a three-part Windows Installer version, for example 0.1.9: $VersionOverride"
    }
    $version = $VersionOverride
}
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$buildDirectory = Join-Path $OutputDirectory 'msi-build'
New-Item -ItemType Directory -Force -Path $buildDirectory | Out-Null

$wixRoot = Get-WixToolsetPath
$candle = Join-Path $wixRoot 'candle.exe'
$light = Join-Path $wixRoot 'light.exe'
$uiExtension = Join-Path $wixRoot 'WixUIExtension.dll'
$utilExtension = Join-Path $wixRoot 'WixUtilExtension.dll'

if (-not (Test-Path -LiteralPath $uiExtension)) {
    throw "Missing WiX UI extension: $uiExtension"
}
if (-not (Test-Path -LiteralPath $utilExtension)) {
    throw "Missing WiX Util extension: $utilExtension"
}

$msiSource = New-MsiSource -Version $version -BuildDirectory $buildDirectory -CultureName $Culture
$wxsPath = $msiSource.WxsPath
$wixObj = Join-Path $buildDirectory 'WindowsZshInstaller.wixobj'
$msiPath = Join-Path $OutputDirectory "WindowsZshInstaller-$version.msi"

if (Test-Path -LiteralPath $wixObj) {
    Remove-Item -LiteralPath $wixObj -Force
}
if (Test-Path -LiteralPath $msiPath) {
    Remove-Item -LiteralPath $msiPath -Force
}

& $candle -nologo -arch x64 -ext $uiExtension -ext $utilExtension -out $wixObj $wxsPath
if ($LASTEXITCODE -ne 0) {
    throw "candle.exe failed with exit code $LASTEXITCODE."
}

$lightArguments = @('-nologo')
if (-not $RunIceValidation) {
    $lightArguments += '-sval'
}
$lightArguments += @('-ext', $uiExtension, '-ext', $utilExtension, "-cultures:$($msiSource.Culture)", '-loc', $msiSource.WxlPath, '-out', $msiPath, $wixObj)

& $light @lightArguments
if ($LASTEXITCODE -ne 0) {
    throw "light.exe failed with exit code $LASTEXITCODE."
}

Disable-StockWixFeatureTreeInstallNavigation -MsiPath $msiPath

Write-Host $msiPath
