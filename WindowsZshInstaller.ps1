param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('install', 'clean', 'restore', 'repair', 'modify', 'status', 'user-repair')]
    [string]$Action,

    [string]$LogPath,
    [string]$ProgressPath,

    [switch]$Quiet,
    [switch]$NoElevate,
    [switch]$PauseOnExit,
    [switch]$AddCommandShim,
    [switch]$RemoveCommandShim,
    [switch]$AddWindowsTerminalProfile,
    [switch]$RemoveWindowsTerminalProfile,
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

$Script:ProductName = 'Windows Zsh Installer'
$Script:InstallerVersion = '0.1.9'
$Script:Msys2Release = '2026-03-22'
$Script:Msys2ReleaseStamp = $Script:Msys2Release -replace '-', ''
$Script:Msys2ReleaseBaseUrl = "https://github.com/msys2/msys2-installer/releases/download/$Script:Msys2Release"

$Script:ScriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$Script:AssetsDir = Join-Path $Script:ScriptRoot 'assets'
$Script:DownloadDir = Join-Path ([System.IO.Path]::GetTempPath()) 'WindowsZshInstaller'
$Script:ProgramDataRoot = [Environment]::GetFolderPath('CommonApplicationData')
if (-not $Script:ProgramDataRoot) {
    $Script:ProgramDataRoot = $env:ProgramData
}
$Script:ProductDataRoot = Join-Path $Script:ProgramDataRoot 'WindowsZshInstaller'
$Script:LogsDir = Join-Path $Script:ProductDataRoot 'logs'
$Script:ShimRoot = Join-Path $Script:ProductDataRoot 'bin'
$Script:ZshShimPath = Join-Path $Script:ShimRoot 'zsh.cmd'
$Script:InstallStatePath = Join-Path $Script:ProductDataRoot 'install-state.json'
$Script:WindowsTerminalFragmentRoot = Join-Path $Script:ProgramDataRoot 'Microsoft\Windows Terminal\Fragments\WindowsZshInstaller'
$Script:WindowsTerminalFragmentPath = Join-Path $Script:WindowsTerminalFragmentRoot 'zsh-prompt.json'
$Script:WindowsTerminalFragmentNamespaceGuid = [Guid]'{f65ddb7e-706b-4499-8a50-40313caf510a}'
$Script:WindowsTerminalProfileName = 'Zsh Prompt'
$Script:MachineEnvironmentKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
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
$Script:ShortcutName = 'Zsh Prompt.lnk'
$Script:CommonPrograms = [Environment]::GetFolderPath('CommonPrograms')
$Script:ShortcutPath = Join-Path $Script:CommonPrograms $Script:ShortcutName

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
    if ($AddCommandShim) { $args += '-AddCommandShim' }
    if ($RemoveCommandShim) { $args += '-RemoveCommandShim' }
    if ($AddWindowsTerminalProfile) { $args += '-AddWindowsTerminalProfile' }
    if ($RemoveWindowsTerminalProfile) { $args += '-RemoveWindowsTerminalProfile' }
    foreach ($tool in $AddCommonTool) {
        $args += '-AddCommonTool'
        $args += $tool
    }
    foreach ($tool in $RemoveCommonTool) {
        $args += '-RemoveCommonTool'
        $args += $tool
    }

    $process = Start-Process -FilePath $powershell -ArgumentList $args -Verb RunAs -Wait -PassThru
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

function Invoke-LoggedProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$Phase
    )

    $display = $FilePath + ' ' + ($Arguments -join ' ')
    Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message "Running: $display"

    $oldErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldErrorActionPreference
    }
    foreach ($line in $output) {
        if ($null -ne $line -and [string]$line -ne '') {
            Write-InstallerEvent -Type log -Phase $Phase -Percent -1 -Message ([string]$line)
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

    $packages = @(Get-CommonToolPackages $featureNames)
    if ($packages.Count -eq 0) {
        return
    }

    Invoke-Msys2BashCommand -Command ('pacman -S --needed --noconfirm ' + ($packages -join ' ')) -Phase 'packages'
    foreach ($name in $featureNames) {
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

function Test-AnyOptionalFeatureSwitch {
    return ($AddCommandShim -or
        $RemoveCommandShim -or
        $AddWindowsTerminalProfile -or
        $RemoveWindowsTerminalProfile -or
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

        Invoke-LoggedProcess -FilePath 'curl.exe' -Arguments @('--silent', '--show-error', '-L', '--retry', '5', '--retry-delay', '2', '--fail', '-o', $shaFile, $shaUrl) -Phase 'download'
        Invoke-LoggedProcess -FilePath 'curl.exe' -Arguments @('--silent', '--show-error', '-L', '--retry', '5', '--retry-delay', '2', '--fail', '-o', $payload, $payloadUrl) -Phase 'download'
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
        "  PROMPT='%F{cyan}%n@%m%f:%F{yellow}%~%f %# '",
        'fi',
        ''
    )

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllLines($zshrcPath, $content, $utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'config' -Percent -1 -Message 'Installed machine-level zsh defaults.'
}

function New-ZshShortcut {
    New-Item -ItemType Directory -Force -Path $Script:CommonPrograms | Out-Null

    $targetPath = Join-Path $Script:Msys2OptRoot 'msys2_shell.cmd'
    $iconPath = $null
    foreach ($iconName in $Script:InstallStrategy.Msys2IconCandidates) {
        $candidate = Join-Path $Script:Msys2OptRoot $iconName
        if (Test-Path -LiteralPath $candidate) {
            $iconPath = $candidate
            break
        }
    }
    if (-not (Test-Path -LiteralPath $targetPath)) {
        Stop-WithMessage "Missing launcher: $targetPath."
    }

    $wsh = New-Object -ComObject WScript.Shell
    $shortcut = $wsh.CreateShortcut($Script:ShortcutPath)
    $shortcut.TargetPath = $targetPath
    $shortcut.Arguments = "-defterm -here -no-start -use-full-path -$Script:Msys2Environment -shell zsh"
    $shortcut.WorkingDirectory = '%USERPROFILE%'
    if ($iconPath) {
        $shortcut.IconLocation = "$iconPath,0"
    }
    $shortcut.Description = "MSYS2 $Script:Msys2Environment zsh prompt"
    $shortcut.Save()

    Write-InstallerEvent -Type log -Phase 'shortcut' -Percent -1 -Message "Created $Script:ShortcutPath."
}

function Remove-ZshShortcut {
    if (Test-Path -LiteralPath $Script:ShortcutPath) {
        Remove-Item -LiteralPath $Script:ShortcutPath -Force
        Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $Script:ShortcutPath."
    }
}

function New-ZshShim {
    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot
    Set-MachineDataDirectoryAcl -Path $Script:ShimRoot

    $launcher = Join-Path $Script:Msys2OptRoot 'msys2_shell.cmd'
    if (-not (Test-Path -LiteralPath $launcher)) {
        Stop-WithMessage "Missing launcher: $launcher."
    }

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
    $appNamespace = New-NameBasedGuidV5 -Namespace $Script:WindowsTerminalFragmentNamespaceGuid -Name 'WindowsZshInstaller'
    $profileGuid = New-NameBasedGuidV5 -Namespace $appNamespace -Name $Script:WindowsTerminalProfileName
    return "{0}" -f $profileGuid.ToString('B')
}

function Get-WindowsTerminalCommandLine {
    $launcher = Join-Path $Script:Msys2OptRoot 'msys2_shell.cmd'
    return "$launcher -defterm -here -no-start -use-full-path -$Script:Msys2Environment -shell zsh"
}

function Get-WindowsTerminalIconPath {
    foreach ($iconName in $Script:InstallStrategy.Msys2IconCandidates) {
        $candidate = Join-Path $Script:Msys2OptRoot $iconName
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }
    return $null
}

function New-WindowsTerminalProfileFragment {
    New-Item -ItemType Directory -Force -Path $Script:WindowsTerminalFragmentRoot | Out-Null

    $profile = [ordered]@{
        guid = Get-WindowsTerminalProfileGuid
        name = $Script:WindowsTerminalProfileName
        commandline = Get-WindowsTerminalCommandLine
        startingDirectory = '%USERPROFILE%'
        hidden = $false
        suppressApplicationTitle = $false
    }

    $iconPath = Get-WindowsTerminalIconPath
    if ($iconPath) {
        $profile['icon'] = $iconPath
    }

    $fragment = [ordered]@{
        profiles = @($profile)
    }

    $json = ($fragment | ConvertTo-Json -Depth 6)
    [System.IO.File]::WriteAllText($Script:WindowsTerminalFragmentPath, ($json + [Environment]::NewLine), $Script:Utf8NoBom)
    Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message "Created Windows Terminal fragment $Script:WindowsTerminalFragmentPath."
}

function Remove-WindowsTerminalProfileFragment {
    if (Test-Path -LiteralPath $Script:WindowsTerminalFragmentPath) {
        Assert-SafeWindowsTerminalFragmentPath $Script:WindowsTerminalFragmentPath
        Remove-Item -LiteralPath $Script:WindowsTerminalFragmentPath -Force
        Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message "Removed Windows Terminal fragment $Script:WindowsTerminalFragmentPath."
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

function Write-InstallState {
    Set-MachineDataDirectoryAcl -Path $Script:ProductDataRoot

    $existing = Get-InstallState
    $installedAt = [DateTimeOffset]::Now.ToString('o')
    if ($existing -and $existing.PSObject.Properties['installedAt'] -and $existing.installedAt) {
        $installedAt = [string]$existing.installedAt
    }

    $state = [ordered]@{
        schemaVersion = 1
        productName = $Script:ProductName
        installedVersion = $Script:InstallerVersion
        installedAt = $installedAt
        updatedAt = [DateTimeOffset]::Now.ToString('o')
        msys2Release = $Script:Msys2Release
        msys2Environment = $Script:Msys2Environment
        msys2Root = $Script:Msys2Root
        msys2OptRoot = $Script:Msys2OptRoot
        optionalFeatures = [ordered]@{
            commandShim = Test-ZshShimConfigured
            windowsTerminalProfile = Test-WindowsTerminalProfileConfigured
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
}

function Get-WindowsTerminalSettingsPaths {
    $paths = @()
    if ($env:LOCALAPPDATA) {
        $paths += Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'
        $paths += Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json'
        $paths += Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json'
    }
    return $paths | Select-Object -Unique
}

function ConvertTo-JsonStringValue {
    param([string]$Value)

    $literal = $Value | ConvertTo-Json -Compress
    if ($literal.Length -ge 2 -and $literal[0] -eq '"' -and $literal[$literal.Length - 1] -eq '"') {
        return $literal.Substring(1, $literal.Length - 2)
    }
    return $literal
}

function Repair-CurrentUserWindowsTerminalProfiles {
    $newCommandLine = Get-WindowsTerminalCommandLine
    $newCommandLineJson = ConvertTo-JsonStringValue $newCommandLine
    $changedCount = 0

    foreach ($settingsPath in Get-WindowsTerminalSettingsPaths) {
        if (-not (Test-Path -LiteralPath $settingsPath)) {
            continue
        }

        try {
            $raw = [System.IO.File]::ReadAllText($settingsPath)
        } catch {
            Write-InstallerEvent -Type warning -Phase 'user-repair' -Percent -1 -Message "Could not read Windows Terminal settings: $settingsPath."
            continue
        }

        $changed = $false
        $pattern = '("commandline"\s*:\s*")((?:\\.|[^"\\])*)(")'
        $updated = [regex]::Replace($raw, $pattern, {
            param($match)

            $jsonValue = $match.Groups[2].Value
            $normalized = $jsonValue -replace '\\\\', '\' -replace '\\/', '/'
            if ($normalized -match '(?i)MSYS2[\\/]+msys2_shell\.cmd' -and
                $normalized -match '(?i)(^|\s)-shell\s+zsh($|\s)' -and
                $normalized -notmatch '(?i)(^|\s)-use-full-path($|\s)') {
                Set-Variable -Name changed -Scope 1 -Value $true
                return $match.Groups[1].Value + $newCommandLineJson + $match.Groups[3].Value
            }

            return $match.Value
        })

        if (-not $changed) {
            Write-InstallerEvent -Type log -Phase 'user-repair' -Percent -1 -Message "No stale Windows Terminal zsh profile found in $settingsPath."
            continue
        }

        $backupPath = "$settingsPath.pre-windows-zsh-installer-$(Get-Date -Format 'yyyyMMddHHmmss').bak"
        Copy-Item -LiteralPath $settingsPath -Destination $backupPath -Force
        [System.IO.File]::WriteAllText($settingsPath, $updated, $Script:Utf8NoBom)
        $changedCount++
        Write-InstallerEvent -Type log -Phase 'user-repair' -Percent -1 -Message "Migrated stale Windows Terminal zsh profile in $settingsPath. Backup: $backupPath."
    }

    Write-InstallerEvent -Type log -Phase 'user-repair' -Percent -1 -Message "Current-user Windows Terminal migration changed $changedCount settings file(s)."
}

function Install-Msys2 {
    if (Test-Path -LiteralPath $Script:Msys2Root) {
        Stop-WithMessage "$Script:Msys2Root already exists. Use restore to rebuild it."
    }

    $payload = Get-Msys2Payload
    $extractParent = $Script:ProgramFilesFolders.Native
    $extractedRoot = Join-Path $extractParent $Script:InstallStrategy.Msys2ExtractedDirectoryName

    if (Test-Path -LiteralPath $extractedRoot) {
        Stop-WithMessage "Refusing to extract over existing MSYS2 archive root: $extractedRoot."
    }

    Invoke-LoggedProcess -FilePath $payload -Arguments @('-y', "-o$extractParent") -Phase 'msys2'

    $extractedBash = Join-Path $extractedRoot 'usr\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $extractedBash)) {
        Stop-WithMessage "MSYS2 bash was not found after extraction: $extractedBash."
    }

    Move-Item -LiteralPath $extractedRoot -Destination $Script:Msys2Root
    Write-InstallerEvent -Type log -Phase 'msys2' -Percent -1 -Message "Moved $extractedRoot to $Script:Msys2Root."

    $bash = Join-Path $Script:Msys2Root 'usr\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $bash)) {
        Stop-WithMessage "MSYS2 bash was not found after installation: $bash."
    }

    Set-DbHomeWindows
    Set-UserRuntimeMounts
    Invoke-LoggedProcess -FilePath $bash -Arguments @('--login', '-c', 'exit') -Phase 'msys2'
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -Syuu --noconfirm') -Phase 'packages'
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -Syuu --noconfirm') -Phase 'packages'
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -S --needed --noconfirm zsh') -Phase 'packages'
    Invoke-LoggedProcess -FilePath $bash -Arguments @('-lc', 'pacman -Scc --noconfirm') -Phase 'packages'
}

function Remove-Msys2 {
    Assert-SafeMsys2Root

    if (-not (Test-Path -LiteralPath $Script:Msys2Root)) {
        return
    }

    Remove-Item -LiteralPath $Script:Msys2Root -Recurse -Force
    Write-InstallerEvent -Type log -Phase 'clean' -Percent -1 -Message "Removed $Script:Msys2Root."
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

function Invoke-Install {
    Write-InstallerEvent -Type start -Phase 'install' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion install started."
    Restart-ElevatedIfNeeded
    Assert-CommonToolRequestIsConsistent
    if ($RemoveCommandShim -or $RemoveWindowsTerminalProfile -or @($RemoveCommonTool).Count -gt 0) {
        Stop-WithMessage 'install does not accept remove switches. Use modify after install.'
    }

    Invoke-Step -Phase 'opt' -Percent 10 -Message 'Preparing C:\opt layout.' -Block { Ensure-OptLayout }
    Invoke-Step -Phase 'msys2' -Percent 30 -Message 'Installing MSYS2.' -Block { Install-Msys2 }
    if (@($AddCommonTool).Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 65 -Message 'Installing optional common Unix tools.' -Block { Install-CommonToolFeatures -Names $AddCommonTool }
    } else {
        Write-InstallerEvent -Type log -Phase 'packages' -Percent -1 -Message 'Skipping optional common Unix tools.'
    }
    Invoke-Step -Phase 'config' -Percent 75 -Message 'Configuring MSYS2 and zsh.' -Block {
        Set-DbHomeWindows
        Set-UserRuntimeMounts
        Set-GlobalZshDefaults
    }
    Invoke-Step -Phase 'shortcut' -Percent 90 -Message 'Creating All Users Zsh Prompt shortcut.' -Block { New-ZshShortcut }
    if ($AddCommandShim) {
        Invoke-Step -Phase 'path' -Percent 95 -Message 'Creating optional command-line zsh shim.' -Block { New-ZshShim }
    } else {
        Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message 'Skipping optional command-line zsh shim.'
    }
    if ($AddWindowsTerminalProfile) {
        Invoke-Step -Phase 'windowsterminal' -Percent 97 -Message 'Creating optional Windows Terminal profile fragment.' -Block { New-WindowsTerminalProfileFragment }
    } else {
        Write-InstallerEvent -Type log -Phase 'windowsterminal' -Percent -1 -Message 'Skipping optional Windows Terminal profile fragment.'
    }
    Invoke-Step -Phase 'state' -Percent 98 -Message 'Writing installed-version state.' -Block { Write-InstallState }
    Write-InstallerEvent -Type complete -Phase 'install' -Percent 100 -Message 'Install completed.'
}

function Invoke-Clean {
    Write-InstallerEvent -Type start -Phase 'clean' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion clean started."
    Restart-ElevatedIfNeeded

    Invoke-Step -Phase 'shortcut' -Percent 15 -Message 'Removing All Users Zsh Prompt shortcut.' -Block { Remove-ZshShortcut }
    Invoke-Step -Phase 'path' -Percent 25 -Message 'Removing optional command-line zsh shim.' -Block { Remove-ZshShim }
    Invoke-Step -Phase 'windowsterminal' -Percent 30 -Message 'Removing optional Windows Terminal profile fragment.' -Block { Remove-WindowsTerminalProfileFragment }
    Invoke-Step -Phase 'msys2' -Percent 40 -Message 'Removing MSYS2 root.' -Block { Remove-Msys2 }
    Invoke-Step -Phase 'state' -Percent 60 -Message 'Removing installed-version state.' -Block { Remove-InstallState }
    Write-InstallerEvent -Type log -Phase 'opt' -Percent -1 -Message 'Leaving C:\opt compatibility layout in place.'
    Write-InstallerEvent -Type complete -Phase 'clean' -Percent 100 -Message 'Clean completed.'
}

function Invoke-Repair {
    Write-InstallerEvent -Type start -Phase 'repair' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion repair started."
    Restart-ElevatedIfNeeded
    if (Test-AnyOptionalFeatureSwitch) {
        Stop-WithMessage 'repair does not change optional feature selections. Use modify to add or remove optional features.'
    }

    Invoke-Step -Phase 'opt' -Percent 10 -Message 'Verifying C:\opt layout.' -Block { Ensure-OptLayout }
    Invoke-Step -Phase 'config' -Percent 45 -Message 'Refreshing MSYS2 and zsh configuration.' -Block {
        Assert-Msys2Installed
        Set-DbHomeWindows
        Set-UserRuntimeMounts
        Set-GlobalZshDefaults
    }
    Invoke-Step -Phase 'shortcut' -Percent 75 -Message 'Recreating All Users Zsh Prompt shortcut.' -Block { New-ZshShortcut }
    if (Test-ZshShimConfigured) {
        Invoke-Step -Phase 'path' -Percent 90 -Message 'Repairing existing optional command-line zsh shim.' -Block { New-ZshShim }
    } else {
        Write-InstallerEvent -Type log -Phase 'path' -Percent -1 -Message 'Optional command-line zsh shim is not configured; leaving it disabled.'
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
    Write-InstallerEvent -Type complete -Phase 'repair' -Percent 100 -Message 'Repair completed.'
}

function Invoke-Modify {
    Write-InstallerEvent -Type start -Phase 'modify' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion modify started."
    Restart-ElevatedIfNeeded

    Assert-CommonToolRequestIsConsistent
    if ($AddCommandShim -and $RemoveCommandShim) {
        Stop-WithMessage 'modify cannot use both -AddCommandShim and -RemoveCommandShim.'
    }
    if ($AddWindowsTerminalProfile -and $RemoveWindowsTerminalProfile) {
        Stop-WithMessage 'modify cannot use both -AddWindowsTerminalProfile and -RemoveWindowsTerminalProfile.'
    }
    if (-not (Test-AnyOptionalFeatureSwitch)) {
        Stop-WithMessage 'modify requires an explicit option, such as -AddCommandShim, -AddWindowsTerminalProfile, or -AddCommonTool.'
    }

    Invoke-Step -Phase 'config' -Percent 30 -Message 'Checking MSYS2 before modifying optional features.' -Block { Assert-Msys2Installed }

    if (@($AddCommonTool).Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 60 -Message 'Installing optional common Unix tools.' -Block { Install-CommonToolFeatures -Names $AddCommonTool }
    }
    if (@($RemoveCommonTool).Count -gt 0) {
        Invoke-Step -Phase 'packages' -Percent 60 -Message 'Removing optional common Unix tools.' -Block { Remove-CommonToolFeatures -Names $RemoveCommonTool }
    }
    if ($AddCommandShim) {
        Invoke-Step -Phase 'path' -Percent 70 -Message 'Creating optional command-line zsh shim.' -Block { New-ZshShim }
    }
    if ($RemoveCommandShim) {
        Invoke-Step -Phase 'path' -Percent 70 -Message 'Removing optional command-line zsh shim.' -Block { Remove-ZshShim }
    }
    if ($AddWindowsTerminalProfile) {
        Invoke-Step -Phase 'windowsterminal' -Percent 80 -Message 'Creating optional Windows Terminal profile fragment.' -Block { New-WindowsTerminalProfileFragment }
    }
    if ($RemoveWindowsTerminalProfile) {
        Invoke-Step -Phase 'windowsterminal' -Percent 80 -Message 'Removing optional Windows Terminal profile fragment.' -Block { Remove-WindowsTerminalProfileFragment }
    }
    Invoke-Step -Phase 'state' -Percent 95 -Message 'Refreshing installed-version state.' -Block { Write-InstallState }

    Write-InstallerEvent -Type complete -Phase 'modify' -Percent 100 -Message 'Modify completed.'
}

function Invoke-UserRepair {
    Write-InstallerEvent -Type start -Phase 'user-repair' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion user-repair started."
    if (Test-AnyOptionalFeatureSwitch) {
        Stop-WithMessage 'user-repair does not accept optional feature switches.'
    }

    Invoke-Step -Phase 'user-repair' -Percent 50 -Message 'Migrating current-user Windows Terminal settings if needed.' -Block { Repair-CurrentUserWindowsTerminalProfiles }
    Write-InstallerEvent -Type complete -Phase 'user-repair' -Percent 100 -Message 'User repair completed.'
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

    $items = [ordered]@{
        ProductName = $Script:ProductName
        InstallerVersion = $Script:InstallerVersion
        InstalledState = Get-InstallState
        AddCommandShimRequested = [bool]$AddCommandShim
        RemoveCommandShimRequested = [bool]$RemoveCommandShim
        AddWindowsTerminalProfileRequested = [bool]$AddWindowsTerminalProfile
        RemoveWindowsTerminalProfileRequested = [bool]$RemoveWindowsTerminalProfile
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
        ShortcutPath = $Script:ShortcutPath
        ShortcutExists = Test-Path -LiteralPath $Script:ShortcutPath
        ZshShimPath = $Script:ZshShimPath
        ZshShimExists = Test-Path -LiteralPath $Script:ZshShimPath
        ShimRootInMachinePath = Test-PathListContains -Entries @(Split-PathList (Get-MachinePathValue)) -Entry $Script:ShimRoot
        WindowsTerminalFragmentPath = $Script:WindowsTerminalFragmentPath
        WindowsTerminalFragmentExists = Test-WindowsTerminalProfileConfigured
        WindowsTerminalProfileGuid = Get-WindowsTerminalProfileGuid
        WindowsTerminalCommandLine = Get-WindowsTerminalCommandLine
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

try {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Script:LogPath) | Out-Null
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Script:ProgressPath) | Out-Null

    switch ($Action) {
        'install' { Invoke-Install }
        'clean' { Invoke-Clean }
        'restore' {
            Write-InstallerEvent -Type start -Phase 'restore' -Percent 0 -Message "$Script:ProductName $Script:InstallerVersion restore started."
            Restart-ElevatedIfNeeded
            Assert-CommonToolRequestIsConsistent
            if ($RemoveCommandShim -or $RemoveWindowsTerminalProfile -or @($RemoveCommonTool).Count -gt 0) {
                Stop-WithMessage 'restore does not accept remove switches.'
            }
            Invoke-Clean
            Invoke-Install
            Write-InstallerEvent -Type complete -Phase 'restore' -Percent 100 -Message 'Restore completed.'
        }
        'repair' { Invoke-Repair }
        'modify' { Invoke-Modify }
        'status' { Invoke-Status }
        'user-repair' { Invoke-UserRepair }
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
