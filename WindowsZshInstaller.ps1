param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('install', 'clean', 'restore', 'repair', 'modify', 'status', 'phase')]
    [string]$Action,

    [ValidateSet(
        'prepare-opt',
        'download-msys2',
        'extract-msys2',
        'configure-msys2-runtime',
        'first-run-msys2',
        'update-msys2-core',
        'update-msys2-packages',
        'install-zsh',
        'clean-package-cache',
        'configure-zsh',
        'create-shortcut',
        'write-state'
    )]
    [string]$PhaseName,

    [string]$LogPath,
    [string]$ProgressPath,

    [switch]$Quiet,
    [switch]$NoElevate,
    [switch]$MsiManaged,
    [switch]$PauseOnExit,
    [switch]$AddCommandShim,
    [switch]$RemoveCommandShim,
    [switch]$AddWindowsTerminalProfile,
    [switch]$RemoveWindowsTerminalProfile,
    [switch]$AddExplorerContextMenu,
    [switch]$RemoveExplorerContextMenu,
    [switch]$AddShAssociation,
    [switch]$RemoveShAssociation,
    [string[]]$AddEnvironmentProfile = @(),
    [string[]]$RemoveEnvironmentProfile = @(),
    [string[]]$AddCommonTool = @(),
    [string[]]$RemoveCommonTool = @()
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$Script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
try {
    [Console]::InputEncoding = $Script:Utf8NoBom
    [Console]::OutputEncoding = $Script:Utf8NoBom
    $OutputEncoding = $Script:Utf8NoBom
} catch {
    # Some hosts do not allow changing console encodings.
}

$env:LANG = 'C.UTF-8'
$env:LC_ALL = 'C.UTF-8'

$Script:ScriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$Script:DefaultMuiStrings = @{
    ProductName = 'Windows Zsh Installer'
    ShortcutDefaultName = 'Zsh Prompt'
    ShortcutDefaultFileName = 'Zsh Prompt.lnk'
    ShortcutDefaultDescriptionFormat = 'MSYS2 {0} zsh prompt'
    ShortcutEnvironmentNameFormat = 'Zsh Prompt ({0})'
    ShortcutEnvironmentFileNameFormat = 'Zsh Prompt ({0}).lnk'
    ShortcutEnvironmentDescriptionFormat = 'MSYS2 {0} zsh prompt'
    WindowsTerminalDefaultProfileName = 'Zsh Prompt'
    WindowsTerminalEnvironmentProfileNameFormat = 'Zsh Prompt ({0})'
    ShellExplorerOpenHereVerb = 'Open Zsh Prompt here'
    ShellShRunWithZshVerb = 'Run with Zsh'
}

function Import-MuiStringTable {
    param([string]$CultureName)

    $strings = @{}
    foreach ($key in $Script:DefaultMuiStrings.Keys) {
        $strings[$key] = $Script:DefaultMuiStrings[$key]
    }

    $resourceRoot = Join-Path $Script:ScriptRoot 'resources'
    $candidateCultures = [System.Collections.ArrayList]::new()
    if ($CultureName) {
        [void]$candidateCultures.Add($CultureName)
        try {
            $culture = [System.Globalization.CultureInfo]::GetCultureInfo($CultureName)
            if ($culture.Parent -and $culture.Parent.Name) {
                [void]$candidateCultures.Add($culture.Parent.Name)
            }
        } catch {
        }
    }
    [void]$candidateCultures.Add('en-US')

    foreach ($culture in @($candidateCultures | Select-Object -Unique)) {
        $path = Join-Path (Join-Path $resourceRoot $culture) 'strings.psd1'
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }

        $loaded = Import-PowerShellDataFile -LiteralPath $path
        foreach ($key in $loaded.Keys) {
            if ($null -ne $loaded[$key]) {
                $strings[$key] = [string]$loaded[$key]
            }
        }
    }

    return $strings
}

function Get-MuiString {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($Script:MuiStrings.ContainsKey($Name)) {
        return $Script:MuiStrings[$Name]
    }
    if ($Script:DefaultMuiStrings.ContainsKey($Name)) {
        return $Script:DefaultMuiStrings[$Name]
    }
    throw "Missing MUI string resource: $Name"
}

function Format-MuiString {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [object[]]$Arguments = @()
    )

    return [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, (Get-MuiString -Name $Name), $Arguments)
}

$Script:MuiStrings = Import-MuiStringTable -CultureName ([System.Globalization.CultureInfo]::CurrentUICulture.Name)
$Script:ProductName = Get-MuiString -Name 'ProductName'
$Script:InstallerVersion = '0.1.36'
$Script:Msys2Release = '2026-03-22'
$Script:Msys2ReleaseStamp = $Script:Msys2Release -replace '-', ''
$Script:Msys2ReleaseBaseUrl = "https://github.com/msys2/msys2-installer/releases/download/$Script:Msys2Release"

$Script:AssetsDir = Join-Path $Script:ScriptRoot 'assets'
$Script:DownloadDir = Join-Path ([System.IO.Path]::GetTempPath()) 'WindowsZshInstaller'
$Script:ProgramDataRoot = [Environment]::GetFolderPath('CommonApplicationData')
if (-not $Script:ProgramDataRoot) {
    $Script:ProgramDataRoot = $env:ProgramData
}
$Script:ProductDataRoot = Join-Path $Script:ProgramDataRoot 'WindowsZshInstaller'
$Script:LogsDir = Join-Path $Script:ProductDataRoot 'logs'
$Script:ShimRoot = Join-Path $Script:ProductDataRoot 'bin'
$Script:Msys2ExtractParent = Join-Path $Script:ProductDataRoot 'extract'
$Script:ZshShimPath = Join-Path $Script:ShimRoot 'zsh.cmd'
$Script:InstallStatePath = Join-Path $Script:ProductDataRoot 'install-state.json'
$Script:MsiSessionStatePath = Join-Path $Script:ProductDataRoot 'msi-session-state.json'
$Script:WindowsTerminalFragmentRoot = Join-Path $Script:ProgramDataRoot 'Microsoft\Windows Terminal\Fragments\WindowsZshInstaller'
$Script:WindowsTerminalFragmentPath = Join-Path $Script:WindowsTerminalFragmentRoot 'zsh-prompt.json'
$Script:WindowsTerminalFragmentIconPath = Join-Path $Script:WindowsTerminalFragmentRoot 'msys2.ico'
$Script:WindowsTerminalFragmentNamespaceGuid = [Guid]'{f65ddb7e-706b-4499-8a50-40313caf510a}'
$Script:WindowsTerminalProfileName = Get-MuiString -Name 'WindowsTerminalDefaultProfileName'
$Script:MachineEnvironmentKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
$Script:MsiUninstallRegistryRoots = @(
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)
$Script:CommonToolFeatureOrder = @('git', 'openssh')
$Script:CommonToolFeatures = [ordered]@{
    git = [pscustomobject]@{
        DisplayName = 'Git'
        Packages = @('git')
        Commands = @('git')
    }
    openssh = [pscustomobject]@{
        DisplayName = 'OpenSSH'
        Packages = @('openssh')
        Commands = @('ssh', 'ssh-keygen', 'scp', 'sftp')
    }
}
$Script:CommonToolSelectionOverrides = @{}

function Initialize-KnownFolderApi {
    if ('KnownFolderNative' -as [type]) {
        return
    }

    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class KnownFolderNative {
    [DllImport("shell32.dll")]
    public static extern int SHGetKnownFolderPath(
        [MarshalAs(UnmanagedType.LPStruct)] Guid rfid,
        uint dwFlags,
        IntPtr hToken,
        out IntPtr ppszPath);

    [DllImport("ole32.dll")]
    public static extern void CoTaskMemFree(IntPtr pv);
}
"@
}

function Get-KnownFolderPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Guid
    )

    Initialize-KnownFolderApi
    $pathPtr = [IntPtr]::Zero
    $hr = [KnownFolderNative]::SHGetKnownFolderPath([Guid]$Guid, 0, [IntPtr]::Zero, [ref]$pathPtr)
    if ($hr -ne 0) {
        return $null
    }

    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringUni($pathPtr)
    } finally {
        if ($pathPtr -ne [IntPtr]::Zero) {
            [KnownFolderNative]::CoTaskMemFree($pathPtr)
        }
    }
}

function Get-ProgramFilesFolders {
    $folderIds = @{
        ProgramFiles = '905e63b6-c1bf-494e-b29c-65b732d3d21a'
        ProgramFilesX64 = '6D809377-6AF0-444B-8957-A3773F02200E'
        ProgramFilesX86 = '7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E'
    }

    $native = Get-KnownFolderPath $folderIds.ProgramFiles
    if (-not $native) {
        $native = [Environment]::GetFolderPath('ProgramFiles')
    }
    if (-not $native) {
        $native = $env:ProgramFiles
    }

    $x64 = Get-KnownFolderPath $folderIds.ProgramFilesX64
    if (-not $x64) {
        $x64 = $env:ProgramW6432
    }
    if (-not $x64) {
        $x64 = $native
    }

    $x86 = Get-KnownFolderPath $folderIds.ProgramFilesX86
    if (-not $x86) {
        $x86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    }
    if (-not $x86) {
        $x86 = $native
    }

    return [ordered]@{
        Native = $native
        X64 = $x64
        X86 = $x86
    }
}

function Get-OSArchitectureName {
    try {
        return [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    } catch {
        if (-not [Environment]::Is64BitOperatingSystem) {
            return 'X86'
        }

        $arch = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE')
        if ($arch -eq 'ARM64') {
            return 'Arm64'
        }
        return 'X64'
    }
}

function New-OptLinkSpec {
    param(
        [string]$Name,
        [string]$Target
    )

    return [pscustomobject]@{
        Name = $Name
        Path = Join-Path $Script:OptRoot $Name
        Target = $Target
    }
}

function Get-InstallStrategy {
    param(
        [System.Collections.IDictionary]$ProgramFilesFolders,
        [string]$OSArchitecture
    )

    switch ($OSArchitecture) {
        'X64' {
            return [pscustomobject]@{
                OSArchitecture = $OSArchitecture
                Msys2PayloadPrefix = 'msys2-base-x86_64'
                Msys2PayloadSuffix = '.sfx.exe'
                Msys2ExtractedDirectoryName = 'msys64'
                Msys2Environment = 'ucrt64'
                Msys2LinkName = 'x86_64'
                Msys2IconCandidates = @('ucrt64.ico', 'msys2.ico')
                OptLinks = @(
                    New-OptLinkSpec -Name 'x86_64' -Target $ProgramFilesFolders.X64
                    New-OptLinkSpec -Name 'i386' -Target $ProgramFilesFolders.X86
                )
            }
        }
        'Arm64' {
            return [pscustomobject]@{
                OSArchitecture = $OSArchitecture
                Msys2PayloadPrefix = 'msys2-base-x86_64'
                Msys2PayloadSuffix = '.sfx.exe'
                Msys2ExtractedDirectoryName = 'msys64'
                Msys2Environment = 'clangarm64'
                Msys2LinkName = 'aarch64'
                Msys2IconCandidates = @('clangarm64.ico', 'msys2.ico')
                OptLinks = @(
                    New-OptLinkSpec -Name 'aarch64' -Target $ProgramFilesFolders.Native
                    New-OptLinkSpec -Name 'x86_64' -Target $ProgramFilesFolders.X64
                    New-OptLinkSpec -Name 'i386' -Target $ProgramFilesFolders.X86
                )
            }
        }
        default {
            throw "Unsupported Windows architecture: $OSArchitecture. This installer supports AMD64/X64 and ARM64 Windows only."
        }
    }
}

$Script:OptRoot = 'C:\opt'
$Script:ProgramFilesFolders = Get-ProgramFilesFolders
$Script:OSArchitecture = Get-OSArchitectureName
$Script:InstallStrategy = Get-InstallStrategy -ProgramFilesFolders $Script:ProgramFilesFolders -OSArchitecture $Script:OSArchitecture
$Script:Msys2PayloadFile = "$($Script:InstallStrategy.Msys2PayloadPrefix)-$Script:Msys2ReleaseStamp$($Script:InstallStrategy.Msys2PayloadSuffix)"
$Script:Msys2PayloadShaFile = "$($Script:Msys2PayloadFile).sha256"
$Script:Msys2Environment = $Script:InstallStrategy.Msys2Environment
$Script:OptLinks = @($Script:InstallStrategy.OptLinks)
$Script:Msys2Root = Join-Path $Script:ProgramFilesFolders.Native 'MSYS2'
$Script:Msys2OptRoot = Join-Path (Join-Path $Script:OptRoot $Script:InstallStrategy.Msys2LinkName) 'MSYS2'
$Script:Msys2InternalShimRoot = Join-Path $Script:Msys2Root 'usr\local\lib\windows-zsh-installer\shims'
$Script:Msys2InternalShimProfilePath = Join-Path $Script:Msys2Root 'etc\profile.d\windows-zsh-installer-shims.sh'
$Script:ShortcutName = Get-MuiString -Name 'ShortcutDefaultFileName'
$Script:CommonPrograms = [Environment]::GetFolderPath('CommonPrograms')
$Script:ShortcutPath = Join-Path $Script:CommonPrograms $Script:ShortcutName
$Script:RegistryClassesRoot = 'HKLM:\Software\Classes'
$Script:ExplorerContextMenuKeyName = 'WindowsZshInstaller.OpenZshPromptHere'
$Script:ShAssociationKeyName = 'WindowsZshInstaller.RunWithZsh'
$Script:RunShWithZshPath = Join-Path $Script:ShimRoot 'run-sh-with-zsh.cmd'
$Script:EnvironmentProfileFeatureOrder = @('msys', 'mingw32', 'mingw64', 'clang64', 'clangarm64')
$Script:EnvironmentProfileFeatures = [ordered]@{
    msys = [pscustomobject]@{
        DisplayName = 'MSYS'
        ShellArg = 'msys'
        ShortcutName = Format-MuiString -Name 'ShortcutEnvironmentFileNameFormat' -Arguments 'MSYS'
        ProfileName = Format-MuiString -Name 'WindowsTerminalEnvironmentProfileNameFormat' -Arguments 'MSYS'
        IconCandidates = @('msys2.ico')
    }
    mingw32 = [pscustomobject]@{
        DisplayName = 'MINGW32'
        ShellArg = 'mingw32'
        ShortcutName = Format-MuiString -Name 'ShortcutEnvironmentFileNameFormat' -Arguments 'MINGW32'
        ProfileName = Format-MuiString -Name 'WindowsTerminalEnvironmentProfileNameFormat' -Arguments 'MINGW32'
        IconCandidates = @('mingw32.ico', 'msys2.ico')
    }
    mingw64 = [pscustomobject]@{
        DisplayName = 'MINGW64'
        ShellArg = 'mingw64'
        ShortcutName = Format-MuiString -Name 'ShortcutEnvironmentFileNameFormat' -Arguments 'MINGW64'
        ProfileName = Format-MuiString -Name 'WindowsTerminalEnvironmentProfileNameFormat' -Arguments 'MINGW64'
        IconCandidates = @('mingw64.ico', 'msys2.ico')
    }
    clang64 = [pscustomobject]@{
        DisplayName = 'CLANG64'
        ShellArg = 'clang64'
        ShortcutName = Format-MuiString -Name 'ShortcutEnvironmentFileNameFormat' -Arguments 'CLANG64'
        ProfileName = Format-MuiString -Name 'WindowsTerminalEnvironmentProfileNameFormat' -Arguments 'CLANG64'
        IconCandidates = @('clang64.ico', 'msys2.ico')
    }
    clangarm64 = [pscustomobject]@{
        DisplayName = 'CLANGARM64'
        ShellArg = 'clangarm64'
        ShortcutName = Format-MuiString -Name 'ShortcutEnvironmentFileNameFormat' -Arguments 'CLANGARM64'
        ProfileName = Format-MuiString -Name 'WindowsTerminalEnvironmentProfileNameFormat' -Arguments 'CLANGARM64'
        IconCandidates = @('clangarm64.ico', 'msys2.ico')
    }
}
$Script:EnvironmentProfileSelectionOverrides = @{}

function Get-WritableLogDirectory {
    $candidateDirs = @(
        $Script:LogsDir,
        (Join-Path (Join-Path ([System.IO.Path]::GetTempPath()) 'WindowsZshInstaller') 'logs')
    )

    foreach ($dir in $candidateDirs) {
        try {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $probe = Join-Path $dir ('.write-test-{0}.tmp' -f ([Guid]::NewGuid().ToString('N')))
            [System.IO.File]::WriteAllText($probe, 'ok', $Script:Utf8NoBom)
            Remove-Item -LiteralPath $probe -Force
            return $dir
        } catch {
        }
    }

    throw 'Could not find a writable log directory.'
}

function New-DefaultLogFilePath {
    param([string]$FileName)

    return Join-Path (Get-WritableLogDirectory) $FileName
}

if (-not $LogPath) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $LogPath = New-DefaultLogFilePath "$Action-$stamp.log"
}

if (-not $ProgressPath) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $ProgressPath = New-DefaultLogFilePath "$Action-$stamp.jsonl"
}

$Script:LogPath = $LogPath
$Script:ProgressPath = $ProgressPath

function Write-InstallerEvent {
    param(
        [ValidateSet('start', 'progress', 'log', 'warning', 'error', 'complete')]
        [string]$Type,

        [string]$Phase,
        [int]$Percent,
        [string]$Message
    )

    $time = [DateTimeOffset]::Now.ToString('o')
    $line = "[{0}] [{1}] [{2}] {3}" -f $time, $Type, $Phase, $Message
    Add-Content -LiteralPath $Script:LogPath -Value $line -Encoding UTF8

    $event = [ordered]@{
        time = $time
        type = $Type
        phase = $Phase
        percent = $Percent
        message = $Message
    }
    Add-Content -LiteralPath $Script:ProgressPath -Value (($event | ConvertTo-Json -Compress)) -Encoding UTF8

    if (-not $Quiet) {
        if ($Percent -ge 0) {
            Write-Host ("[{0,3}%] {1}" -f $Percent, $Message)
        } else {
            Write-Host $Message
        }
    }
}

function Stop-WithMessage {
    param([string]$Message)
    Write-InstallerEvent -Type error -Phase 'error' -Percent -1 -Message $Message
    throw $Message
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Quote-Argument {
    param([string]$Value)
    return '"' + ($Value -replace '"', '\"') + '"'
}

function Restart-ElevatedIfNeeded {
    if ((Test-Admin) -or $NoElevate) {
        return
    }

    Write-InstallerEvent -Type log -Phase 'elevation' -Percent 1 -Message 'Requesting administrator approval.'

    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $args = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', (Quote-Argument $PSCommandPath),
        $Action,
        '-LogPath', (Quote-Argument $Script:LogPath),
        '-ProgressPath', (Quote-Argument $Script:ProgressPath)
    )
    if ($Quiet) { $args += '-Quiet' }
    if ($PauseOnExit) { $args += '-PauseOnExit' }
    if ($MsiManaged) { $args += '-MsiManaged' }
    if ($PhaseName) {
        $args += '-PhaseName'
        $args += $PhaseName
    }
    if ($AddCommandShim) { $args += '-AddCommandShim' }
    if ($RemoveCommandShim) { $args += '-RemoveCommandShim' }
    if ($AddWindowsTerminalProfile) { $args += '-AddWindowsTerminalProfile' }
    if ($RemoveWindowsTerminalProfile) { $args += '-RemoveWindowsTerminalProfile' }
    if ($AddExplorerContextMenu) { $args += '-AddExplorerContextMenu' }
    if ($RemoveExplorerContextMenu) { $args += '-RemoveExplorerContextMenu' }
    if ($AddShAssociation) { $args += '-AddShAssociation' }
    if ($RemoveShAssociation) { $args += '-RemoveShAssociation' }
    foreach ($profile in $AddEnvironmentProfile) {
        $args += '-AddEnvironmentProfile'
        $args += $profile
    }
    foreach ($profile in $RemoveEnvironmentProfile) {
        $args += '-RemoveEnvironmentProfile'
        $args += $profile
    }
    foreach ($tool in $AddCommonTool) {
        $args += '-AddCommonTool'
        $args += $tool
    }
    foreach ($tool in $RemoveCommonTool) {
        $args += '-RemoveCommonTool'
        $args += $tool
    }

    try {
        $process = Start-Process -FilePath $powershell -ArgumentList $args -Verb RunAs -Wait -PassThru
    } catch {
        Stop-WithMessage "Could not request administrator approval. Run this command from an elevated administrator shell, or start it from an interactive Explorer session. Last error: $($_.Exception.Message)"
    }
    exit $process.ExitCode
}

function Invoke-Step {
    param(
        [string]$Phase,
        [int]$Percent,
        [string]$Message,
        [scriptblock]$Block
    )

    Write-InstallerEvent -Type progress -Phase $Phase -Percent $Percent -Message $Message
    & $Block
}

function Normalize-PathText {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $null
    }
    return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\')
}

function Get-ReparseTarget {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        return $null
    }

    $targetProperty = $item.PSObject.Properties['Target']
    if ($targetProperty -and $targetProperty.Value) {
        $targetValue = $targetProperty.Value
        if ($targetValue -is [array]) {
            if ($targetValue.Count -eq 0) {
                return $null
            }
            return [string]$targetValue[0]
        }
        return [string]$targetValue
    }

    return $null
}

function Assert-JunctionTarget {
    param(
        [string]$Path,
        [string]$ExpectedTarget
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return $false
    }

    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        Stop-WithMessage "$Path already exists, but it is not a junction."
    }

    $target = Get-ReparseTarget $Path
    $normalizedTarget = Normalize-PathText $target
    $normalizedExpected = Normalize-PathText $ExpectedTarget

    if ($normalizedTarget -and $normalizedExpected -and $normalizedTarget -ne $normalizedExpected) {
        Stop-WithMessage "$Path points to $target, not $ExpectedTarget."
    }

    if (-not $normalizedTarget) {
        Stop-WithMessage "Could not read target for $Path."
    }

    return $true
}

function Ensure-Junction {
    param(
        [string]$Path,
        [string]$Target
    )

    if (Assert-JunctionTarget -Path $Path -ExpectedTarget $Target) {
        Write-InstallerEvent -Type log -Phase 'opt' -Percent -1 -Message "$Path already points to $Target."
        return
    }

    New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null
    Write-InstallerEvent -Type log -Phase 'opt' -Percent -1 -Message "Created junction $Path -> $Target."
}

function Ensure-OptLayout {
    if (-not (Test-Path -LiteralPath $Script:OptRoot)) {
        New-Item -ItemType Directory -Path $Script:OptRoot | Out-Null
    } else {
        $item = Get-Item -LiteralPath $Script:OptRoot -Force
        if (-not $item.PSIsContainer) {
            Stop-WithMessage "$Script:OptRoot exists, but it is not a directory."
        }
    }

    $optItem = Get-Item -LiteralPath $Script:OptRoot -Force
    $optItem.Attributes = $optItem.Attributes -bor [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System

    foreach ($link in $Script:OptLinks) {
        Ensure-Junction -Path $link.Path -Target $link.Target
    }
}

function Assert-SafeMsys2Root {
    $root = Normalize-PathText $Script:Msys2Root
    $expected = Normalize-PathText (Join-Path $Script:ProgramFilesFolders.Native 'MSYS2')
    if ($root -ne $expected) {
        Stop-WithMessage "Refusing to remove unexpected MSYS2 root: $Script:Msys2Root."
    }
}

function Assert-SafeMsys2ExtractedRoot {
    param([string]$Path)

    $root = Normalize-PathText $Path
    $expectedRoots = @(
        (Normalize-PathText (Join-Path $Script:Msys2ExtractParent $Script:InstallStrategy.Msys2ExtractedDirectoryName)),
        (Normalize-PathText (Join-Path $Script:ProgramFilesFolders.Native $Script:InstallStrategy.Msys2ExtractedDirectoryName))
    )
    if ($root -notin $expectedRoots) {
        Stop-WithMessage "Refusing to remove unexpected MSYS2 extracted root: $Path."
    }
}

function Initialize-RestartManagerApi {
    if ('WindowsZshInstallerRestartManagerNative' -as [type]) {
        return
    }

    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public enum WindowsZshInstallerRmAppType {
    Unknown = 0,
    MainWindow = 1,
    OtherWindow = 2,
    Service = 3,
    Explorer = 4,
    Console = 5,
    Critical = 1000
}

[StructLayout(LayoutKind.Sequential)]
public struct WindowsZshInstallerRmUniqueProcess {
    public int dwProcessId;
    public long ProcessStartTime;
}

[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct WindowsZshInstallerRmProcessInfo {
    public WindowsZshInstallerRmUniqueProcess Process;

    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
    public string strAppName;

    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
    public string strServiceShortName;

    public WindowsZshInstallerRmAppType ApplicationType;
    public uint AppStatus;
    public uint TSSessionId;

    [MarshalAs(UnmanagedType.Bool)]
    public bool bRestartable;
}

public static class WindowsZshInstallerRestartManagerNative {
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    public static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    public static extern int RmRegisterResources(
        uint dwSessionHandle,
        uint nFiles,
        string[] rgsFilenames,
        uint nApplications,
        WindowsZshInstallerRmUniqueProcess[] rgApplications,
        uint nServices,
        string[] rgsServiceNames);

    [DllImport("rstrtmgr.dll")]
    public static extern int RmGetList(
        uint dwSessionHandle,
        out uint pnProcInfoNeeded,
        ref uint pnProcInfo,
        [In, Out] WindowsZshInstallerRmProcessInfo[] rgAffectedApps,
        ref uint lpdwRebootReasons);

    [DllImport("rstrtmgr.dll")]
    public static extern int RmEndSession(uint pSessionHandle);
}
"@
}

function Get-ManagedDeletionProbeFiles {
    param([string]$Path)

    $files = [System.Collections.ArrayList]::new()
    if (-not (Test-Path -LiteralPath $Path)) {
        return $files.ToArray()
    }

    $relativePaths = @(
        'msys2_shell.cmd',
        'usr\bin\msys-2.0.dll',
        'usr\bin\bash.exe',
        'usr\bin\zsh.exe',
        'usr\bin\pacman.exe',
        'usr\bin\gpg.exe',
        'usr\bin\ssh.exe',
        'ucrt64\bin\curl.exe',
        'ucrt64\bin\git.exe',
        'ucrt64\bin\ssh.exe'
    )

    foreach ($relativePath in $relativePaths) {
        $candidate = Join-Path $Path $relativePath
        if (Test-Path -LiteralPath $candidate) {
            [void]$files.Add((Get-Item -LiteralPath $candidate -Force).FullName)
        }
    }

    return $files.ToArray()
}

function Add-RestartManagerUser {
    param(
        [System.Collections.IDictionary]$Seen,
        [System.Collections.ArrayList]$Users,
        [object]$ProcessInfo
    )

    $processId = [int]$ProcessInfo.Process.dwProcessId
    if ($Seen.ContainsKey($processId)) {
        return
    }

    $Seen[$processId] = $true
    [void]$Users.Add([pscustomobject]@{
        ProcessId = $processId
        Name = $ProcessInfo.strAppName
        ApplicationType = $ProcessInfo.ApplicationType.ToString()
        ServiceName = $ProcessInfo.strServiceShortName
        Restartable = [bool]$ProcessInfo.bRestartable
    })
}

function Get-RestartManagerFileUsers {
    param([string[]]$Files)

    $users = [System.Collections.ArrayList]::new()
    $seen = @{}
    if (-not $Files -or $Files.Count -eq 0) {
        return $users.ToArray()
    }

    try {
        Initialize-RestartManagerApi
    } catch {
        Write-InstallerEvent -Type warning -Phase 'clean' -Percent -1 -Message "Restart Manager is unavailable for file-in-use checks: $($_.Exception.Message)"
        return $users.ToArray()
    }

    $chunkSize = 128
    for ($offset = 0; $offset -lt $Files.Count; $offset += $chunkSize) {
        $count = [Math]::Min($chunkSize, $Files.Count - $offset)
        $chunk = [string[]]($Files[$offset..($offset + $count - 1)])
        $sessionHandle = [uint32]0
        $sessionKey = [Guid]::NewGuid().ToString('N')

        $result = [WindowsZshInstallerRestartManagerNative]::RmStartSession([ref]$sessionHandle, 0, $sessionKey)
        if ($result -ne 0) {
            Write-InstallerEvent -Type warning -Phase 'clean' -Percent -1 -Message "Restart Manager could not start a session for file-in-use checks. Error: $result."
            continue
        }

        try {
            $result = [WindowsZshInstallerRestartManagerNative]::RmRegisterResources($sessionHandle, [uint32]$chunk.Count, $chunk, 0, $null, 0, $null)
            if ($result -ne 0) {
                Write-InstallerEvent -Type warning -Phase 'clean' -Percent -1 -Message "Restart Manager could not register $($chunk.Count) file(s) for in-use checks. Error: $result."
                continue
            }

            $needed = [uint32]0
            $returned = [uint32]0
            $rebootReasons = [uint32]0
            $result = [WindowsZshInstallerRestartManagerNative]::RmGetList($sessionHandle, [ref]$needed, [ref]$returned, $null, [ref]$rebootReasons)
            if ($result -eq 234 -and $needed -gt 0) {
                $returned = $needed
                $processInfo = New-Object WindowsZshInstallerRmProcessInfo[] $needed
                $result = [WindowsZshInstallerRestartManagerNative]::RmGetList($sessionHandle, [ref]$needed, [ref]$returned, $processInfo, [ref]$rebootReasons)
                if ($result -eq 0) {
                    for ($i = 0; $i -lt $returned; $i++) {
                        Add-RestartManagerUser -Seen $seen -Users $users -ProcessInfo $processInfo[$i]
                    }
                } else {
                    Write-InstallerEvent -Type warning -Phase 'clean' -Percent -1 -Message "Restart Manager could not retrieve file-in-use process details. Error: $result."
                }
            } elseif ($result -ne 0) {
                Write-InstallerEvent -Type warning -Phase 'clean' -Percent -1 -Message "Restart Manager file-in-use query failed. Error: $result."
            }
        } finally {
            [WindowsZshInstallerRestartManagerNative]::RmEndSession($sessionHandle) | Out-Null
        }
    }

    return $users.ToArray()
}

function Assert-ManagedDeletionPathNotInUse {
    param(
        [string]$Path,
        [string]$Description
    )

    $files = @(Get-ManagedDeletionProbeFiles -Path $Path)
    if ($files.Count -eq 0) {
        return
    }

    Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Checking $($files.Count) high-risk file(s) under $Path for in-use resources before deletion."
    $users = @(Get-RestartManagerFileUsers -Files $files)
    if ($users.Count -eq 0) {
        return
    }

    $details = @(
        $users |
            Select-Object -First 8 |
            ForEach-Object {
                $name = if ($_.Name) { $_.Name } else { 'unknown application' }
                "{0} (PID {1}, {2})" -f $name, $_.ProcessId, $_.ApplicationType
            }
    )
    $suffix = if ($users.Count -gt 8) { " and $($users.Count - 8) more" } else { '' }
    Stop-WithMessage "$Description contains files currently in use, so uninstall cannot remove it safely. Close the listed applications and run uninstall again. In use by: $($details -join '; ')$suffix."
}

function Assert-SafeProductDataPath {
    param([string]$Path)

    $pathFull = Normalize-PathText $Path
    $rootFull = Normalize-PathText $Script:ProductDataRoot
    if (-not $pathFull -or -not $rootFull -or -not $pathFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-WithMessage "Refusing to touch unexpected product data path: $Path."
    }
}

function Initialize-User32Api {
    if ('User32Native' -as [type]) {
        return
    }

    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class User32Native {
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern IntPtr SendMessageTimeout(
        IntPtr hWnd,
        uint Msg,
        UIntPtr wParam,
        string lParam,
        uint fuFlags,
        uint uTimeout,
        out UIntPtr lpdwResult);
}
"@
}

function Broadcast-EnvironmentChange {
    try {
        Initialize-User32Api
        $result = [UIntPtr]::Zero
        [User32Native]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 0x0002, 5000, [ref]$result) | Out-Null
    } catch {
        Write-InstallerEvent -Type warning -Phase 'path' -Percent -1 -Message 'Could not broadcast environment change. New shells may need a logoff or restart to see PATH changes.'
    }
}

function Get-MachinePathValue {
    $property = Get-ItemProperty -LiteralPath $Script:MachineEnvironmentKey -Name Path -ErrorAction SilentlyContinue
    if ($property -and $property.PSObject.Properties['Path']) {
        return [string]$property.Path
    }
    return ''
}

function Split-PathList {
    param([string]$Value)

    $entries = @()
    foreach ($entry in ($Value -split ';')) {
        $trimmed = $entry.Trim()
        if ($trimmed) {
            $entries += $trimmed
        }
    }
    return $entries
}

function Normalize-PathListEntry {
    param([string]$Entry)

    if ([string]::IsNullOrWhiteSpace($Entry)) {
        return $null
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($Entry.Trim().Trim('"'))
    try {
        if ([System.IO.Path]::IsPathRooted($expanded)) {
            return ([System.IO.Path]::GetFullPath($expanded)).TrimEnd('\')
        }
    } catch {
    }
    return $expanded.TrimEnd('\')
}

function Test-PathListContains {
    param(
        [string[]]$Entries,
        [string]$Entry
    )

    $wanted = (Normalize-PathListEntry $Entry)
    foreach ($candidate in $Entries) {
        $normalized = Normalize-PathListEntry $candidate
        if ($normalized -and $wanted -and $normalized -eq $wanted) {
            return $true
        }
    }
    return $false
}

function Set-MachinePathValue {
    param([string[]]$Entries)

    $newValue = ($Entries -join ';')
    Set-ItemProperty -LiteralPath $Script:MachineEnvironmentKey -Name Path -Value $newValue
    Broadcast-EnvironmentChange
}

function Add-MachinePathEntry {
    param([string]$Entry)

    $entries = @(Split-PathList (Get-MachinePathValue))
    if (Test-PathListContains -Entries $entries -Entry $Entry) {
        Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message "$Entry is already in the machine PATH."
        return
    }

    $entries += $Entry
    Set-MachinePathValue -Entries $entries
    Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message "Added $Entry to the machine PATH."
}

function Remove-MachinePathEntry {
    param([string]$Entry)

    $wanted = Normalize-PathListEntry $Entry
    $changed = $false
    $kept = @()
    foreach ($candidate in @(Split-PathList (Get-MachinePathValue))) {
        $normalized = Normalize-PathListEntry $candidate
        if ($normalized -and $wanted -and $normalized -eq $wanted) {
            $changed = $true
            continue
        }
        $kept += $candidate
    }

    if ($changed) {
        Set-MachinePathValue -Entries $kept
        Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message "Removed $Entry from the machine PATH."
    }
}

function New-DirectoryAccessRule {
    param(
        [string]$Sid,
        [System.Security.AccessControl.FileSystemRights]$Rights
    )

    $identity = [System.Security.Principal.SecurityIdentifier]::new($Sid)
    return [System.Security.AccessControl.FileSystemAccessRule]::new(
        $identity,
        $Rights,
        [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
        [System.Security.AccessControl.PropagationFlags]::None,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
}

function Set-MachineDataDirectoryAcl {
    param([string]$Path)

    New-Item -ItemType Directory -Force -Path $Path | Out-Null

    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-5-18' -Rights ([System.Security.AccessControl.FileSystemRights]::FullControl)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-5-32-544' -Rights ([System.Security.AccessControl.FileSystemRights]::FullControl)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-5-32-545' -Rights ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute)))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Add-DirectoryReadRuleIfMissing {
    param(
        [string]$Path,
        [string]$Sid
    )

    New-Item -ItemType Directory -Force -Path $Path | Out-Null

    $targetSid = [System.Security.Principal.SecurityIdentifier]::new($Sid)
    $acl = Get-Acl -LiteralPath $Path
    $targetRights = [System.Security.AccessControl.FileSystemRights]::ReadAndExecute
    $hasRule = $false
    foreach ($rule in $acl.Access) {
        try {
            $ruleSid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier])
        } catch {
            continue
        }
        if ($ruleSid.Value -eq $targetSid.Value -and
            $rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and
            (($rule.FileSystemRights -band $targetRights) -eq $targetRights)) {
            $hasRule = $true
            break
        }
    }

    if (-not $hasRule) {
        $acl.AddAccessRule((New-DirectoryAccessRule -Sid $Sid -Rights $targetRights))
        Set-Acl -LiteralPath $Path -AclObject $acl
    }
}

function Set-WindowsTerminalFragmentDirectoryAcl {
    param([string]$Path)

    New-Item -ItemType Directory -Force -Path $Path | Out-Null

    $fragmentsRoot = Split-Path -Parent $Path
    $terminalRoot = Split-Path -Parent $fragmentsRoot
    foreach ($ancestor in @($terminalRoot, $fragmentsRoot)) {
        Add-DirectoryReadRuleIfMissing -Path $ancestor -Sid 'S-1-15-2-1'
        Add-DirectoryReadRuleIfMissing -Path $ancestor -Sid 'S-1-15-2-2'
    }

    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-5-18' -Rights ([System.Security.AccessControl.FileSystemRights]::FullControl)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-5-32-544' -Rights ([System.Security.AccessControl.FileSystemRights]::FullControl)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-1-0' -Rights ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-5-32-545' -Rights ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-15-2-1' -Rights ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute)))
    $acl.AddAccessRule((New-DirectoryAccessRule -Sid 'S-1-15-2-2' -Rights ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute)))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function ConvertTo-ProcessArgument {
    param([AllowNull()][string]$Argument)

    if ($null -eq $Argument -or $Argument.Length -eq 0) {
        return '""'
    }
    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    $quoted = [System.Text.StringBuilder]::new()
    [void]$quoted.Append('"')
    $backslashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }

        if ($character -eq '"') {
            if ($backslashes -gt 0) {
                [void]$quoted.Append(('\' * ($backslashes * 2)))
                $backslashes = 0
            }
            [void]$quoted.Append('\"')
            continue
        }

        if ($backslashes -gt 0) {
            [void]$quoted.Append(('\' * $backslashes))
            $backslashes = 0
        }
        [void]$quoted.Append($character)
    }

    if ($backslashes -gt 0) {
        [void]$quoted.Append(('\' * ($backslashes * 2)))
    }
    [void]$quoted.Append('"')
    return $quoted.ToString()
}

function Join-ProcessArguments {
    param([string[]]$Arguments)

    return (@($Arguments) | ForEach-Object { ConvertTo-ProcessArgument $_ }) -join ' '
}

function Invoke-FileDownload {
    param(
        [string]$Uri,
        [string]$Destination,
        [string]$Phase = 'download'
    )

    Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message "Downloading: $Uri -> $Destination"

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
    }

    $parent = Split-Path -Parent $Destination
    if ($parent) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }

    $temp = "$Destination.tmp"
    $lastError = $null
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $client = [System.Net.WebClient]::new()
        try {
            $client.Headers['User-Agent'] = "WindowsZshInstaller/$Script:InstallerVersion"
            if (Test-Path -LiteralPath $temp) {
                Remove-Item -LiteralPath $temp -Force
            }
            $client.DownloadFile($Uri, $temp)
            Move-Item -LiteralPath $temp -Destination $Destination -Force
            Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message "Downloaded $Destination."
            return
        } catch {
            $lastError = $_.Exception.Message
            Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message "Download attempt $attempt failed: $lastError"
            if ($attempt -lt 5) {
                Start-Sleep -Seconds 2
            }
        } finally {
            $client.Dispose()
        }
    }

    Stop-WithMessage "Download failed after 5 attempts: $Uri. Last error: $lastError"
}

function Invoke-LoggedProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$Phase
    )

    $display = $FilePath + ' ' + ($Arguments -join ' ')
    Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message "Running: $display"

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = Join-ProcessArguments -Arguments $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $stdoutText = ''
    $stderrText = ''
    try {
        try {
            [void]$process.Start()
        } catch {
            Stop-WithMessage "Could not start $FilePath`: $($_.Exception.Message)"
        }

        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdoutText = $stdoutTask.Result
        $stderrText = $stderrTask.Result
        $exitCode = $process.ExitCode
    } finally {
        $process.Dispose()
    }

    foreach ($text in @($stdoutText, $stderrText)) {
        if ([string]::IsNullOrEmpty($text)) {
            continue
        }

        foreach ($line in ($text -split "(`r`n|`n|`r)")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message ([string]$line).TrimEnd()
            }
        }
    }

    if ($exitCode -ne 0) {
        Stop-WithMessage "$FilePath failed with exit code $exitCode."
    }
}

function Resolve-CommonToolNames {
    param([string[]]$Names)

    $resolved = [System.Collections.Generic.List[string]]::new()
    foreach ($rawName in @($Names)) {
        if ([string]::IsNullOrWhiteSpace($rawName)) {
            continue
        }

        foreach ($name in ([string]$rawName -split ',')) {
            if ([string]::IsNullOrWhiteSpace($name)) {
                continue
            }

            $normalized = $name.Trim().ToLowerInvariant()
            if ($normalized -eq 'all') {
                foreach ($toolName in $Script:CommonToolFeatureOrder) {
                    if (-not $resolved.Contains($toolName)) {
                        $resolved.Add($toolName)
                    }
                }
                continue
            }

            if (-not $Script:CommonToolFeatures.Contains($normalized)) {
                Stop-WithMessage "Unknown common tool feature: $name."
            }
            if (-not $resolved.Contains($normalized)) {
                $resolved.Add($normalized)
            }
        }
    }

    return $resolved.ToArray()
}

function Get-CommonToolPackages {
    param([string[]]$Names)

    $packages = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Names)) {
        $feature = $Script:CommonToolFeatures[$name]
        foreach ($package in @($feature.Packages)) {
            if ($package -notmatch '^[A-Za-z0-9@._+-]+$') {
                Stop-WithMessage "Refusing unsafe pacman package name: $package."
            }
            if (-not $packages.Contains($package)) {
                $packages.Add($package)
            }
        }
    }

    return $packages.ToArray()
}

function Invoke-Msys2BashCommand {
    param(
        [string]$Command,
        [string]$Phase
    )

    $bash = Join-Path $Script:Msys2Root 'usr\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $bash)) {
        Stop-WithMessage "MSYS2 bash is not available: $bash."
    }
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', $Command) -Phase $Phase
}

function Install-CommonToolFeatures {
    param([string[]]$Names)

    $featureNames = @(Resolve-CommonToolNames $Names)
    if ($featureNames.Count -eq 0) {
        return
    }

    foreach ($name in $featureNames) {
        $feature = $Script:CommonToolFeatures[$name]
        $packages = @(Get-CommonToolPackages @($name))
        if ($packages.Count -eq 0) {
            continue
        }

        Write-InstallerEvent -Type progress -Phase 'packages' -Percent 78 -Message "Installing $($feature.DisplayName) for the MSYS2 zsh environment."
        $packageList = $packages -join ' '
        $command = @'
missing=""
for package in __PACKAGES__; do
  if pacman -Qq "$package" >/dev/null 2>&1; then
    echo "Common tool package $package is already installed."
  else
    missing="$missing $package"
  fi
done
if [ -n "$missing" ]; then
  pacman -S --needed --noconfirm $missing
else
  echo "All requested common tool packages are already installed."
fi
'@.Replace('__PACKAGES__', $packageList)
        Invoke-Msys2BashCommand -Command $command -Phase 'packages'
        $Script:CommonToolSelectionOverrides[$name] = $true
    }
}

function Remove-CommonToolFeatures {
    param([string[]]$Names)

    $featureNames = @(Resolve-CommonToolNames $Names)
    if ($featureNames.Count -eq 0) {
        return
    }

    $packages = @(Get-CommonToolPackages $featureNames)
    if ($packages.Count -gt 0) {
        foreach ($package in $packages) {
            $command = "if pacman -Qq $package >/dev/null 2>&1; then pacman -Rns --noconfirm $package; else echo 'Common tool package $package is not installed.'; fi"
            Invoke-Msys2BashCommand -Command $command -Phase 'packages'
        }
    }

    foreach ($name in $featureNames) {
        $Script:CommonToolSelectionOverrides[$name] = $false
    }
}

function Get-CommonToolSelectionForState {
    $selection = [ordered]@{}
    foreach ($name in $Script:CommonToolFeatureOrder) {
        $selection[$name] = $false
    }

    $existing = Get-InstallState
    if ($existing -and
        $existing.PSObject.Properties['optionalFeatures'] -and
        $existing.optionalFeatures -and
        $existing.optionalFeatures.PSObject.Properties['commonTools'] -and
        $existing.optionalFeatures.commonTools) {
        foreach ($name in $Script:CommonToolFeatureOrder) {
            if ($existing.optionalFeatures.commonTools.PSObject.Properties[$name]) {
                $selection[$name] = [bool]$existing.optionalFeatures.commonTools.$name
            }
        }
    }

    foreach ($name in $Script:CommonToolSelectionOverrides.Keys) {
        $selection[$name] = [bool]$Script:CommonToolSelectionOverrides[$name]
    }

    return $selection
}

function Get-SelectedCommonToolNames {
    $selection = Get-CommonToolSelectionForState
    $selected = @()
    foreach ($name in $Script:CommonToolFeatureOrder) {
        if ([bool]$selection[$name]) {
            $selected += $name
        }
    }
    return $selected
}

function Resolve-EnvironmentProfileNames {
    param([string[]]$Names)

    $resolved = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Names)) {
        if ([string]::IsNullOrWhiteSpace($name)) {
            continue
        }

        $normalized = $name.Trim().ToLowerInvariant()
        if ($normalized -eq 'all') {
            foreach ($profileName in $Script:EnvironmentProfileFeatureOrder) {
                if (-not $resolved.Contains($profileName)) {
                    $resolved.Add($profileName)
                }
            }
            continue
        }

        if (-not $Script:EnvironmentProfileFeatures.Contains($normalized)) {
            Stop-WithMessage "Unknown MSYS2 environment profile: $name."
        }
        if (-not $resolved.Contains($normalized)) {
            $resolved.Add($normalized)
        }
    }

    return $resolved.ToArray()
}

function Get-EnvironmentProfileSelectionForState {
    $selection = [ordered]@{}
    foreach ($name in $Script:EnvironmentProfileFeatureOrder) {
        $selection[$name] = $false
    }

    $existing = Get-InstallState
    if ($existing -and
        $existing.PSObject.Properties['optionalFeatures'] -and
        $existing.optionalFeatures -and
        $existing.optionalFeatures.PSObject.Properties['environmentProfiles'] -and
        $existing.optionalFeatures.environmentProfiles) {
        foreach ($name in $Script:EnvironmentProfileFeatureOrder) {
            if ($existing.optionalFeatures.environmentProfiles.PSObject.Properties[$name]) {
                $selection[$name] = [bool]$existing.optionalFeatures.environmentProfiles.$name
            }
        }
    }

    foreach ($name in $Script:EnvironmentProfileSelectionOverrides.Keys) {
        $selection[$name] = [bool]$Script:EnvironmentProfileSelectionOverrides[$name]
    }

    return $selection
}

function Get-SelectedEnvironmentProfileNames {
    $selection = Get-EnvironmentProfileSelectionForState
    $selected = @()
    foreach ($name in $Script:EnvironmentProfileFeatureOrder) {
        if ([bool]$selection[$name]) {
            $selected += $name
        }
    }
    return $selected
}

function Test-AnyOptionalFeatureSwitch {
    return ($AddCommandShim -or
        $RemoveCommandShim -or
        $AddWindowsTerminalProfile -or
        $RemoveWindowsTerminalProfile -or
        $AddExplorerContextMenu -or
        $RemoveExplorerContextMenu -or
        $AddShAssociation -or
        $RemoveShAssociation -or
        @($AddEnvironmentProfile).Count -gt 0 -or
        @($RemoveEnvironmentProfile).Count -gt 0 -or
        @($AddCommonTool).Count -gt 0 -or
        @($RemoveCommonTool).Count -gt 0)
}

function Assert-CommonToolRequestIsConsistent {
    $addNames = @(Resolve-CommonToolNames $AddCommonTool)
    $removeNames = @(Resolve-CommonToolNames $RemoveCommonTool)
    foreach ($name in $addNames) {
        if ($removeNames -contains $name) {
            Stop-WithMessage "Cannot both add and remove common tool feature: $name."
        }
    }
}

function Assert-EnvironmentProfileRequestIsConsistent {
    $addNames = @(Resolve-EnvironmentProfileNames $AddEnvironmentProfile)
    $removeNames = @(Resolve-EnvironmentProfileNames $RemoveEnvironmentProfile)
    foreach ($name in $addNames) {
        if ($removeNames -contains $name) {
            Stop-WithMessage "Cannot both add and remove MSYS2 environment profile: $name."
        }
    }
}

function Get-Msys2Payload {
    New-Item -ItemType Directory -Force -Path $Script:DownloadDir | Out-Null
    New-Item -ItemType Directory -Force -Path $Script:AssetsDir | Out-Null

    $bundledPayload = Join-Path $Script:AssetsDir $Script:Msys2PayloadFile
    $bundledSha = Join-Path $Script:AssetsDir $Script:Msys2PayloadShaFile
    $payload = Join-Path $Script:DownloadDir $Script:Msys2PayloadFile
    $shaFile = Join-Path $Script:DownloadDir $Script:Msys2PayloadShaFile

    if (Test-Path -LiteralPath $bundledPayload) {
        Write-InstallerEvent -Type log -Phase 'download' -Percent -1 -Message "Using bundled MSYS2 payload $bundledPayload."
        $payload = $bundledPayload
        if (Test-Path -LiteralPath $bundledSha) {
            $shaFile = $bundledSha
        }
    } else {
        $payloadUrl = "$Script:Msys2ReleaseBaseUrl/$Script:Msys2PayloadFile"
        $shaUrl = "$Script:Msys2ReleaseBaseUrl/$Script:Msys2PayloadShaFile"

        if (Test-Path -LiteralPath $shaFile) {
            Write-InstallerEvent -Type log -Phase 'download' -Percent -1 -Message "Using cached MSYS2 checksum $shaFile."
        } else {
            Invoke-FileDownload -Uri $shaUrl -Destination $shaFile -Phase 'download'
        }

        if (Test-Path -LiteralPath $payload) {
            Write-InstallerEvent -Type log -Phase 'download' -Percent -1 -Message "Using cached MSYS2 payload $payload."
        } else {
            Invoke-FileDownload -Uri $payloadUrl -Destination $payload -Phase 'download'
        }
    }

    if (-not (Test-Path -LiteralPath $shaFile)) {
        Stop-WithMessage "Missing checksum file: $shaFile."
    }

    $expected = ((Get-Content -LiteralPath $shaFile -Raw).Trim() -split '\s+')[0].ToLowerInvariant()
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $payload).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        Stop-WithMessage "MSYS2 payload checksum mismatch. Expected $expected but got $actual."
    }

    Write-InstallerEvent -Type log -Phase 'download' -Percent -1 -Message 'MSYS2 payload checksum verified.'
    return $payload
}

function Set-DbHomeWindows {
    $nsswitchPath = Join-Path $Script:Msys2Root 'etc\nsswitch.conf'
    if (-not (Test-Path -LiteralPath $nsswitchPath)) {
        Stop-WithMessage "Missing nsswitch.conf: $nsswitchPath."
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.AddRange([System.IO.File]::ReadAllLines($nsswitchPath))
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*db_home\s*:') {
            $lines[$i] = 'db_home: windows'
            $found = $true
        }
    }
    if (-not $found) {
        $lines.Add('db_home: windows')
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllLines($nsswitchPath, $lines, $utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'config' -Percent -1 -Message 'Configured db_home: windows.'
}

function Set-UserRuntimeMounts {
    $fstabPath = Join-Path $Script:Msys2Root 'etc\fstab'
    if (-not (Test-Path -LiteralPath $fstabPath)) {
        Stop-WithMessage "Missing fstab: $fstabPath."
    }

    foreach ($relativePath in @('tmp', 'var\tmp', 'dev\shm', 'dev\mqueue')) {
        New-Item -ItemType Directory -Force -Path (Join-Path $Script:Msys2Root $relativePath) | Out-Null
    }

    $beginMarker = '# BEGIN Windows Zsh Installer runtime mounts'
    $endMarker = '# END Windows Zsh Installer runtime mounts'
    $managedBlock = @(
        $beginMarker,
        '# Keep user-writable runtime state out of the machine application root.',
        'none /tmp usertemp binary,posix=0,noacl 0 0',
        'none /var/tmp usertemp binary,posix=0,noacl 0 0',
        'none /dev/shm usertemp binary,posix=0,noacl 0 0',
        'none /dev/mqueue usertemp binary,posix=0,noacl 0 0',
        $endMarker
    )

    $existingLines = [System.Collections.Generic.List[string]]::new()
    $existingLines.AddRange([System.IO.File]::ReadAllLines($fstabPath))

    $keptLines = [System.Collections.Generic.List[string]]::new()
    $insideManagedBlock = $false
    foreach ($line in $existingLines) {
        if ($line -eq $beginMarker) {
            $insideManagedBlock = $true
            continue
        }
        if ($line -eq $endMarker) {
            $insideManagedBlock = $false
            continue
        }
        if (-not $insideManagedBlock) {
            $keptLines.Add($line)
        }
    }

    while ($keptLines.Count -gt 0) {
        $lastIndex = $keptLines.Count - 1
        if (-not [string]::IsNullOrWhiteSpace($keptLines[$lastIndex])) {
            break
        }
        $keptLines.RemoveAt($lastIndex)
    }

    if ($keptLines.Count -gt 0) {
        $keptLines.Add('')
    }
    foreach ($line in $managedBlock) {
        $keptLines.Add($line)
    }

    [System.IO.File]::WriteAllLines($fstabPath, $keptLines, $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'config' -Percent -1 -Message 'Configured user-writable runtime mounts.'
}

function Set-Msys2InternalCommandShims {
    $profileDir = Split-Path -Parent $Script:Msys2InternalShimProfilePath
    New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    New-Item -ItemType Directory -Force -Path $Script:Msys2InternalShimRoot | Out-Null

    $profileContent = @(
        '# Managed by Windows Zsh Installer.',
        '# Expose installer-owned command shims only inside MSYS2 environments.',
        '',
        '_wzi_shim_dir=/usr/local/lib/windows-zsh-installer/shims',
        '',
        'if [ "${WZI_CMD_SHIM:-1}" != "0" ] && [ -d "$_wzi_shim_dir" ]; then',
        '  case ":$PATH:" in',
        '    *:"$_wzi_shim_dir":*) ;;',
        '    *) PATH="$_wzi_shim_dir:$PATH"; export PATH ;;',
        '  esac',
        'fi',
        '',
        'unset _wzi_shim_dir',
        ''
    )

    $cmdShimContent = @(
        '#!/bin/sh',
        '# Managed by Windows Zsh Installer.',
        '# MSYS2-only shim for launching the real Windows cmd.exe.',
        '',
        '_wzi_to_posix_path() {',
        '  if command -v cygpath >/dev/null 2>&1; then',
        '    cygpath -u "$1" 2>/dev/null && return 0',
        '  fi',
        '  printf ''%s\n'' "$1"',
        '}',
        '',
        '_wzi_cmd_exe_path() {',
        '  if [ -n "${COMSPEC:-}" ]; then',
        '    _wzi_to_posix_path "$COMSPEC"',
        '    return 0',
        '  fi',
        '',
        '  _wzi_windows_root="${WINDIR:-${SystemRoot:-C:\\Windows}}"',
        '  _wzi_to_posix_path "${_wzi_windows_root}\\System32\\cmd.exe"',
        '}',
        '',
        '_wzi_reg_exe_path() {',
        '  if command -v reg.exe >/dev/null 2>&1; then',
        '    command -v reg.exe',
        '    return 0',
        '  fi',
        '',
        '  _wzi_windows_root="${WINDIR:-${SystemRoot:-C:\\Windows}}"',
        '  _wzi_to_posix_path "${_wzi_windows_root}\\System32\\reg.exe"',
        '}',
        '',
        '_wzi_read_reg_prompt() {',
        '  _wzi_reg_exe="$(_wzi_reg_exe_path)"',
        '  _wzi_reg_output="$("$_wzi_reg_exe" query "$1" /v PROMPT 2>/dev/null)" || return 1',
        '  printf ''%s\n'' "$_wzi_reg_output" | tr -d ''\r'' | sed -n ''s/^[[:space:]]*PROMPT[[:space:]][[:space:]]*REG_[^[:space:]][^[:space:]]*[[:space:]][[:space:]]*//p'' | tail -n 1',
        '}',
        '',
        '_wzi_restore_cmd_prompt() {',
        '  if [ "${WZI_CMD_PROMPT_PASSTHROUGH:-0}" = "1" ]; then',
        '    return 0',
        '  fi',
        '',
        '  if [ "${WZI_CMD_PROMPT+x}" = "x" ]; then',
        '    PROMPT=$WZI_CMD_PROMPT',
        '    export PROMPT',
        '    return 0',
        '  fi',
        '',
        '  if _wzi_prompt="$(_wzi_read_reg_prompt ''HKCU\Environment'')" && [ -n "$_wzi_prompt" ]; then',
        '    PROMPT=$_wzi_prompt',
        '    export PROMPT',
        '    return 0',
        '  fi',
        '',
        '  if _wzi_prompt="$(_wzi_read_reg_prompt ''HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'')" && [ -n "$_wzi_prompt" ]; then',
        '    PROMPT=$_wzi_prompt',
        '    export PROMPT',
        '    return 0',
        '  fi',
        '',
        '  unset PROMPT',
        '}',
        '',
        '_wzi_cmd() {',
        '  _wzi_cmd_exe="$(_wzi_cmd_exe_path)"',
        '  export MSYS2_ARG_CONV_EXCL="*"',
        '  _wzi_restore_cmd_prompt',
        '',
        '  exec "$_wzi_cmd_exe" "$@"',
        '}',
        '',
        '_wzi_cmd "$@"',
        ''
    )

    $cmdShimPath = Join-Path $Script:Msys2InternalShimRoot 'cmd.exe'
    [System.IO.File]::WriteAllText($Script:Msys2InternalShimProfilePath, (($profileContent -join "`n") + "`n"), $Script:Utf8NoBom)
    [System.IO.File]::WriteAllText($cmdShimPath, (($cmdShimContent -join "`n") + "`n"), $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'config' -Percent -1 -Message 'Installed MSYS2-only command shims.'
}

function Set-GlobalZshDefaults {
    $zshDir = Join-Path $Script:Msys2Root 'etc\zsh'
    $zshrcPath = Join-Path $zshDir 'zshrc'
    New-Item -ItemType Directory -Force -Path $zshDir | Out-Null

    $content = @(
        '# Managed by Windows Zsh Installer.',
        '# Machine-level defaults only. Per-user ~/.zshrc can override these settings.',
        '',
        'export TMPDIR="${TMPDIR:-/tmp}"',
        'export TMPPREFIX="${TMPPREFIX:-/tmp/zsh}"',
        '',
        'if [[ -o interactive ]]; then',
        '  autoload -Uz compinit',
        '  compinit',
        '',
        '  HISTFILE="${HISTFILE:-$HOME/.zsh_history}"',
        '  HISTSIZE="${HISTSIZE:-10000}"',
        '  SAVEHIST="${SAVEHIST:-10000}"',
        '  setopt autocd hist_ignore_dups share_history',
        '',
        '  if [[ -r /etc/profile.d/windows-zsh-installer-shims.sh ]]; then',
        '    source /etc/profile.d/windows-zsh-installer-shims.sh',
        '  fi',
        '',
        "  PROMPT='%F{cyan}%n@%m%f:%F{yellow}%~%f %# '",
        'fi',
        ''
    )

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllLines($zshrcPath, $content, $utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'config' -Percent -1 -Message 'Installed machine-level zsh defaults.'
}

function Get-Msys2OptLauncherPath {
    return (Join-Path $Script:Msys2OptRoot 'msys2_shell.cmd')
}

function Get-Msys2RealLauncherPath {
    return (Join-Path $Script:Msys2Root 'msys2_shell.cmd')
}

function Assert-Msys2LauncherForIntegration {
    $optLauncher = Get-Msys2OptLauncherPath
    $realLauncher = Get-Msys2RealLauncherPath

    for ($i = 0; $i -lt 20; $i++) {
        if (Test-Path -LiteralPath $optLauncher) {
            return $optLauncher
        }
        Start-Sleep -Milliseconds 100
    }

    if (Test-Path -LiteralPath $realLauncher) {
        Write-InstallerEvent -Type warning -Phase 'shortcut' -Percent -1 -Message "MSYS2 launcher exists at $realLauncher, but $optLauncher is not visible yet. Writing the C:\opt launcher path anyway."
        return $optLauncher
    }

    Stop-WithMessage "Missing launcher: $optLauncher. Real path also missing: $realLauncher."
}

function Get-Msys2IntegrationIconPath {
    param([string[]]$IconCandidates = $Script:InstallStrategy.Msys2IconCandidates)

    foreach ($iconName in $IconCandidates) {
        $candidate = Join-Path $Script:Msys2OptRoot $iconName
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    foreach ($iconName in $IconCandidates) {
        $candidate = Join-Path $Script:Msys2Root $iconName
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return $null
}

function Get-EnvironmentProfileDefinition {
    param([string]$Name)

    $normalized = @(Resolve-EnvironmentProfileNames @($Name))[0]
    return $Script:EnvironmentProfileFeatures[$normalized]
}

function Get-EnvironmentProfileShortcutPath {
    param([string]$Name)

    $definition = Get-EnvironmentProfileDefinition -Name $Name
    return (Join-Path $Script:CommonPrograms $definition.ShortcutName)
}

function New-ZshShortcutForEnvironment {
    param(
        [string]$Environment,
        [string]$ShortcutPath,
        [string]$Description,
        [string[]]$IconCandidates
    )

    New-Item -ItemType Directory -Force -Path $Script:CommonPrograms | Out-Null

    $targetPath = Assert-Msys2LauncherForIntegration
    $iconPath = Get-Msys2IntegrationIconPath -IconCandidates $IconCandidates

    $wsh = New-Object -ComObject WScript.Shell
    $shortcut = $wsh.CreateShortcut($ShortcutPath)
    $shortcut.TargetPath = $targetPath
    $shortcut.Arguments = "-defterm -here -no-start -use-full-path -$Environment -shell zsh"
    $shortcut.WorkingDirectory = '%USERPROFILE%'
    if ($iconPath) {
        $shortcut.IconLocation = "$iconPath,0"
    }
    $shortcut.Description = $Description
    $shortcut.Save()

    Write-InstallerEvent -Type log -Phase 'shortcut' -Percent -1 -Message "Created $ShortcutPath."
}

function New-ZshShortcut {
    New-ZshShortcutForEnvironment `
        -Environment $Script:Msys2Environment `
        -ShortcutPath $Script:ShortcutPath `
        -Description (Format-MuiString -Name 'ShortcutDefaultDescriptionFormat' -Arguments $Script:Msys2Environment) `
        -IconCandidates $Script:InstallStrategy.Msys2IconCandidates
}

function New-EnvironmentProfileShortcut {
    param([string]$Name)

    $normalized = @(Resolve-EnvironmentProfileNames @($Name))[0]
    $definition = Get-EnvironmentProfileDefinition -Name $normalized
    New-ZshShortcutForEnvironment `
        -Environment $definition.ShellArg `
        -ShortcutPath (Get-EnvironmentProfileShortcutPath -Name $normalized) `
        -Description (Format-MuiString -Name 'ShortcutEnvironmentDescriptionFormat' -Arguments $definition.DisplayName) `
        -IconCandidates $definition.IconCandidates
    $Script:EnvironmentProfileSelectionOverrides[$normalized] = $true
}

function Remove-EnvironmentProfileShortcut {
    param([string]$Name)

    $normalized = @(Resolve-EnvironmentProfileNames @($Name))[0]
    $shortcutPath = Get-EnvironmentProfileShortcutPath -Name $normalized
    if (Test-Path -LiteralPath $shortcutPath) {
        Remove-Item -LiteralPath $shortcutPath -Force
        Write-InstallerEvent -Type log -Phase 'shortcut' -Percent -1 -Message "Removed $shortcutPath."
    }
    $Script:EnvironmentProfileSelectionOverrides[$normalized] = $false
}

function New-EnvironmentProfileShortcuts {
    param([string[]]$Names)

    foreach ($name in @(Resolve-EnvironmentProfileNames $Names)) {
        New-EnvironmentProfileShortcut -Name $name
    }
}

function Remove-EnvironmentProfileShortcuts {
    param([string[]]$Names)

    foreach ($name in @(Resolve-EnvironmentProfileNames $Names)) {
        Remove-EnvironmentProfileShortcut -Name $name
    }
}

function Repair-SelectedEnvironmentProfileShortcuts {
    foreach ($name in @(Get-SelectedEnvironmentProfileNames)) {
        New-EnvironmentProfileShortcut -Name $name
    }
}

function Remove-ZshShortcut {
    if (Test-Path -LiteralPath $Script:ShortcutPath) {
        Remove-Item -LiteralPath $Script:ShortcutPath -Force
        Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $Script:ShortcutPath."
    }
    foreach ($name in $Script:EnvironmentProfileFeatureOrder) {
        $shortcutPath = Get-EnvironmentProfileShortcutPath -Name $name
        if (Test-Path -LiteralPath $shortcutPath) {
            Remove-Item -LiteralPath $shortcutPath -Force
            Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $shortcutPath."
        }
    }
}

function New-ZshShim {
    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot
    Set-MachineDataDirectoryAcl -Path $Script:ShimRoot

    $launcher = Assert-Msys2LauncherForIntegration

    $content = @(
        '@echo off',
        'setlocal',
        ('set "MSYS2_ROOT={0}"' -f $Script:Msys2OptRoot),
        'if not exist "%MSYS2_ROOT%\msys2_shell.cmd" (',
        '  echo Missing MSYS2 launcher: "%MSYS2_ROOT%\msys2_shell.cmd" 1>&2',
        '  exit /b 1',
        ')',
        ('call "%MSYS2_ROOT%\msys2_shell.cmd" -defterm -here -no-start -use-full-path -{0} -shell zsh %*' -f $Script:Msys2Environment),
        'exit /b %ERRORLEVEL%',
        ''
    )

    [System.IO.File]::WriteAllLines($Script:ZshShimPath, $content, $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message "Created command shim $Script:ZshShimPath."
    Add-MachinePathEntry -Entry $Script:ShimRoot
}

function Remove-ZshShim {
    Remove-MachinePathEntry -Entry $Script:ShimRoot

    if (Test-Path -LiteralPath $Script:ZshShimPath) {
        Assert-SafeProductDataPath $Script:ZshShimPath
        Remove-Item -LiteralPath $Script:ZshShimPath -Force
        Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $Script:ZshShimPath."
    }

    foreach ($path in @($Script:ShimRoot, $Script:ProductDataRoot)) {
        if (Test-Path -LiteralPath $path) {
            Assert-SafeProductDataPath $path
            $children = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue)
            if ($children.Count -eq 0) {
                Remove-Item -LiteralPath $path -Force
            }
        }
    }
}

function Test-ZshShimConfigured {
    if (Test-Path -LiteralPath $Script:ZshShimPath) {
        return $true
    }

    return (Test-PathListContains -Entries @(Split-PathList (Get-MachinePathValue)) -Entry $Script:ShimRoot)
}

function Get-ZshOpenHereCommand {
    param([string]$ExplorerPathToken)

    $launcher = Assert-Msys2LauncherForIntegration
    return ('"{0}" -defterm -no-start -use-full-path -{1} -shell zsh -where "{2}"' -f $launcher, $Script:Msys2Environment, $ExplorerPathToken)
}

function Get-IntegrationIconRegistryValue {
    $icon = Get-Msys2IntegrationIconPath
    if (-not $icon) {
        $icon = Assert-Msys2LauncherForIntegration
    }
    return "$icon,0"
}

function Set-ExplorerContextMenuEntry {
    param(
        [string]$RelativeKey,
        [string]$PathToken
    )

    $key = Join-Path $Script:RegistryClassesRoot $RelativeKey
    $commandKey = Join-Path $key 'command'
    New-Item -Path $commandKey -Force | Out-Null
    Set-Item -Path $key -Value (Get-MuiString -Name 'ShellExplorerOpenHereVerb')
    Set-ItemProperty -Path $key -Name 'MUIVerb' -Value (Get-MuiString -Name 'ShellExplorerOpenHereVerb')
    Set-ItemProperty -Path $key -Name 'Icon' -Value (Get-IntegrationIconRegistryValue)
    Set-Item -Path $commandKey -Value (Get-ZshOpenHereCommand -ExplorerPathToken $PathToken)
}

function New-ExplorerContextMenu {
    Set-ExplorerContextMenuEntry -RelativeKey "Directory\Background\shell\$Script:ExplorerContextMenuKeyName" -PathToken '%V'
    Set-ExplorerContextMenuEntry -RelativeKey "Directory\shell\$Script:ExplorerContextMenuKeyName" -PathToken '%1'
    Set-ExplorerContextMenuEntry -RelativeKey "Drive\shell\$Script:ExplorerContextMenuKeyName" -PathToken '%1'
    Write-InstallerEvent -Type log -Phase 'explorer' -Percent -1 -Message 'Created Explorer context menu entries for Zsh Prompt.'
}

function Remove-RegistryClassesKey {
    param([string]$RelativeKey)

    if ($RelativeKey -notmatch [regex]::Escape($Script:ExplorerContextMenuKeyName) -and
        $RelativeKey -notmatch [regex]::Escape($Script:ShAssociationKeyName)) {
        Stop-WithMessage "Refusing to remove unexpected registry key: $RelativeKey."
    }

    $key = Join-Path $Script:RegistryClassesRoot $RelativeKey
    if (Test-Path -LiteralPath $key) {
        Remove-Item -LiteralPath $key -Recurse -Force
        Write-InstallerEvent -Type log -Phase 'registry' -Percent -1 -Message "Removed registry key $key."
    }
}

function Remove-ExplorerContextMenu {
    Remove-RegistryClassesKey -RelativeKey "Directory\Background\shell\$Script:ExplorerContextMenuKeyName"
    Remove-RegistryClassesKey -RelativeKey "Directory\shell\$Script:ExplorerContextMenuKeyName"
    Remove-RegistryClassesKey -RelativeKey "Drive\shell\$Script:ExplorerContextMenuKeyName"
}

function Test-ExplorerContextMenuConfigured {
    $key = Join-Path $Script:RegistryClassesRoot "Directory\Background\shell\$Script:ExplorerContextMenuKeyName"
    return (Test-Path -LiteralPath $key)
}

function New-RunShWithZshWrapper {
    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot
    Set-MachineDataDirectoryAcl -Path $Script:ShimRoot

    $content = @(
        '@echo off',
        'setlocal',
        ('set "MSYS2_ROOT={0}"' -f $Script:Msys2OptRoot),
        'if "%~1"=="" (',
        '  echo Usage: run-sh-with-zsh.cmd script.sh [arguments...] 1>&2',
        '  exit /b 2',
        ')',
        'if not exist "%MSYS2_ROOT%\msys2_shell.cmd" (',
        '  echo Missing MSYS2 launcher: "%MSYS2_ROOT%\msys2_shell.cmd" 1>&2',
        '  exit /b 1',
        ')',
        'set "SCRIPT_PATH=%~1"',
        'shift /1',
        ('call "%MSYS2_ROOT%\msys2_shell.cmd" -defterm -no-start -use-full-path -{0} -shell zsh "%SCRIPT_PATH%" %*' -f $Script:Msys2Environment),
        'exit /b %ERRORLEVEL%',
        ''
    )

    [System.IO.File]::WriteAllLines($Script:RunShWithZshPath, $content, $Script:Utf8NoBom)
}

function New-ShAssociation {
    New-RunShWithZshWrapper
    $key = Join-Path $Script:RegistryClassesRoot "SystemFileAssociations\.sh\shell\$Script:ShAssociationKeyName"
    $commandKey = Join-Path $key 'command'
    New-Item -Path $commandKey -Force | Out-Null
    Set-Item -Path $key -Value (Get-MuiString -Name 'ShellShRunWithZshVerb')
    Set-ItemProperty -Path $key -Name 'MUIVerb' -Value (Get-MuiString -Name 'ShellShRunWithZshVerb')
    Set-ItemProperty -Path $key -Name 'Icon' -Value (Get-IntegrationIconRegistryValue)
    Set-Item -Path $commandKey -Value ('"{0}" "%1"' -f $Script:RunShWithZshPath)
    Write-InstallerEvent -Type log -Phase 'association' -Percent -1 -Message 'Created .sh Run with Zsh association.'
}

function Remove-ShAssociation {
    Remove-RegistryClassesKey -RelativeKey "SystemFileAssociations\.sh\shell\$Script:ShAssociationKeyName"
    if (Test-Path -LiteralPath $Script:RunShWithZshPath) {
        Assert-SafeProductDataPath $Script:RunShWithZshPath
        Remove-Item -LiteralPath $Script:RunShWithZshPath -Force
        Write-InstallerEvent -Type log -Phase 'association' -Percent -1 -Message "Removed $Script:RunShWithZshPath."
    }
}

function Test-ShAssociationConfigured {
    $key = Join-Path $Script:RegistryClassesRoot "SystemFileAssociations\.sh\shell\$Script:ShAssociationKeyName"
    return ((Test-Path -LiteralPath $key) -and (Test-Path -LiteralPath $Script:RunShWithZshPath))
}

function Assert-SafeWindowsTerminalFragmentPath {
    param([string]$Path)

    $pathFull = Normalize-PathText $Path
    $rootFull = Normalize-PathText $Script:WindowsTerminalFragmentRoot
    if (-not $pathFull -or -not $rootFull -or -not $pathFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-WithMessage "Refusing to touch unexpected Windows Terminal fragment path: $Path."
    }
}

function Convert-GuidToNetworkBytes {
    param([Guid]$Guid)

    $bytes = $Guid.ToByteArray()
    return [byte[]]@(
        $bytes[3], $bytes[2], $bytes[1], $bytes[0],
        $bytes[5], $bytes[4],
        $bytes[7], $bytes[6],
        $bytes[8], $bytes[9], $bytes[10], $bytes[11], $bytes[12], $bytes[13], $bytes[14], $bytes[15]
    )
}

function Convert-NetworkBytesToGuid {
    param([byte[]]$Bytes)

    if ($Bytes.Count -ne 16) {
        throw 'A GUID requires exactly 16 bytes.'
    }

    $guidBytes = [byte[]]@(
        $Bytes[3], $Bytes[2], $Bytes[1], $Bytes[0],
        $Bytes[5], $Bytes[4],
        $Bytes[7], $Bytes[6],
        $Bytes[8], $Bytes[9], $Bytes[10], $Bytes[11], $Bytes[12], $Bytes[13], $Bytes[14], $Bytes[15]
    )
    return [Guid]::new($guidBytes)
}

function New-NameBasedGuidV5 {
    param(
        [Guid]$Namespace,
        [string]$Name
    )

    $namespaceBytes = Convert-GuidToNetworkBytes $Namespace
    $nameBytes = [System.Text.Encoding]::Unicode.GetBytes($Name)
    $inputBytes = New-Object byte[] ($namespaceBytes.Length + $nameBytes.Length)
    [Array]::Copy($namespaceBytes, 0, $inputBytes, 0, $namespaceBytes.Length)
    [Array]::Copy($nameBytes, 0, $inputBytes, $namespaceBytes.Length, $nameBytes.Length)

    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try {
        $hash = $sha1.ComputeHash($inputBytes)
    } finally {
        $sha1.Dispose()
    }

    $guidBytes = New-Object byte[] 16
    [Array]::Copy($hash, 0, $guidBytes, 0, 16)
    $guidBytes[6] = [byte](($guidBytes[6] -band 0x0f) -bor 0x50)
    $guidBytes[8] = [byte](($guidBytes[8] -band 0x3f) -bor 0x80)
    return Convert-NetworkBytesToGuid $guidBytes
}

function Get-WindowsTerminalProfileGuid {
    param([string]$ProfileName = $Script:WindowsTerminalProfileName)

    $appNamespace = New-NameBasedGuidV5 -Namespace $Script:WindowsTerminalFragmentNamespaceGuid -Name 'WindowsZshInstaller'
    $profileGuid = New-NameBasedGuidV5 -Namespace $appNamespace -Name $ProfileName
    return "{0}" -f $profileGuid.ToString('B')
}

function Get-WindowsTerminalCommandLine {
    param([string]$Environment = $Script:Msys2Environment)

    $launcher = Get-Msys2OptLauncherPath
    return "$launcher -defterm -here -no-start -use-full-path -$Environment -shell zsh"
}

function Get-WindowsTerminalIconPath {
    return Get-Msys2IntegrationIconPath
}

function Copy-WindowsTerminalFragmentIcon {
    $sourceIconPath = Get-WindowsTerminalIconPath
    if (-not $sourceIconPath) {
        return $null
    }

    Assert-SafeWindowsTerminalFragmentPath $Script:WindowsTerminalFragmentIconPath
    Copy-Item -LiteralPath $sourceIconPath -Destination $Script:WindowsTerminalFragmentIconPath -Force
    return 'msys2.ico'
}

function New-WindowsTerminalProfileFragment {
    Assert-Msys2LauncherForIntegration | Out-Null
    Set-WindowsTerminalFragmentDirectoryAcl -Path $Script:WindowsTerminalFragmentRoot

    $iconPath = Copy-WindowsTerminalFragmentIcon
    $profiles = [System.Collections.ArrayList]::new()

    $profileSpecs = [System.Collections.ArrayList]::new()
    [void]$profileSpecs.Add([pscustomobject]@{
        Name = $Script:WindowsTerminalProfileName
        Environment = $Script:Msys2Environment
    })
    foreach ($name in @(Get-SelectedEnvironmentProfileNames)) {
        $definition = Get-EnvironmentProfileDefinition -Name $name
        [void]$profileSpecs.Add([pscustomobject]@{
            Name = $definition.ProfileName
            Environment = $definition.ShellArg
        })
    }

    foreach ($spec in @($profileSpecs.ToArray())) {
        $profile = [ordered]@{
            guid = Get-WindowsTerminalProfileGuid -ProfileName $spec.Name
            name = $spec.Name
            commandline = Get-WindowsTerminalCommandLine -Environment $spec.Environment
            startingDirectory = '%USERPROFILE%'
            hidden = $false
            suppressApplicationTitle = $false
        }
        if ($iconPath) {
            $profile['icon'] = $iconPath
        }
        [void]$profiles.Add($profile)
    }

    $fragment = [ordered]@{
        profiles = @($profiles.ToArray())
    }

    $json = ($fragment | ConvertTo-Json -Depth 6)
    if (Test-Path -LiteralPath $Script:WindowsTerminalFragmentPath) {
        Assert-SafeWindowsTerminalFragmentPath $Script:WindowsTerminalFragmentPath
        Remove-Item -LiteralPath $Script:WindowsTerminalFragmentPath -Force
    }
    [System.IO.File]::WriteAllText($Script:WindowsTerminalFragmentPath, ($json + [Environment]::NewLine), $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message "Created Windows Terminal fragment $Script:WindowsTerminalFragmentPath."
}

function Remove-WindowsTerminalProfileFragment {
    if (Test-Path -LiteralPath $Script:WindowsTerminalFragmentPath) {
        Assert-SafeWindowsTerminalFragmentPath $Script:WindowsTerminalFragmentPath
        Remove-Item -LiteralPath $Script:WindowsTerminalFragmentPath -Force
        Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message "Removed Windows Terminal fragment $Script:WindowsTerminalFragmentPath."
    }
    if (Test-Path -LiteralPath $Script:WindowsTerminalFragmentIconPath) {
        Assert-SafeWindowsTerminalFragmentPath $Script:WindowsTerminalFragmentIconPath
        Remove-Item -LiteralPath $Script:WindowsTerminalFragmentIconPath -Force
        Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message "Removed Windows Terminal fragment icon $Script:WindowsTerminalFragmentIconPath."
    }

    if (Test-Path -LiteralPath $Script:WindowsTerminalFragmentRoot) {
        Assert-SafeWindowsTerminalFragmentPath (Join-Path $Script:WindowsTerminalFragmentRoot 'sentinel')
        $children = @(Get-ChildItem -LiteralPath $Script:WindowsTerminalFragmentRoot -Force -ErrorAction SilentlyContinue)
        if ($children.Count -eq 0) {
            Remove-Item -LiteralPath $Script:WindowsTerminalFragmentRoot -Force
        }
    }
}

function Test-WindowsTerminalProfileConfigured {
    return (Test-Path -LiteralPath $Script:WindowsTerminalFragmentPath)
}

function Get-InstallState {
    if (-not (Test-Path -LiteralPath $Script:InstallStatePath)) {
        return $null
    }

    try {
        return (Get-Content -LiteralPath $Script:InstallStatePath -Raw | ConvertFrom-Json)
    } catch {
        Write-InstallerEvent -Type warning -Phase 'state' -Percent -1 -Message "Could not read install state: $Script:InstallStatePath."
        return $null
    }
}

function Get-MsiSessionState {
    if (-not (Test-Path -LiteralPath $Script:MsiSessionStatePath)) {
        return $null
    }

    try {
        return (Get-Content -LiteralPath $Script:MsiSessionStatePath -Raw | ConvertFrom-Json)
    } catch {
        Write-InstallerEvent -Type warning -Phase 'state' -Percent -1 -Message "Could not read MSI session state: $Script:MsiSessionStatePath."
        return $null
    }
}

function Write-MsiSessionState {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('fresh', 'adopt')]
        [string]$Mode,
        [string]$Reason
    )

    if (-not $MsiManaged) {
        return
    }

    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot
    $state = [ordered]@{
        schemaVersion = 1
        mode = $Mode
        reason = $Reason
        installerVersion = $Script:InstallerVersion
        msys2Root = $Script:Msys2Root
        updatedAt = [DateTimeOffset]::Now.ToString('o')
    }

    [System.IO.File]::WriteAllText($Script:MsiSessionStatePath, (($state | ConvertTo-Json -Depth 4) + [Environment]::NewLine), $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'state' -Percent -1 -Message "Recorded MSI session mode '$Mode' at $Script:MsiSessionStatePath."
}

function Clear-MsiSessionState {
    if (Test-Path -LiteralPath $Script:MsiSessionStatePath) {
        Assert-SafeProductDataPath $Script:MsiSessionStatePath
        Remove-Item -LiteralPath $Script:MsiSessionStatePath -Force
        Write-InstallerEvent -Type log -Phase 'state' -Percent -1 -Message "Removed stale MSI session state $Script:MsiSessionStatePath."
    }
}

function Test-MsiSessionMode {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('fresh', 'adopt')]
        [string]$Mode
    )

    if (-not $MsiManaged) {
        return $false
    }

    $state = Get-MsiSessionState
    if (-not $state -or -not $state.PSObject.Properties['mode']) {
        return $false
    }

    return ([string]$state.mode -eq $Mode)
}

function Test-MsiSessionAdopted {
    return (Test-MsiSessionMode -Mode 'adopt')
}

function Get-MsiRegistrationEntries {
    $entries = [System.Collections.ArrayList]::new()

    foreach ($root in $Script:MsiUninstallRegistryRoots) {
        if (-not (Test-Path -LiteralPath $root)) {
            continue
        }

        $children = @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)
        foreach ($child in $children) {
            try {
                $item = Get-ItemProperty -LiteralPath $child.PSPath -ErrorAction Stop
            } catch {
                continue
            }

            $displayNameProperty = $item.PSObject.Properties['DisplayName']
            $displayName = if ($displayNameProperty) { [string]$displayNameProperty.Value } else { $null }
            if ($displayName -ne $Script:ProductName) {
                continue
            }

            $displayVersionProperty = $item.PSObject.Properties['DisplayVersion']
            $publisherProperty = $item.PSObject.Properties['Publisher']
            $installLocationProperty = $item.PSObject.Properties['InstallLocation']
            $uninstallStringProperty = $item.PSObject.Properties['UninstallString']
            $windowsInstallerProperty = $item.PSObject.Properties['WindowsInstaller']

            $displayVersion = if ($displayVersionProperty) { [string]$displayVersionProperty.Value } else { $null }
            $publisher = if ($publisherProperty) { [string]$publisherProperty.Value } else { $null }
            $installLocation = if ($installLocationProperty) { [string]$installLocationProperty.Value } else { $null }
            $uninstallString = if ($uninstallStringProperty) { [string]$uninstallStringProperty.Value } else { $null }

            $isWindowsInstaller = $false
            if ($windowsInstallerProperty -and [int]$windowsInstallerProperty.Value -eq 1) {
                $isWindowsInstaller = $true
            }
            if ($uninstallString -match '(?i)msiexec(\.exe)?') {
                $isWindowsInstaller = $true
            }

            if (-not $isWindowsInstaller) {
                continue
            }

            [void]$entries.Add([pscustomobject]@{
                ProductCode = $child.PSChildName
                DisplayName = $displayName
                DisplayVersion = $displayVersion
                Publisher = $publisher
                InstallLocation = $installLocation
                UninstallString = $uninstallString
                RegistryPath = $child.Name
            })
        }
    }

    return $entries.ToArray()
}

function Get-MsiOwnershipStatus {
    $entries = @(Get-MsiRegistrationEntries)
    return [pscustomobject]@{
        IsRegistered = ($entries.Count -gt 0)
        RegistrationCount = $entries.Count
        Entries = $entries
    }
}

function Assert-MsiSharedIdentityCompatible {
    param([string]$RequestedAction)

    $status = Get-MsiOwnershipStatus
    if ($status.RegistrationCount -gt 1) {
        $productCodes = @($status.Entries | ForEach-Object { $_.ProductCode }) -join ', '
        if ($MsiManaged) {
            Write-InstallerEvent -Type warning -Phase $RequestedAction -Percent -1 -Message "Multiple existing MSI registrations for $Script:ProductName were found while preparing '$RequestedAction': $productCodes. Continuing because this action is running inside an MSI transaction."
        } else {
            Stop-WithMessage "Multiple MSI registrations for $Script:ProductName were found while preparing '$RequestedAction': $productCodes. Repair the duplicate Windows Installer registrations before using the script maintenance entry points."
        }
    }

    $state = Get-InstallState
    if ($state) {
        if ($state.PSObject.Properties['productName'] -and $state.productName -and [string]$state.productName -ne $Script:ProductName) {
            Stop-WithMessage "Existing install state belongs to a different product: $($state.productName). Refusing '$RequestedAction'."
        }

        if ($state.PSObject.Properties['msys2Root'] -and $state.msys2Root) {
            $stateRoot = Normalize-PathText ([string]$state.msys2Root)
            $expectedRoot = Normalize-PathText $Script:Msys2Root
            if ($stateRoot -and $expectedRoot -and $stateRoot -ne $expectedRoot) {
                Stop-WithMessage "Existing install state points to $($state.msys2Root), but this script expects $Script:Msys2Root. Refusing '$RequestedAction' to avoid cross-root maintenance."
            }
        }
    }

    if ($status.IsRegistered) {
        $version = $status.Entries[0].DisplayVersion
        if (-not $version) {
            $version = $status.Entries[0].ProductCode
        }
        Write-InstallerEvent -Type log -Phase $RequestedAction -Percent -1 -Message "$Script:ProductName is MSI-registered ($version). The script is allowed to maintain the shared product state."
    }
}

function Get-LocalMsiPackagePath {
    $exactName = "WindowsZshInstaller-$Script:InstallerVersion.msi"
    $candidateRoots = @(
        $Script:ScriptRoot,
        (Join-Path $Script:ScriptRoot 'out')
    )

    $parent = Split-Path -Parent $Script:ScriptRoot
    if ($parent) {
        $candidateRoots += (Join-Path $parent 'out')
    }

    foreach ($root in @($candidateRoots | Select-Object -Unique)) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) {
            continue
        }

        $exactPath = Join-Path $root $exactName
        if (Test-Path -LiteralPath $exactPath) {
            return (Get-Item -LiteralPath $exactPath).FullName
        }
    }

    foreach ($root in @($candidateRoots | Select-Object -Unique)) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) {
            continue
        }

        $candidate = Get-ChildItem -LiteralPath $root -Filter 'WindowsZshInstaller-*.msi' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
        if ($candidate) {
            return $candidate.FullName
        }
    }

    return $null
}

function Get-MsiAddLocalFeatureValue {
    $features = [System.Collections.ArrayList]::new()
    [void]$features.Add('CoreFeature')

    $hasWindowsIntegration = $false
    if (Test-ZshShimConfigured) {
        $hasWindowsIntegration = $true
        [void]$features.Add('CmdShimFeature')
    }
    if (Test-WindowsTerminalProfileConfigured) {
        $hasWindowsIntegration = $true
        [void]$features.Add('WindowsTerminalFeature')
    }
    if (Test-ExplorerContextMenuConfigured) {
        $hasWindowsIntegration = $true
        [void]$features.Add('ExplorerContextMenuFeature')
    }
    if (Test-ShAssociationConfigured) {
        $hasWindowsIntegration = $true
        [void]$features.Add('ShAssociationFeature')
    }
    if ($hasWindowsIntegration) {
        [void]$features.Add('WindowsIntegrationsFeature')
    }

    $selectedProfiles = @(Get-SelectedEnvironmentProfileNames)
    if ($selectedProfiles.Count -gt 0) {
        [void]$features.Add('EnvironmentProfilesFeature')
        foreach ($profile in $selectedProfiles) {
            switch ($profile) {
                'msys' { [void]$features.Add('EnvMsysFeature') }
                'mingw32' { [void]$features.Add('EnvMingw32Feature') }
                'mingw64' { [void]$features.Add('EnvMingw64Feature') }
                'clang64' { [void]$features.Add('EnvClang64Feature') }
                'clangarm64' { [void]$features.Add('EnvClangArm64Feature') }
            }
        }
    }

    $selectedTools = @(Get-SelectedCommonToolNames)
    if ($selectedTools.Count -gt 0) {
        [void]$features.Add('CommonToolsFeature')
        foreach ($tool in $selectedTools) {
            switch ($tool) {
                'git' { [void]$features.Add('CommonGitFeature') }
                'openssh' { [void]$features.Add('CommonOpenSshFeature') }
            }
        }
    }

    return ((@($features.ToArray()) | Select-Object -Unique) -join ',')
}

function Sync-MsiRegistrationAfterScriptMaintenance {
    param([string]$Reason)

    if ($MsiManaged) {
        return
    }

    $status = Get-MsiOwnershipStatus
    if ($status.IsRegistered) {
        $versions = @($status.Entries | ForEach-Object { $_.DisplayVersion } | Where-Object { $_ } | Select-Object -Unique)
        $needsMsiRefresh = ($versions.Count -eq 0 -or ($versions -notcontains $Script:InstallerVersion))
        if (-not $needsMsiRefresh) {
            Write-InstallerEvent -Type log -Phase 'msi' -Percent -1 -Message "$Script:ProductName is already registered with Windows Installer version $Script:InstallerVersion; leaving MSI registration in place after script $Reason."
            return
        }

        $msiPathForRefresh = Get-LocalMsiPackagePath
        if (-not $msiPathForRefresh) {
            $versionText = if ($versions.Count -gt 0) { ($versions -join ', ') } else { 'unknown' }
            Write-InstallerEvent -Type warning -Phase 'msi' -Percent -1 -Message "$Script:ProductName is already MSI-registered, but no local MSI package was found to refresh registration from version $versionText to $Script:InstallerVersion after script $Reason."
            return
        }

        $addLocalForRefresh = Get-MsiAddLocalFeatureValue
        $refreshArguments = @('/i', $msiPathForRefresh, '/qn', '/norestart', 'WZI_ADOPT_EXISTING=1')
        if ($addLocalForRefresh) {
            $refreshArguments += "ADDLOCAL=$addLocalForRefresh"
        }

        Write-InstallerEvent -Type log -Phase 'msi' -Percent -1 -Message "Refreshing Windows Installer registration using $msiPathForRefresh in adopt/register-existing mode."
        Invoke-LoggedProcess -FilePath 'msiexec.exe' -Arguments $refreshArguments -Phase 'msi'
        return
    }

    $msiPath = Get-LocalMsiPackagePath
    if (-not $msiPath) {
        Write-InstallerEvent -Type warning -Phase 'msi' -Percent -1 -Message "No local WindowsZshInstaller MSI package was found near $Script:ScriptRoot. Script $Reason completed, but Windows Apps & Features registration could not be created."
        return
    }

    $addLocal = Get-MsiAddLocalFeatureValue
    $arguments = @('/i', $msiPath, '/qn', '/norestart', 'WZI_ADOPT_EXISTING=1')
    if ($addLocal) {
        $arguments += "ADDLOCAL=$addLocal"
    }

    Write-InstallerEvent -Type log -Phase 'msi' -Percent -1 -Message "Registering Windows Installer product using $msiPath in adopt/register-existing mode."
    Invoke-LoggedProcess -FilePath 'msiexec.exe' -Arguments $arguments -Phase 'msi'
}

function Remove-MsiRegistrationAfterScriptClean {
    if ($MsiManaged) {
        return
    }

    $status = Get-MsiOwnershipStatus
    if (-not $status.IsRegistered) {
        Write-InstallerEvent -Type log -Phase 'msi' -Percent -1 -Message 'No Windows Installer product registration found to remove after script clean.'
        return
    }

    foreach ($entry in @($status.Entries)) {
        if ($entry.ProductCode -notmatch '^\{[0-9A-Fa-f-]{36}\}$') {
            Write-InstallerEvent -Type warning -Phase 'msi' -Percent -1 -Message "Skipping MSI unregister for unexpected product code: $($entry.ProductCode)."
            continue
        }

        Write-InstallerEvent -Type log -Phase 'msi' -Percent -1 -Message "Removing Windows Installer registration $($entry.ProductCode) after script clean."
        Invoke-LoggedProcess -FilePath 'msiexec.exe' -Arguments @('/x', $entry.ProductCode, '/qn', '/norestart', 'WZI_SKIP_CLEAN=1') -Phase 'msi'
    }
}

function Write-InstallState {
    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot

    $existing = Get-InstallState
    $installedAt = [DateTimeOffset]::Now.ToString('o')
    if ($existing -and $existing.PSObject.Properties['installedAt'] -and $existing.installedAt) {
        $installedAt = [string]$existing.installedAt
    }

    $msiRegistered = (Get-MsiOwnershipStatus).IsRegistered
    $state = [ordered]@{
        schemaVersion = 1
        productName = $Script:ProductName
        installedVersion = $Script:InstallerVersion
        owner = if ($MsiManaged -or $msiRegistered) { 'msi' } else { 'script' }
        managedByMsi = [bool]($MsiManaged -or $msiRegistered)
        installedAt = $installedAt
        updatedAt = [DateTimeOffset]::Now.ToString('o')
        msys2Release = $Script:Msys2Release
        msys2Environment = $Script:Msys2Environment
        msys2Root = $Script:Msys2Root
        msys2OptRoot = $Script:Msys2OptRoot
        optionalFeatures = [ordered]@{
            commandShim = Test-ZshShimConfigured
            windowsTerminalProfile = Test-WindowsTerminalProfileConfigured
            explorerContextMenu = Test-ExplorerContextMenuConfigured
            shAssociation = Test-ShAssociationConfigured
            environmentProfiles = Get-EnvironmentProfileSelectionForState
            commonTools = Get-CommonToolSelectionForState
        }
    }

    [System.IO.File]::WriteAllText($Script:InstallStatePath, (($state | ConvertTo-Json -Depth 6) + [Environment]::NewLine), $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'state' -Percent -1 -Message "Wrote install state $Script:InstallStatePath."
}

function Remove-InstallState {
    if (Test-Path -LiteralPath $Script:InstallStatePath) {
        Assert-SafeProductDataPath $Script:InstallStatePath
        Remove-Item -LiteralPath $Script:InstallStatePath -Force
        Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $Script:InstallStatePath."
    }
    Clear-MsiSessionState
}

function Assert-Msys2RootAbsent {
    if (Test-Path -LiteralPath $Script:Msys2Root) {
        Stop-WithMessage "$Script:Msys2Root already exists. Use restore to rebuild it."
    }
}

function Test-CompatibleExistingMsys2Root {
    if (-not (Test-Path -LiteralPath $Script:Msys2Root)) {
        return $false
    }

    $requiredPaths = @(
        (Join-Path $Script:Msys2Root 'msys2_shell.cmd'),
        (Join-Path $Script:Msys2Root 'usr\bin\bash.exe'),
        (Join-Path $Script:Msys2Root 'usr\bin\zsh.exe')
    )

    foreach ($path in $requiredPaths) {
        if (-not (Test-Path -LiteralPath $path)) {
            return $false
        }
    }

    return $true
}

function Assert-MsiCanAdoptExistingMsys2Root {
    if (-not (Test-Path -LiteralPath $Script:Msys2Root)) {
        return $false
    }

    if (Test-CompatibleExistingMsys2Root) {
        return $true
    }

    Stop-WithMessage "An existing $Script:Msys2Root directory is present, but it does not look like a compatible MSYS2 root for $Script:ProductName to adopt. Remove it manually or run restore from the owning installer before installing the MSI."
}

function Get-Msys2ExtractedRoot {
    return (Join-Path $Script:Msys2ExtractParent $Script:InstallStrategy.Msys2ExtractedDirectoryName)
}

function Get-LegacyMsys2ExtractedRoot {
    return (Join-Path $Script:ProgramFilesFolders.Native $Script:InstallStrategy.Msys2ExtractedDirectoryName)
}

function Remove-StaleMsys2ExtractedRoot {
    $extractedRoots = @((Get-Msys2ExtractedRoot), (Get-LegacyMsys2ExtractedRoot)) | Select-Object -Unique
    foreach ($extractedRoot in $extractedRoots) {
        if (-not (Test-Path -LiteralPath $extractedRoot)) {
            continue
        }

        Assert-SafeMsys2ExtractedRoot -Path $extractedRoot
        Assert-ManagedDeletionPathNotInUse -Path $extractedRoot -Description 'The temporary MSYS2 extraction root'
        Remove-Item -LiteralPath $extractedRoot -Recurse -Force
        Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed stale temporary MSYS2 extraction root $extractedRoot."
    }
}

function Get-Msys2BashPath {
    return (Join-Path $Script:Msys2Root 'usr\bin\bash.exe')
}

function Assert-Msys2BashAvailable {
    $bash = Get-Msys2BashPath
    if (-not (Test-Path -LiteralPath $bash)) {
        Stop-WithMessage "MSYS2 bash was not found after installation: $bash."
    }
    return $bash
}

function Expand-Msys2Payload {
    Assert-Msys2RootAbsent
    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot
    New-Item -ItemType Directory -Force -Path $Script:Msys2ExtractParent | Out-Null
    Remove-StaleMsys2ExtractedRoot

    $payload = Get-Msys2Payload
    $extractParent = $Script:Msys2ExtractParent
    $extractedRoot = Get-Msys2ExtractedRoot

    Invoke-LoggedProcess -FilePath $payload -Arguments @('-y', "-o$extractParent") -Phase 'msys2'

    $extractedBash = Join-Path $extractedRoot 'usr\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $extractedBash)) {
        Stop-WithMessage "MSYS2 bash was not found after extraction: $extractedBash."
    }

    Move-Item -LiteralPath $extractedRoot -Destination $Script:Msys2Root
    Write-InstallerEvent -Type log -Phase 'msys2' -Percent -1 -Message "Moved $extractedRoot to $Script:Msys2Root."

    [void](Assert-Msys2BashAvailable)
}

function Initialize-Msys2RuntimeConfig {
    [void](Assert-Msys2BashAvailable)
    Set-DbHomeWindows
    Set-UserRuntimeMounts
    Set-Msys2InternalCommandShims
}

function Invoke-Msys2FirstRun {
    if (Test-MsiSessionAdopted) {
        Write-InstallerEvent -Type log -Phase 'msys2' -Percent -1 -Message 'Skipping MSYS2 first-time setup because this MSI session adopted an existing MSYS2 root.'
        return
    }

    $bash = Assert-Msys2BashAvailable
    Invoke-LoggedProcess -FilePath $bash -Arguments @('--login', '-c', 'exit') -Phase 'msys2'
}

function Update-Msys2CorePackages {
    if (Test-MsiSessionAdopted) {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'Skipping MSYS2 core package update because this MSI session adopted an existing MSYS2 root.'
        return
    }

    $bash = Assert-Msys2BashAvailable
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -Syuu --noconfirm') -Phase 'packages'
}

function Update-Msys2Packages {
    if (Test-MsiSessionAdopted) {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'Skipping MSYS2 package update because this MSI session adopted an existing MSYS2 root.'
        return
    }

    $bash = Assert-Msys2BashAvailable
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -Syuu --noconfirm') -Phase 'packages'
}

function Install-ZshPackage {
    if (Test-MsiSessionAdopted) {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'Skipping zsh package installation because this MSI session adopted an existing MSYS2 root.'
        return
    }

    $bash = Assert-Msys2BashAvailable
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -S --needed --noconfirm zsh') -Phase 'packages'
}

function Clear-Msys2PackageCache {
    if (Test-MsiSessionAdopted) {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'Skipping MSYS2 package cache cleanup because this MSI session adopted an existing MSYS2 root.'
        return
    }

    $bash = Assert-Msys2BashAvailable
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -Scc --noconfirm') -Phase 'packages'
}

function Install-Msys2 {
    Assert-Msys2RootAbsent
    [void](Get-Msys2Payload)
    Expand-Msys2Payload
    Initialize-Msys2RuntimeConfig
    Invoke-Msys2FirstRun
    Update-Msys2CorePackages
    Update-Msys2Packages
    Install-ZshPackage
    Clear-Msys2PackageCache
}

function Remove-Msys2 {
    Assert-SafeMsys2Root

    if (-not (Test-Path -LiteralPath $Script:Msys2Root)) {
        Remove-StaleMsys2ExtractedRoot
        return
    }

    Assert-ManagedDeletionPathNotInUse -Path $Script:Msys2Root -Description 'The MSYS2 root'

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Remove-Item -LiteralPath $Script:Msys2Root -Recurse -Force
            Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $Script:Msys2Root."
            Remove-StaleMsys2ExtractedRoot
            return
        } catch {
            if ($attempt -eq 3) {
                Stop-WithMessage "Failed to remove $Script:Msys2Root. Close all Zsh Prompt, MSYS2, pacman, bash, and zsh sessions, then run uninstall again. Last error: $($_.Exception.Message)"
            }
            Start-Sleep -Seconds 1
        }
    }
}

function Assert-Msys2Installed {
    $requiredPaths = @(
        $Script:Msys2Root,
        (Join-Path $Script:Msys2Root 'msys2_shell.cmd'),
        (Join-Path $Script:Msys2Root 'usr\bin\bash.exe'),
        (Join-Path $Script:Msys2Root 'usr\bin\zsh.exe'),
        (Join-Path $Script:Msys2Root 'etc\nsswitch.conf'),
        (Join-Path $Script:Msys2Root 'etc\fstab')
    )

    foreach ($path in $requiredPaths) {
        if (-not (Test-Path -LiteralPath $path)) {
            Stop-WithMessage "MSYS2 is not ready for repair. Missing: $path. Run install or restore first."
        }
    }
}

function Invoke-InstallPhase {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    switch ($Name) {
        'prepare-opt' {
            Invoke-Step -Phase 'opt' -Percent 10 -Message 'Preparing C:\opt compatibility layout.' -Block {
                if ($MsiManaged) {
                    Clear-MsiSessionState
                    Write-MsiSessionState -Mode 'fresh' -Reason 'prepare-opt'
                }
                Ensure-OptLayout
            }
        }
        'download-msys2' {
            Invoke-Step -Phase 'download' -Percent 20 -Message 'Downloading MSYS2.' -Block {
                if ($MsiManaged -and (Assert-MsiCanAdoptExistingMsys2Root)) {
                    Write-MsiSessionState -Mode 'adopt' -Reason 'download-msys2'
                    Write-InstallerEvent -Type log -Phase 'download' -Percent -1 -Message "Existing compatible MSYS2 root found at $Script:Msys2Root; MSI will adopt and repair it without downloading a new payload."
                    return
                }
                Write-MsiSessionState -Mode 'fresh' -Reason 'download-msys2'
                [void](Get-Msys2Payload)
            }
        }
        'extract-msys2' {
            Invoke-Step -Phase 'msys2' -Percent 30 -Message 'Extracting MSYS2.' -Block {
                if (Test-MsiSessionAdopted) {
                    Write-InstallerEvent -Type log -Phase 'msys2' -Percent -1 -Message "Skipping MSYS2 extraction because this MSI session is adopting $Script:Msys2Root."
                    return
                }
                if ($MsiManaged -and (Assert-MsiCanAdoptExistingMsys2Root)) {
                    Write-MsiSessionState -Mode 'adopt' -Reason 'extract-msys2'
                    Write-InstallerEvent -Type log -Phase 'msys2' -Percent -1 -Message "Adopting existing compatible MSYS2 root at $Script:Msys2Root."
                    return
                }
                Write-MsiSessionState -Mode 'fresh' -Reason 'extract-msys2'
                Expand-Msys2Payload
            }
        }
        'configure-msys2-runtime' {
            Invoke-Step -Phase 'config' -Percent 42 -Message 'Configuring MSYS2 runtime paths.' -Block { Initialize-Msys2RuntimeConfig }
        }
        'first-run-msys2' {
            Invoke-Step -Phase 'msys2' -Percent 50 -Message 'Running MSYS2 first-time setup.' -Block { Invoke-Msys2FirstRun }
        }
        'update-msys2-core' {
            Invoke-Step -Phase 'packages' -Percent 58 -Message 'Updating MSYS2 core packages.' -Block { Update-Msys2CorePackages }
        }
        'update-msys2-packages' {
            Invoke-Step -Phase 'packages' -Percent 66 -Message 'Updating MSYS2 packages.' -Block { Update-Msys2Packages }
        }
        'install-zsh' {
            Invoke-Step -Phase 'packages' -Percent 74 -Message 'Installing zsh.' -Block { Install-ZshPackage }
        }
        'clean-package-cache' {
            Invoke-Step -Phase 'packages' -Percent 82 -Message 'Cleaning MSYS2 package cache.' -Block { Clear-Msys2PackageCache }
        }
        'configure-zsh' {
            Invoke-Step -Phase 'config' -Percent 86 -Message 'Configuring zsh defaults.' -Block { Set-GlobalZshDefaults }
        }
        'create-shortcut' {
            Invoke-Step -Phase 'shortcut' -Percent 90 -Message 'Creating All Users Zsh Prompt shortcut.' -Block { New-ZshShortcut }
        }
        'write-state' {
            Invoke-Step -Phase 'state' -Percent 98 -Message 'Writing installed-version state.' -Block { Write-InstallState }
        }
        default {
            Stop-WithMessage "Unknown install phase: $Name."
        }
    }
}

function Invoke-Install {
    Write-InstallerEvent -Type start -Phase 'install' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion install started."
    Assert-MsiSharedIdentityCompatible -RequestedAction 'install'
    Restart-ElevatedIfNeeded
    Assert-CommonToolRequestIsConsistent
    Assert-EnvironmentProfileRequestIsConsistent
    if ($RemoveCommandShim -or
        $RemoveWindowsTerminalProfile -or
        $RemoveExplorerContextMenu -or
        $RemoveShAssociation -or
        @($RemoveEnvironmentProfile).Count -gt 0 -or
        @($RemoveCommonTool).Count -gt 0) {
        Stop-WithMessage 'install does not accept remove switches. Use modify after install.'
    }

    foreach ($installPhase in @(
        'prepare-opt',
        'download-msys2',
        'extract-msys2',
        'configure-msys2-runtime',
        'first-run-msys2',
        'update-msys2-core',
        'update-msys2-packages',
        'install-zsh'
    )) {
        Invoke-InstallPhase -Name $installPhase
    }
    if (@($AddCommonTool).Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 78 -Message 'Installing selected common Unix tools.' -Block { Install-CommonToolFeatures -Names $AddCommonTool }
    } else {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'Skipping optional common Unix tools.'
    }
    Invoke-InstallPhase -Name 'clean-package-cache'
    Invoke-InstallPhase -Name 'configure-zsh'
    Invoke-InstallPhase -Name 'create-shortcut'
    if (@($AddEnvironmentProfile).Count -gt 0) {
        Invoke-Step -Phase 'shortcut' -Percent 93 -Message 'Creating optional MSYS2 environment launch profiles.' -Block { New-EnvironmentProfileShortcuts -Names $AddEnvironmentProfile }
    } else {
        Write-InstallerEvent -Type log -Phase 'shortcut' -Percent -1 -Message 'Skipping optional MSYS2 environment launch profiles.'
    }
    if ($AddCommandShim) {
        Invoke-Step -Phase 'path' -Percent 95 -Message 'Creating optional command-line zsh shim.' -Block { New-ZshShim }
    } else {
        Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message 'Skipping optional command-line zsh shim.'
    }
    if ($AddExplorerContextMenu) {
        Invoke-Step -Phase 'explorer' -Percent 96 -Message 'Creating optional Explorer context menu entries.' -Block { New-ExplorerContextMenu }
    } else {
        Write-InstallerEvent -Type log -Phase 'explorer' -Percent -1 -Message 'Skipping optional Explorer context menu entries.'
    }
    if ($AddShAssociation) {
        Invoke-Step -Phase 'association' -Percent 96 -Message 'Creating optional .sh Run with Zsh association.' -Block { New-ShAssociation }
    } else {
        Write-InstallerEvent -Type log -Phase 'association' -Percent -1 -Message 'Skipping optional .sh Run with Zsh association.'
    }
    if ($AddWindowsTerminalProfile) {
        Invoke-Step -Phase 'windowsterminal' -Percent 97 -Message 'Creating optional Windows Terminal profile fragment.' -Block { New-WindowsTerminalProfileFragment }
    } else {
        Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message 'Skipping optional Windows Terminal profile fragment.'
    }
    Invoke-InstallPhase -Name 'write-state'
    Invoke-Step -Phase 'msi' -Percent 99 -Message 'Synchronizing Windows Installer registration.' -Block { Sync-MsiRegistrationAfterScriptMaintenance -Reason 'install' }
    Write-InstallerEvent -Type complete -Phase 'install' -Percent 100 -Message 'Install completed.'
}

function Invoke-Clean {
    Write-InstallerEvent -Type start -Phase 'clean' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion clean started."
    Assert-MsiSharedIdentityCompatible -RequestedAction 'clean'
    Restart-ElevatedIfNeeded

    Invoke-Step -Phase 'msys2' -Percent 15 -Message 'Removing MSYS2 root.' -Block { Remove-Msys2 }
    Invoke-Step -Phase 'shortcut' -Percent 55 -Message 'Removing All Users Zsh Prompt shortcut.' -Block { Remove-ZshShortcut }
    Invoke-Step -Phase 'path' -Percent 65 -Message 'Removing optional command-line zsh shim.' -Block { Remove-ZshShim }
    Invoke-Step -Phase 'explorer' -Percent 70 -Message 'Removing optional Explorer context menu entries.' -Block { Remove-ExplorerContextMenu }
    Invoke-Step -Phase 'association' -Percent 72 -Message 'Removing optional .sh Run with Zsh association.' -Block { Remove-ShAssociation }
    Invoke-Step -Phase 'windowsterminal' -Percent 75 -Message 'Removing optional Windows Terminal profile fragment.' -Block { Remove-WindowsTerminalProfileFragment }
    Invoke-Step -Phase 'state' -Percent 85 -Message 'Removing installed-version state.' -Block { Remove-InstallState }
    Invoke-Step -Phase 'msi' -Percent 95 -Message 'Removing Windows Installer registration.' -Block { Remove-MsiRegistrationAfterScriptClean }
    Write-InstallerEvent -Type log -Phase 'opt' -Percent -1 -Message 'Leaving C:\opt compatibility layout in place.'
    Write-InstallerEvent -Type complete -Phase 'clean' -Percent 100 -Message 'Clean completed.'
}

function Invoke-Repair {
    Write-InstallerEvent -Type start -Phase 'repair' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion repair started."
    Assert-MsiSharedIdentityCompatible -RequestedAction 'repair'
    Restart-ElevatedIfNeeded
    if (Test-AnyOptionalFeatureSwitch) {
        Stop-WithMessage 'repair does not change optional feature selections. Use modify to add or remove optional features.'
    }

    Invoke-Step -Phase 'opt' -Percent 10 -Message 'Verifying C:\opt layout.' -Block { Ensure-OptLayout }
    Invoke-Step -Phase 'config' -Percent 45 -Message 'Refreshing MSYS2 and zsh configuration.' -Block {
        Assert-Msys2Installed
        Set-DbHomeWindows
        Set-UserRuntimeMounts
        Set-Msys2InternalCommandShims
        Set-GlobalZshDefaults
    }
    Invoke-Step -Phase 'shortcut' -Percent 75 -Message 'Recreating All Users Zsh Prompt shortcut.' -Block { New-ZshShortcut }
    Invoke-Step -Phase 'shortcut' -Percent 82 -Message 'Repairing selected optional MSYS2 environment launch profiles.' -Block { Repair-SelectedEnvironmentProfileShortcuts }
    if (Test-ZshShimConfigured) {
        Invoke-Step -Phase 'path' -Percent 90 -Message 'Repairing existing optional command-line zsh shim.' -Block { New-ZshShim }
    } else {
        Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message 'Optional command-line zsh shim is not configured; leaving it disabled.'
    }
    if (Test-ExplorerContextMenuConfigured) {
        Invoke-Step -Phase 'explorer' -Percent 92 -Message 'Repairing existing optional Explorer context menu entries.' -Block { New-ExplorerContextMenu }
    } else {
        Write-InstallerEvent -Type log -Phase 'explorer' -Percent -1 -Message 'Optional Explorer context menu is not configured; leaving it disabled.'
    }
    if (Test-ShAssociationConfigured) {
        Invoke-Step -Phase 'association' -Percent 93 -Message 'Repairing existing optional .sh Run with Zsh association.' -Block { New-ShAssociation }
    } else {
        Write-InstallerEvent -Type log -Phase 'association' -Percent -1 -Message 'Optional .sh Run with Zsh association is not configured; leaving it disabled.'
    }
    if (Test-WindowsTerminalProfileConfigured) {
        Invoke-Step -Phase 'windowsterminal' -Percent 95 -Message 'Repairing existing optional Windows Terminal profile fragment.' -Block { New-WindowsTerminalProfileFragment }
    } else {
        Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message 'Optional Windows Terminal profile fragment is not configured; leaving it disabled.'
    }
    $selectedCommonTools = @(Get-SelectedCommonToolNames)
    if ($selectedCommonTools.Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 96 -Message 'Repairing selected optional common Unix tools.' -Block { Install-CommonToolFeatures -Names $selectedCommonTools }
    } else {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'No optional common Unix tools are selected; leaving them disabled.'
    }
    Invoke-Step -Phase 'state' -Percent 98 -Message 'Refreshing installed-version state.' -Block { Write-InstallState }
    Invoke-Step -Phase 'msi' -Percent 99 -Message 'Synchronizing Windows Installer registration.' -Block { Sync-MsiRegistrationAfterScriptMaintenance -Reason 'repair' }
    Write-InstallerEvent -Type complete -Phase 'repair' -Percent 100 -Message 'Repair completed.'
}

function Invoke-Modify {
    Write-InstallerEvent -Type start -Phase 'modify' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion modify started."
    Assert-MsiSharedIdentityCompatible -RequestedAction 'modify'
    Restart-ElevatedIfNeeded

    Assert-CommonToolRequestIsConsistent
    Assert-EnvironmentProfileRequestIsConsistent
    if ($AddCommandShim -and $RemoveCommandShim) {
        Stop-WithMessage 'modify cannot use both -AddCommandShim and -RemoveCommandShim.'
    }
    if ($AddWindowsTerminalProfile -and $RemoveWindowsTerminalProfile) {
        Stop-WithMessage 'modify cannot use both -AddWindowsTerminalProfile and -RemoveWindowsTerminalProfile.'
    }
    if ($AddExplorerContextMenu -and $RemoveExplorerContextMenu) {
        Stop-WithMessage 'modify cannot use both -AddExplorerContextMenu and -RemoveExplorerContextMenu.'
    }
    if ($AddShAssociation -and $RemoveShAssociation) {
        Stop-WithMessage 'modify cannot use both -AddShAssociation and -RemoveShAssociation.'
    }
    if (-not (Test-AnyOptionalFeatureSwitch)) {
        Stop-WithMessage 'modify requires an explicit option, such as -AddCommandShim, -AddWindowsTerminalProfile, -AddEnvironmentProfile, or -AddCommonTool.'
    }

    Invoke-Step -Phase 'config' -Percent 30 -Message 'Checking MSYS2 before modifying optional features.' -Block { Assert-Msys2Installed }

    if (@($AddCommonTool).Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 60 -Message 'Installing optional common Unix tools.' -Block { Install-CommonToolFeatures -Names $AddCommonTool }
    }
    if (@($RemoveCommonTool).Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 60 -Message 'Removing optional common Unix tools.' -Block { Remove-CommonToolFeatures -Names $RemoveCommonTool }
    }
    if (@($AddEnvironmentProfile).Count -gt 0) {
        Invoke-Step -Phase 'shortcut' -Percent 65 -Message 'Creating optional MSYS2 environment launch profiles.' -Block { New-EnvironmentProfileShortcuts -Names $AddEnvironmentProfile }
    }
    if (@($RemoveEnvironmentProfile).Count -gt 0) {
        Invoke-Step -Phase 'shortcut' -Percent 65 -Message 'Removing optional MSYS2 environment launch profiles.' -Block { Remove-EnvironmentProfileShortcuts -Names $RemoveEnvironmentProfile }
    }
    if ($AddCommandShim) {
        Invoke-Step -Phase 'path' -Percent 70 -Message 'Creating optional command-line zsh shim.' -Block { New-ZshShim }
    }
    if ($RemoveCommandShim) {
        Invoke-Step -Phase 'path' -Percent 70 -Message 'Removing optional command-line zsh shim.' -Block { Remove-ZshShim }
    }
    if ($AddExplorerContextMenu) {
        Invoke-Step -Phase 'explorer' -Percent 75 -Message 'Creating optional Explorer context menu entries.' -Block { New-ExplorerContextMenu }
    }
    if ($RemoveExplorerContextMenu) {
        Invoke-Step -Phase 'explorer' -Percent 75 -Message 'Removing optional Explorer context menu entries.' -Block { Remove-ExplorerContextMenu }
    }
    if ($AddShAssociation) {
        Invoke-Step -Phase 'association' -Percent 76 -Message 'Creating optional .sh Run with Zsh association.' -Block { New-ShAssociation }
    }
    if ($RemoveShAssociation) {
        Invoke-Step -Phase 'association' -Percent 76 -Message 'Removing optional .sh Run with Zsh association.' -Block { Remove-ShAssociation }
    }
    if ($AddWindowsTerminalProfile) {
        Invoke-Step -Phase 'windowsterminal' -Percent 80 -Message 'Creating optional Windows Terminal profile fragment.' -Block { New-WindowsTerminalProfileFragment }
    }
    if ($RemoveWindowsTerminalProfile) {
        Invoke-Step -Phase 'windowsterminal' -Percent 80 -Message 'Removing optional Windows Terminal profile fragment.' -Block { Remove-WindowsTerminalProfileFragment }
    } elseif (Test-WindowsTerminalProfileConfigured -and (@($AddEnvironmentProfile).Count -gt 0 -or @($RemoveEnvironmentProfile).Count -gt 0)) {
        Invoke-Step -Phase 'windowsterminal' -Percent 80 -Message 'Refreshing Windows Terminal profile fragment for selected environment profiles.' -Block { New-WindowsTerminalProfileFragment }
    }
    Invoke-Step -Phase 'state' -Percent 95 -Message 'Refreshing installed-version state.' -Block { Write-InstallState }
    Invoke-Step -Phase 'msi' -Percent 98 -Message 'Synchronizing Windows Installer registration.' -Block { Sync-MsiRegistrationAfterScriptMaintenance -Reason 'modify' }

    Write-InstallerEvent -Type complete -Phase 'modify' -Percent 100 -Message 'Modify completed.'
}

function Invoke-Status {
    Write-InstallerEvent -Type start -Phase 'status' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion status started."

    $optLinkStatus = @()
    foreach ($link in $Script:OptLinks) {
        $optLinkStatus += [ordered]@{
            Name = $link.Name
            Path = $link.Path
            ExpectedTarget = $link.Target
            CurrentTarget = Get-ReparseTarget $link.Path
            Exists = Test-Path -LiteralPath $link.Path
        }
    }

    $msiOwnership = Get-MsiOwnershipStatus
    $items = [ordered]@{
        ProductName = $Script:ProductName
        InstallerVersion = $Script:InstallerVersion
        InstalledState = Get-InstallState
        MsiManagedRequested = [bool]$MsiManaged
        MsiOwnership = $msiOwnership
        AddCommandShimRequested = [bool]$AddCommandShim
        RemoveCommandShimRequested = [bool]$RemoveCommandShim
        AddWindowsTerminalProfileRequested = [bool]$AddWindowsTerminalProfile
        RemoveWindowsTerminalProfileRequested = [bool]$RemoveWindowsTerminalProfile
        AddExplorerContextMenuRequested = [bool]$AddExplorerContextMenu
        RemoveExplorerContextMenuRequested = [bool]$RemoveExplorerContextMenu
        AddShAssociationRequested = [bool]$AddShAssociation
        RemoveShAssociationRequested = [bool]$RemoveShAssociation
        AddEnvironmentProfileRequested = @(Resolve-EnvironmentProfileNames $AddEnvironmentProfile)
        RemoveEnvironmentProfileRequested = @(Resolve-EnvironmentProfileNames $RemoveEnvironmentProfile)
        EnvironmentProfileFeatures = $Script:EnvironmentProfileFeatures
        AddCommonToolRequested = @(Resolve-CommonToolNames $AddCommonTool)
        RemoveCommonToolRequested = @(Resolve-CommonToolNames $RemoveCommonTool)
        CommonToolFeatures = $Script:CommonToolFeatures
        OSArchitecture = $Script:OSArchitecture
        Msys2PayloadFile = $Script:Msys2PayloadFile
        Msys2Environment = $Script:Msys2Environment
        IsAdmin = Test-Admin
        ProgramFilesNative = $Script:ProgramFilesFolders.Native
        ProgramFilesX64 = $Script:ProgramFilesFolders.X64
        ProgramFilesX86 = $Script:ProgramFilesFolders.X86
        OptRoot = $Script:OptRoot
        OptRootExists = Test-Path -LiteralPath $Script:OptRoot
        OptLinks = $optLinkStatus
        Msys2Root = $Script:Msys2Root
        Msys2RootExists = Test-Path -LiteralPath $Script:Msys2Root
        Msys2OptRoot = $Script:Msys2OptRoot
        Msys2InternalShimRoot = $Script:Msys2InternalShimRoot
        Msys2InternalCmdShimPath = Join-Path $Script:Msys2InternalShimRoot 'cmd.exe'
        Msys2InternalCmdShimExists = Test-Path -LiteralPath (Join-Path $Script:Msys2InternalShimRoot 'cmd.exe')
        Msys2InternalShimProfilePath = $Script:Msys2InternalShimProfilePath
        Msys2InternalShimProfileExists = Test-Path -LiteralPath $Script:Msys2InternalShimProfilePath
        ShortcutPath = $Script:ShortcutPath
        ShortcutExists = Test-Path -LiteralPath $Script:ShortcutPath
        ZshShimPath = $Script:ZshShimPath
        ZshShimExists = Test-Path -LiteralPath $Script:ZshShimPath
        ShimRootInMachinePath = Test-PathListContains -Entries @(Split-PathList (Get-MachinePathValue)) -Entry $Script:ShimRoot
        WindowsTerminalFragmentPath = $Script:WindowsTerminalFragmentPath
        WindowsTerminalFragmentExists = Test-WindowsTerminalProfileConfigured
        WindowsTerminalProfileGuid = Get-WindowsTerminalProfileGuid
        WindowsTerminalCommandLine = Get-WindowsTerminalCommandLine
        ExplorerContextMenuConfigured = Test-ExplorerContextMenuConfigured
        ShAssociationConfigured = Test-ShAssociationConfigured
        RunShWithZshPath = $Script:RunShWithZshPath
        LogPath = $Script:LogPath
        ProgressPath = $Script:ProgressPath
    }

    $json = $items | ConvertTo-Json -Depth 8
    Add-Content -LiteralPath $Script:LogPath -Value $json -Encoding UTF8
    if (-not $Quiet) {
        Write-Host $json
    }
    Write-InstallerEvent -Type complete -Phase 'status' -Percent 100 -Message 'Status completed.'
}

function Invoke-PhaseAction {
    if (-not $PhaseName) {
        Stop-WithMessage 'phase requires -PhaseName.'
    }

    if (Test-AnyOptionalFeatureSwitch) {
        Stop-WithMessage 'phase does not accept optional feature switches.'
    }

    Write-InstallerEvent -Type start -Phase $PhaseName -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion phase $PhaseName started."
    Assert-MsiSharedIdentityCompatible -RequestedAction "phase $PhaseName"
    Restart-ElevatedIfNeeded
    Invoke-InstallPhase -Name $PhaseName
    Write-InstallerEvent -Type complete -Phase $PhaseName -Percent 100 -Message "Phase $PhaseName completed."
}

try {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Script:LogPath) | Out-Null
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Script:ProgressPath) | Out-Null

    switch ($Action) {
        'install' { Invoke-Install }
        'clean' { Invoke-Clean }
        'restore' {
            Write-InstallerEvent -Type start -Phase 'restore' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion restore started."
            Assert-MsiSharedIdentityCompatible -RequestedAction 'restore'
            Restart-ElevatedIfNeeded
            Assert-CommonToolRequestIsConsistent
            Assert-EnvironmentProfileRequestIsConsistent
            if ($RemoveCommandShim -or
                $RemoveWindowsTerminalProfile -or
                $RemoveExplorerContextMenu -or
                $RemoveShAssociation -or
                @($RemoveEnvironmentProfile).Count -gt 0 -or
                @($RemoveCommonTool).Count -gt 0) {
                Stop-WithMessage 'restore does not accept remove switches.'
            }
            Invoke-Clean
            Invoke-Install
            Write-InstallerEvent -Type complete -Phase 'restore' -Percent 100 -Message 'Restore completed.'
        }
        'repair' { Invoke-Repair }
        'modify' { Invoke-Modify }
        'status' { Invoke-Status }
        'phase' { Invoke-PhaseAction }
    }

    exit 0
} catch {
    $message = "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
    try {
        Write-InstallerEvent -Type error -Phase $Action -Percent -1 -Message $message
        if ($_.ScriptStackTrace) {
            Write-InstallerEvent -Type log -Phase $Action -Percent -1 -Message $_.ScriptStackTrace
        }
    } catch {
        Write-Host $message
    }
    exit 1
} finally {
    if ($PauseOnExit -and -not $Quiet) {
        Write-Host ''
        Write-Host "Log: $Script:LogPath"
        Write-Host "Progress: $Script:ProgressPath"
        Read-Host 'Press Enter to close'
    }
}
