param(
    [switch]$InstallWindowsTerminal,
    [switch]$MsiLifecycle,
    [switch]$MsiUiSmoke,
    [switch]$WatchPayload
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$DesktopDir = [Environment]::GetFolderPath('Desktop')
$MappedRootCandidates = @(
    (Join-Path $DesktopDir 'sandbox'),
    $DesktopDir
)

$MappedRoot = $null
foreach ($candidate in $MappedRootCandidates) {
    if (Test-Path -LiteralPath (Join-Path $candidate 'payload')) {
        $MappedRoot = $candidate
        break
    }
}

if (-not $MappedRoot) {
    throw "Could not find mapped sandbox payload under $DesktopDir."
}

$PayloadDir = Join-Path $MappedRoot 'payload'
$PayloadOutsideDir = Join-Path $PayloadDir 'outside'
$PayloadMsiDir = Join-Path $PayloadDir 'msi'
$HostLogsDir = Join-Path $MappedRoot 'logs'
$WorkDir = 'C:\SandboxInstaller'
$RunnerLog = Join-Path $HostLogsDir 'sandbox-runner.log'
$ResultPath = Join-Path $HostLogsDir 'sandbox-result.json'

$OsArchitecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
switch ($OsArchitecture) {
    'X64' {
        $ExpectedOptLinkNames = @('x86_64', 'i386')
        $Msys2OptLinkName = 'x86_64'
        $Msys2Environment = 'ucrt64'
        $GitPackageName = 'git'
        $GitExePath = 'C:\Program Files\MSYS2\usr\bin\git.exe'
    }
    'Arm64' {
        $ExpectedOptLinkNames = @('aarch64', 'x86_64', 'i386')
        $Msys2OptLinkName = 'aarch64'
        $Msys2Environment = 'clangarm64'
        $GitPackageName = 'git'
        $GitExePath = 'C:\Program Files\MSYS2\usr\bin\git.exe'
    }
    default {
        throw "Unsupported sandbox OS architecture: $OsArchitecture"
    }
}
$CaBundlePath = 'C:\Program Files\MSYS2\usr\ssl\certs\ca-bundle.crt'
$CommonToolFeatureName = 'openssh'
$CommonToolCommandName = 'ssh'
$CommonToolVersionArguments = '-V 2>&1'
$CommonToolExePath = 'C:\Program Files\MSYS2\usr\bin\ssh.exe'

function Write-RunnerLog {
    param([string]$Message)
    $time = [DateTimeOffset]::Now.ToString('o')
    $line = "[{0}] {1}" -f $time, $Message
    Add-Content -LiteralPath $RunnerLog -Value $line -Encoding UTF8
    Write-Host $line
}

function Write-Result {
    param(
        [string]$Status,
        [string]$Message
    )

    $result = [ordered]@{
        time = [DateTimeOffset]::Now.ToString('o')
        status = $Status
        message = $Message
        workDir = $WorkDir
        log = $RunnerLog
    }
    [System.IO.File]::WriteAllText($ResultPath, ($result | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
}

function Save-FailureDiagnostics {
    param([string]$Reason)

    $diagnosticsRoot = Join-Path $HostLogsDir 'failure-diagnostics'
    New-Item -ItemType Directory -Force -Path $diagnosticsRoot | Out-Null

    $summary = [System.Collections.Generic.List[string]]::new()
    $summary.Add("Reason: $Reason")
    $summary.Add("Time: $([DateTimeOffset]::Now.ToString('o'))")

    $paths = @(
        'C:\ProgramData\WindowsZshInstaller',
        'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller',
        'C:\ProgramData\Microsoft\Windows\Start Menu\Programs',
        'C:\Program Files\MSYS2',
        'C:\opt'
    )

    foreach ($path in $paths) {
        $safeName = ($path -replace '^[A-Za-z]:\\', '' -replace '[\\/:*?"<>| ]+', '_').Trim('_')
        if (-not $safeName) {
            $safeName = 'root'
        }

        $summary.Add("")
        $summary.Add("Path: $path")
        if (-not (Test-Path -LiteralPath $path)) {
            $summary.Add("  Exists: false")
            continue
        }

        $summary.Add("  Exists: true")
        try {
            $item = Get-Item -LiteralPath $path -Force
            $summary.Add("  Attributes: $($item.Attributes)")
        } catch {
            $summary.Add("  ItemError: $($_.Exception.Message)")
        }

        try {
            $acl = Get-Acl -LiteralPath $path
            $summary.Add("  Owner: $($acl.Owner)")
            $summary.Add("  Sddl: $($acl.Sddl)")
        } catch {
            $summary.Add("  AclError: $($_.Exception.Message)")
        }

        $treePath = Join-Path $diagnosticsRoot "$safeName.tree.log"
        try {
            Get-ChildItem -LiteralPath $path -Force -Recurse -ErrorAction SilentlyContinue |
                Select-Object FullName, Length, Attributes, LastWriteTime |
                Format-Table -AutoSize |
                Out-String -Width 240 |
                Set-Content -LiteralPath $treePath -Encoding UTF8
        } catch {
            "TreeError: $($_.Exception.Message)" | Set-Content -LiteralPath $treePath -Encoding UTF8
        }
    }

    $productLogs = 'C:\ProgramData\WindowsZshInstaller\logs'
    if (Test-Path -LiteralPath $productLogs) {
        $target = Join-Path $diagnosticsRoot 'WindowsZshInstaller-logs'
        try {
            Copy-Item -LiteralPath $productLogs -Destination $target -Recurse -Force
            $summary.Add("")
            $summary.Add("Copied product logs to: $target")
        } catch {
            $summary.Add("")
            $summary.Add("CopyProductLogsError: $($_.Exception.Message)")
        }
    }

    $processPath = Join-Path $diagnosticsRoot 'processes.log'
    Get-Process |
        Sort-Object ProcessName, Id |
        Select-Object ProcessName, Id, Path |
        Format-Table -AutoSize |
        Out-String -Width 240 |
        Set-Content -LiteralPath $processPath -Encoding UTF8

    $summaryPath = Join-Path $diagnosticsRoot 'summary.log'
    [System.IO.File]::WriteAllLines($summaryPath, $summary, [System.Text.UTF8Encoding]::new($false))
    Write-RunnerLog "Saved failure diagnostics to $diagnosticsRoot"
}

function Invoke-InstallerAction {
    param(
        [string]$Action,
        [string[]]$ExtraArguments = @()
    )

    $installer = Join-Path $WorkDir 'WindowsZshInstaller.ps1'
    $logPath = Join-Path $HostLogsDir "$Action.log"
    $progressPath = Join-Path $HostLogsDir "$Action.jsonl"
    $consolePath = Join-Path $HostLogsDir "$Action.console.log"

    Write-RunnerLog "Running installer action: $Action"
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer $Action -LogPath $logPath -ProgressPath $progressPath @ExtraArguments 2>&1
    $exitCode = $LASTEXITCODE
    foreach ($line in $output) {
        Add-Content -LiteralPath $consolePath -Value ([string]$line) -Encoding UTF8
    }
    Write-RunnerLog "Installer action $Action exited with $exitCode"

    if ($exitCode -ne 0) {
        throw "Installer action $Action failed with exit code $exitCode. See $logPath and $consolePath."
    }
}

function Invoke-MsiExecForTest {
    param(
        [string]$Label,
        [string[]]$Arguments
    )

    $logPath = Join-Path $HostLogsDir ("msi-{0}.log" -f (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-')))
    $allArguments = @($Arguments + @('/L*v', $logPath))
    Write-RunnerLog "Running msiexec $Label`: $($allArguments -join ' ')"
    $process = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList $allArguments -Wait -PassThru
    $exitCode = $process.ExitCode
    Write-RunnerLog "msiexec $Label exited with $exitCode"
    if ($exitCode -ne 0) {
        throw "msiexec $Label failed with exit code $exitCode. See $logPath."
    }
}

function Stop-StaleMsiExecForTest {
    $processes = @(Get-Process -Name 'msiexec' -ErrorAction SilentlyContinue)
    if ($processes.Count -eq 0) {
        return
    }

    foreach ($process in $processes) {
        try {
            Write-RunnerLog "Stopping stale msiexec process id $($process.Id)."
            Stop-Process -Id $process.Id -Force -ErrorAction Stop
        } catch {
            Write-RunnerLog "Could not stop msiexec process id $($process.Id): $($_.Exception.Message)"
        }
    }

    Start-Sleep -Seconds 1
}

function Get-MsiPayloadPath {
    param([string]$Name)

    $path = Join-Path $PayloadMsiDir $Name
    if (-not (Test-Path -LiteralPath $path)) {
        throw "MSI payload is missing: $path"
    }
    return $path
}

function Test-ScriptFirstMsiRegistrationPackageAvailable {
    return (@(Get-ChildItem -LiteralPath $WorkDir -Filter 'WindowsZshInstaller-*.msi' -File -ErrorAction SilentlyContinue).Count -gt 0)
}

function Assert-MsiProductFiles {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $productRoot = 'C:\Program Files\Windows Zsh Installer'
    $installer = Join-Path $productRoot 'WindowsZshInstaller.ps1'
    $exists = (Test-Path -LiteralPath $productRoot) -and (Test-Path -LiteralPath $installer)
    Write-RunnerLog "$Label MSI product files exist=$exists path=$productRoot"
    if ($Expected -and -not $exists) {
        throw "$Label expected MSI product files to exist."
    }
    if (-not $Expected -and $exists) {
        throw "$Label expected MSI product files to be removed."
    }

    Assert-MsiArpEntry -Expected $Expected -Label $Label
}

function Get-ObjectPropertyValue {
    param(
        [object]$InputObject,
        [string]$Name
    )

    if (-not $InputObject) {
        return $null
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if (-not $property) {
        return $null
    }

    return $property.Value
}

function Get-MsiArpEntries {
    $roots = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )

    $entries = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) {
            continue
        }

        $entries += Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue | ForEach-Object {
            $item = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            $displayNameProperty = if ($item) { $item.PSObject.Properties['DisplayName'] } else { $null }
            if ($displayNameProperty -and $displayNameProperty.Value -eq 'Windows Zsh Installer') {
                [pscustomobject]@{
                    RegistryPath = $_.Name
                    DisplayName = $displayNameProperty.Value
                    DisplayVersion = (Get-ObjectPropertyValue -InputObject $item -Name 'DisplayVersion')
                    Publisher = (Get-ObjectPropertyValue -InputObject $item -Name 'Publisher')
                    WindowsInstaller = (Get-ObjectPropertyValue -InputObject $item -Name 'WindowsInstaller')
                    UninstallString = (Get-ObjectPropertyValue -InputObject $item -Name 'UninstallString')
                    InstallLocation = (Get-ObjectPropertyValue -InputObject $item -Name 'InstallLocation')
                }
            }
        }
    }

    return @($entries)
}

function Assert-MsiArpEntry {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $entries = @(Get-MsiArpEntries)
    Write-RunnerLog "$Label MSI ARP entry count=$($entries.Count)"
    foreach ($entry in $entries) {
        Write-RunnerLog "$Label MSI ARP entry: version=$($entry.DisplayVersion) publisher=$($entry.Publisher) windowsInstaller=$($entry.WindowsInstaller) path=$($entry.RegistryPath)"
    }

    if ($Expected -and $entries.Count -eq 0) {
        throw "$Label expected Windows Zsh Installer to be registered in Installed Apps."
    }
    if (-not $Expected -and $entries.Count -ne 0) {
        throw "$Label expected Windows Zsh Installer to be removed from Installed Apps registration."
    }
}

function Invoke-Msys2Command {
    param(
        [string]$Command,
        [string]$LogName
    )

    $launcher = "C:\opt\$Msys2OptLinkName\MSYS2\msys2_shell.cmd"
    if (-not (Test-Path -LiteralPath $launcher)) {
        throw "MSYS2 launcher is missing: $launcher"
    }

    $logPath = Join-Path $HostLogsDir $LogName
    Write-RunnerLog "Running MSYS2 launcher command: $Command"
    & $launcher -defterm -here -no-start -use-full-path "-$Msys2Environment" -shell bash -lc $Command *> $logPath
    $exitCode = $LASTEXITCODE
    Write-RunnerLog "MSYS2 launcher command exited with $exitCode"

    if ($exitCode -ne 0) {
        throw "MSYS2 launcher command failed with exit code $exitCode. See $logPath."
    }
}

function Invoke-ZshLauncherCommand {
    param(
        [string]$Command,
        [string]$LogName
    )

    $launcher = "C:\opt\$Msys2OptLinkName\MSYS2\msys2_shell.cmd"
    $logPath = Join-Path $HostLogsDir $LogName
    Write-RunnerLog "Running zsh launcher command: $Command"
    & $launcher -defterm -here -no-start -use-full-path "-$Msys2Environment" -shell zsh -lic $Command *> $logPath
    $exitCode = $LASTEXITCODE
    Write-RunnerLog "zsh launcher command exited with $exitCode"

    if ($exitCode -ne 0) {
        throw "zsh launcher command failed with exit code $exitCode. See $logPath."
    }
}

function Install-ExtraGitPackage {
    Invoke-Msys2Command -Command "pacman -S --needed --noconfirm $GitPackageName" -LogName 'extra-git-install.log'
}

function Get-WindowsTerminalExecutableForTest {
    $wtAlias = Get-Command wt.exe -ErrorAction SilentlyContinue
    if ($wtAlias -and $wtAlias.Source) {
        return $wtAlias.Source
    }

    foreach ($packageName in @('Microsoft.WindowsTerminal', 'Microsoft.WindowsTerminalPreview')) {
        $packages = @(Get-AppxPackage -Name $packageName -ErrorAction SilentlyContinue)
        foreach ($package in $packages) {
            if ($package.InstallLocation) {
                $candidate = Join-Path $package.InstallLocation 'WindowsTerminal.exe'
                if (Test-Path -LiteralPath $candidate) {
                    return $candidate
                }
            }
        }
    }

    $windowsApps = Join-Path $env:ProgramFiles 'WindowsApps'
    if (Test-Path -LiteralPath $windowsApps) {
        $candidates = @(Get-ChildItem -LiteralPath $windowsApps -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^Microsoft\.WindowsTerminal_.*__8wekyb3d8bbwe$' } |
            Sort-Object LastWriteTimeUtc -Descending)
        foreach ($candidateDir in $candidates) {
            $candidate = Join-Path $candidateDir.FullName 'WindowsTerminal.exe'
            if (Test-Path -LiteralPath $candidate) {
                return $candidate
            }
        }
    }

    return $null
}

function Add-TestUser32Type {
    if ('WindowsZshInstallerTestUser32' -as [type]) {
        return
    }

    Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class WindowsZshInstallerTestUser32
{
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
}
"@
}

function Restore-TestWindow {
    param([IntPtr]$Handle)

    if ($Handle -eq [IntPtr]::Zero) {
        return
    }

    Add-TestUser32Type
    [void][WindowsZshInstallerTestUser32]::ShowWindowAsync($Handle, 9)
    Start-Sleep -Milliseconds 200
    [void][WindowsZshInstallerTestUser32]::SetForegroundWindow($Handle)
    Start-Sleep -Milliseconds 300
}

function Get-TopLevelWindowNamesForProcess {
    param([int]$ProcessId)

    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes

    $windowCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window
    )
    $children = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        $windowCondition
    ))

    $names = New-Object System.Collections.Generic.List[string]
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker

    foreach ($window in @($children | Where-Object { $_.Current.ProcessId -eq $ProcessId })) {
        Restore-TestWindow -Handle ([IntPtr]$window.Current.NativeWindowHandle)
        if ($window.Current.Name) {
            $names.Add($window.Current.Name)
        }

        $queue = New-Object System.Collections.Generic.Queue[System.Windows.Automation.AutomationElement]
        $queue.Enqueue($window)
        while ($queue.Count -gt 0 -and $names.Count -lt 300) {
            $current = $queue.Dequeue()
            if ($current.Current.Name) {
                $names.Add($current.Current.Name)
            }

            $child = $walker.GetFirstChild($current)
            while ($child) {
                $queue.Enqueue($child)
                $child = $walker.GetNextSibling($child)
            }
        }
    }

    return @($names)
}

function Get-SafeLogLabel {
    param([string]$Label)

    $safeLabel = (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'))
    if (-not $safeLabel) {
        return 'profile'
    }
    return $safeLabel
}

function Get-WindowsTerminalUiNamesForProcess {
    param(
        [int]$ProcessId,
        [string]$Label,
        [int]$Attempt,
        [switch]$OpenDropdown
    )

    $process = Get-Process -Id $ProcessId -ErrorAction Stop
    $process.Refresh()
    if ($process.MainWindowHandle -eq 0) {
        return @()
    }

    Restore-TestWindow -Handle ([IntPtr]$process.MainWindowHandle)
    if ($OpenDropdown) {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.SendKeys]::SendWait('^+ ')
        Start-Sleep -Milliseconds 900
    }

    $names = @(Get-TopLevelWindowNamesForProcess -ProcessId $ProcessId)
    $safeLabel = Get-SafeLogLabel $Label
    $kind = if ($OpenDropdown) { 'dropdown' } else { 'names' }
    $namesPath = Join-Path $HostLogsDir ("wt-ui-{0}-{1}-attempt-{2}.log" -f $kind, $safeLabel, $Attempt)
    [System.IO.File]::WriteAllLines($namesPath, $names, [System.Text.UTF8Encoding]::new($false))

    if ($OpenDropdown) {
        [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
        Start-Sleep -Milliseconds 200
    }

    return @($names)
}

function Close-WindowsTerminalForTest {
    foreach ($process in @(Get-Process -Name 'WindowsTerminal' -ErrorAction SilentlyContinue)) {
        try {
            if ($process.MainWindowHandle -ne 0) {
                Restore-TestWindow -Handle ([IntPtr]$process.MainWindowHandle)
                [void]$process.CloseMainWindow()
            }
        } catch {
            Write-RunnerLog "Could not close Windows Terminal process $($process.Id): $($_.Exception.Message)"
        }
    }

    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Name 'WindowsTerminal' -ErrorAction SilentlyContinue)) {
            return
        }
        Start-Sleep -Milliseconds 500
    }
}

function Test-ZshProcessStartedForWindowsTerminal {
    $deadline = (Get-Date).AddSeconds(35)
    while ((Get-Date) -lt $deadline) {
        $zshProcesses = @(Get-Process -Name 'zsh' -ErrorAction SilentlyContinue)
        if ($zshProcesses.Count -gt 0) {
            Write-RunnerLog "Windows Terminal launch produced zsh process id(s): $($zshProcesses.Id -join ', ')"
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Write-WindowsTerminalProfileDiagnostics {
    param([string]$Label)

    $safeLabel = Get-SafeLogLabel $Label
    $diagPath = Join-Path $HostLogsDir ("wt-fragment-diagnostics-{0}.log" -f $safeLabel)
    $lines = [System.Collections.Generic.List[string]]::new()

    $lines.Add("Label: $Label")
    $lines.Add("User: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)")
    $lines.Add("TerminalExe: $(Get-WindowsTerminalExecutableForTest)")
    $lines.Add("Date: $((Get-Date).ToString('o'))")
    $lines.Add('')

    $paths = @(
        'C:\ProgramData\Microsoft\Windows Terminal\Fragments',
        'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller',
        'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json',
        'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\msys2.ico',
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\WindowsZshInstaller'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json'),
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json')
    )

    foreach ($path in $paths) {
        $lines.Add("PATH: $path")
        $exists = Test-Path -LiteralPath $path
        $lines.Add("  Exists: $exists")
        if ($exists) {
            try {
                $item = Get-Item -LiteralPath $path -Force
                $lines.Add("  Type: $($item.GetType().FullName)")
                $lines.Add("  Attributes: $($item.Attributes)")
                $lines.Add("  Length: $($item.Length)")
                $lines.Add("  LastWriteTime: $($item.LastWriteTime.ToString('o'))")
            } catch {
                $lines.Add("  ItemError: $($_.Exception.Message)")
            }
            try {
                $acl = Get-Acl -LiteralPath $path
                $lines.Add("  Owner: $($acl.Owner)")
                $lines.Add("  Sddl: $($acl.Sddl)")
            } catch {
                $lines.Add("  AclError: $($_.Exception.Message)")
            }
            $contentItem = Get-Item -LiteralPath $path -Force
            if (-not $contentItem.PSIsContainer -and $contentItem.Extension -in @('.json', '.txt', '.log')) {
                try {
                    $lines.Add('  Content:')
                    $lines.Add((Get-Content -LiteralPath $path -Raw))
                } catch {
                    $lines.Add("  ContentError: $($_.Exception.Message)")
                }
            } elseif (-not $contentItem.PSIsContainer) {
                $lines.Add('  Content: <binary or non-text content omitted>')
            }
        }
        $lines.Add('')
    }

    try {
        $package = Get-AppxPackage -Name 'Microsoft.WindowsTerminal' -ErrorAction SilentlyContinue
        $lines.Add('Windows Terminal AppX:')
        if ($package) {
            $lines.Add(($package | Format-List * | Out-String))
        } else {
            $lines.Add('  Not found')
        }
    } catch {
        $lines.Add("Windows Terminal AppX error: $($_.Exception.Message)")
    }

    [System.IO.File]::WriteAllLines($diagPath, $lines, [System.Text.UTF8Encoding]::new($false))

    $icaclsPath = Join-Path $HostLogsDir ("wt-fragment-icacls-{0}.log" -f $safeLabel)
    & cmd.exe /d /c 'icacls "C:\ProgramData\Microsoft\Windows Terminal\Fragments" /T' *> $icaclsPath
}

function Assert-WindowsTerminalProfileLaunch {
    param([string]$Label)

    $terminalExe = Get-WindowsTerminalExecutableForTest
    if (-not $terminalExe) {
        throw "$Label expected Windows Terminal to be installed."
    }

    Write-WindowsTerminalProfileDiagnostics -Label $Label

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        Close-WindowsTerminalForTest
        foreach ($zshProcess in @(Get-Process -Name 'zsh' -ErrorAction SilentlyContinue)) {
            Write-RunnerLog "$Label found pre-existing zsh process $($zshProcess.Id) before WT launch; ignoring because Sandbox test should be fresh."
        }

        Write-RunnerLog "$Label opening Windows Terminal dropdown, attempt $attempt`: $terminalExe"
        Start-Process -FilePath $terminalExe | Out-Null

        $deadline = (Get-Date).AddSeconds(35)
        $listed = $false
        while ((Get-Date) -lt $deadline) {
            $processes = @(Get-Process -Name 'WindowsTerminal' -ErrorAction SilentlyContinue)
            foreach ($process in $processes) {
                $process.Refresh()
                if ($process.MainWindowHandle -eq 0) {
                    continue
                }

                $names = @(Get-WindowsTerminalUiNamesForProcess -ProcessId $process.Id -Label $Label -Attempt $attempt -OpenDropdown)
                $text = $names -join "`n"
                if ($text -match 'Zsh Prompt') {
                    Write-RunnerLog "$Label Windows Terminal dropdown exposes Zsh Prompt on attempt $attempt."
                    $listed = $true
                    break
                }
            }

            if ($listed) { break }
            Start-Sleep -Seconds 1
        }

        Close-WindowsTerminalForTest
        if (-not $listed) {
            Write-RunnerLog "$Label Windows Terminal dropdown UIA did not expose Zsh Prompt on attempt $attempt; trying direct profile launch."
        }

        Write-RunnerLog "$Label launching Windows Terminal with Zsh Prompt profile, attempt $attempt`: $terminalExe"
        Start-Process -FilePath $terminalExe -ArgumentList '-p "Zsh Prompt"' | Out-Null

        if (Test-ZshProcessStartedForWindowsTerminal) {
            Write-RunnerLog "$Label Windows Terminal launched the Zsh Prompt profile and started zsh on attempt $attempt."
            Close-WindowsTerminalForTest
            return
        }

        $deadline = (Get-Date).AddSeconds(35)
        while ((Get-Date) -lt $deadline) {
            $processes = @(Get-Process -Name 'WindowsTerminal' -ErrorAction SilentlyContinue)
            foreach ($process in $processes) {
                $process.Refresh()
                if ($process.MainWindowHandle -eq 0) {
                    continue
                }

                $names = @(Get-WindowsTerminalUiNamesForProcess -ProcessId $process.Id -Label "$Label-launch" -Attempt $attempt)
                $text = $names -join "`n"
                if ($text -match 'Zsh Prompt|WDAGUtilityAccount|MINGW|MSYS|UCRT|zsh') {
                    Write-RunnerLog "$Label Windows Terminal launched and exposed zsh/profile UI text on attempt $attempt."
                    Close-WindowsTerminalForTest
                    return
                }
            }

            Start-Sleep -Seconds 1
        }
    }

    Close-WindowsTerminalForTest
    throw "$Label Windows Terminal did not list and launch the Zsh Prompt profile interactively."
}

function Assert-WindowsTerminalProfileRemovedFromUi {
    param([string]$Label)

    $terminalExe = Get-WindowsTerminalExecutableForTest
    if (-not $terminalExe) {
        throw "$Label expected Windows Terminal to be installed."
    }

    Close-WindowsTerminalForTest
    Write-RunnerLog "$Label launching Windows Terminal after removing Zsh Prompt profile."
    Start-Process -FilePath $terminalExe | Out-Null

    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        $processes = @(Get-Process -Name 'WindowsTerminal' -ErrorAction SilentlyContinue)
        foreach ($process in $processes) {
            $process.Refresh()
            if ($process.MainWindowHandle -eq 0) {
                continue
            }

            $names = @(Get-WindowsTerminalUiNamesForProcess -ProcessId $process.Id -Label $Label -Attempt 1 -OpenDropdown)
            $text = $names -join "`n"
            Close-WindowsTerminalForTest
            if ($text -match 'Zsh Prompt') {
                throw "$Label Windows Terminal still exposes Zsh Prompt after fragment removal."
            }
            Write-RunnerLog "$Label Windows Terminal UI no longer exposes Zsh Prompt after fragment removal."
            return
        }

        Start-Sleep -Seconds 1
    }

    Close-WindowsTerminalForTest
    throw "$Label Windows Terminal did not open for removal verification."
}

function Get-LatestWindowsTerminalBundleUrl {
    Write-RunnerLog 'Querying GitHub for latest Windows Terminal MSIX bundle.'
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/terminal/releases/latest' -UseBasicParsing
    $asset = @($release.assets |
        Where-Object {
            $_.name -match '^Microsoft\.WindowsTerminal_.*_8wekyb3d8bbwe\.msixbundle$' -and
            $_.name -notmatch 'PreinstallKit'
        } |
        Select-Object -First 1)

    if (-not $asset) {
        throw 'Could not find a Windows Terminal MSIX bundle in the latest GitHub release.'
    }

    return [string]$asset.browser_download_url
}

function Get-TestPackageArchitectureName {
    switch ($OsArchitecture) {
        'X64' { return 'x64' }
        'Arm64' { return 'arm64' }
        default { throw "Unsupported architecture for WT AppX dependency test: $OsArchitecture" }
    }
}

function Get-LatestMicrosoftUiXaml28PackageUrl {
    $architecture = Get-TestPackageArchitectureName
    Write-RunnerLog "Querying GitHub for latest Microsoft.UI.Xaml.2.8 $architecture package."

    $releases = @(Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/microsoft-ui-xaml/releases?per_page=100' -UseBasicParsing)
    foreach ($release in $releases) {
        if ([string]$release.tag_name -notmatch '^v2\.8') {
            continue
        }

        $asset = @($release.assets |
            Where-Object { $_.name -ieq "Microsoft.UI.Xaml.2.8.$architecture.appx" } |
            Select-Object -First 1)

        if ($asset) {
            return [string]$asset.browser_download_url
        }
    }

    $fallback = "https://github.com/microsoft/microsoft-ui-xaml/releases/download/v2.8.6/Microsoft.UI.Xaml.2.8.$architecture.appx"
    Write-RunnerLog "Could not find Microsoft.UI.Xaml.2.8.$architecture.appx through the releases API; falling back to $fallback"
    return $fallback
}

function Invoke-AppxInstallForTest {
    param(
        [string]$Path,
        [string]$Label
    )

    Write-RunnerLog "Installing AppX package ($Label): $Path"
    try {
        Add-AppxPackage -Path $Path
    } catch {
        $message = $_.Exception.Message
        if ($message -match 'ActivityId\]\s+([0-9a-fA-F-]+)') {
            $activityId = $matches[1]
            $logPath = Join-Path $HostLogsDir ("appx-$Label-$activityId.log" -replace '[^A-Za-z0-9_.-]', '-')
            try {
                Get-AppPackageLog -ActivityID $activityId *> $logPath
                Write-RunnerLog "Captured AppX deployment log: $logPath"
            } catch {
                Write-RunnerLog "Could not capture AppX deployment log for $activityId`: $($_.Exception.Message)"
            }
        }
        throw
    }
}

function Install-WindowsTerminalDependenciesForTest {
    if (Get-AppxPackage -Name 'Microsoft.UI.Xaml.2.8' -ErrorAction SilentlyContinue) {
        Write-RunnerLog 'Microsoft.UI.Xaml.2.8 is already installed.'
        return
    }

    $architecture = Get-TestPackageArchitectureName
    $localDependency = $null
    if (Test-Path -LiteralPath $PayloadOutsideDir) {
        $localDependency = @(Get-ChildItem -LiteralPath $PayloadOutsideDir -File -Force |
            Where-Object { $_.Name -ieq "Microsoft.UI.Xaml.2.8.$architecture.appx" } |
            Select-Object -First 1)
    }

    if (-not $localDependency) {
        New-Item -ItemType Directory -Force -Path $PayloadOutsideDir | Out-Null
        $url = Get-LatestMicrosoftUiXaml28PackageUrl
        $fileName = Split-Path -Leaf ([Uri]$url).AbsolutePath
        $destination = Join-Path $PayloadOutsideDir $fileName
        Write-RunnerLog "Downloading Microsoft.UI.Xaml.2.8 dependency: $fileName"
        Invoke-WebRequest -Uri $url -OutFile $destination -UseBasicParsing
        $localDependency = Get-Item -LiteralPath $destination
    }

    Invoke-AppxInstallForTest -Path $localDependency.FullName -Label 'Microsoft.UI.Xaml.2.8'
}

function Download-WindowsTerminalBundleForTest {
    New-Item -ItemType Directory -Force -Path $PayloadOutsideDir | Out-Null
    $url = Get-LatestWindowsTerminalBundleUrl
    $fileName = Split-Path -Leaf ([Uri]$url).AbsolutePath
    $destination = Join-Path $PayloadOutsideDir $fileName
    Write-RunnerLog "Downloading Windows Terminal MSIX bundle: $fileName"
    Invoke-WebRequest -Uri $url -OutFile $destination -UseBasicParsing
    return Get-Item -LiteralPath $destination
}

function Install-WindowsTerminalForTest {
    if (-not $InstallWindowsTerminal) {
        return
    }

    Write-RunnerLog 'Preparing Windows Terminal for with-WT Sandbox test.'
    $existingTerminal = Get-WindowsTerminalExecutableForTest
    if ($existingTerminal) {
        Write-RunnerLog "Windows Terminal is already available: $existingTerminal"
        return
    }

    $packages = @()
    if (Test-Path -LiteralPath $PayloadOutsideDir) {
        $packages = @(Get-ChildItem -LiteralPath $PayloadOutsideDir -File -Force |
            Where-Object { $_.Extension -in @('.msixbundle', '.msix', '.appx', '.appxbundle') } |
            Sort-Object @{ Expression = { if ($_.Name -match 'WindowsTerminal|Microsoft\.Terminal|Microsoft\.WindowsTerminal') { 1 } else { 0 } } }, Name)
    }

    $terminalPackages = @($packages | Where-Object { $_.Name -match 'WindowsTerminal|Microsoft\.Terminal|Microsoft\.WindowsTerminal' })

    if ($terminalPackages.Count -gt 0) {
        Install-WindowsTerminalDependenciesForTest
        foreach ($package in $terminalPackages) {
            Invoke-AppxInstallForTest -Path $package.FullName -Label $package.BaseName
        }
    } elseif (Get-Command winget.exe -ErrorAction SilentlyContinue) {
        Write-RunnerLog 'No local WT AppX package found; trying winget install Microsoft.WindowsTerminal.'
        & winget.exe install --id Microsoft.WindowsTerminal --source winget --accept-package-agreements --accept-source-agreements *> (Join-Path $HostLogsDir 'winget-wt-install.log')
        if ($LASTEXITCODE -ne 0) {
            throw 'winget failed to install Windows Terminal. See winget-wt-install.log.'
        }
    } else {
        Write-RunnerLog 'No local WT package or winget.exe found; trying GitHub release download.'
        Install-WindowsTerminalDependenciesForTest
        $downloaded = Download-WindowsTerminalBundleForTest
        Invoke-AppxInstallForTest -Path $downloaded.FullName -Label 'Microsoft.WindowsTerminal'
    }

    $terminalExe = Get-WindowsTerminalExecutableForTest
    if (-not $terminalExe) {
        throw 'Windows Terminal install finished, but WindowsTerminal.exe is still unavailable.'
    }
    Write-RunnerLog "Windows Terminal is available for with-WT Sandbox test: $terminalExe"
}

function Assert-ExtraGitPackage {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $exists = Test-Path -LiteralPath $GitExePath
    Write-RunnerLog "$Label git path exists=$exists path=$GitExePath"

    if ($Expected -and -not $exists) {
        throw "$Label expected extra Git package to exist at $GitExePath"
    }
    if (-not $Expected -and $exists) {
        throw "$Label expected extra Git package to be removed, but found $GitExePath"
    }

    if ($Expected) {
        $versionLog = Join-Path $HostLogsDir ("extra-git-version-{0}.log" -f (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-')))
        Invoke-ZshLauncherCommand -Command 'command -v git; git --version' -LogName (Split-Path -Leaf $versionLog)
        if ($LASTEXITCODE -ne 0) {
            throw "$Label Git version probe failed. See $versionLog."
        }

        $httpsLog = Join-Path $HostLogsDir ("extra-git-https-{0}.log" -f (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-')))
        Invoke-ZshLauncherCommand -Command 'git ls-remote https://github.com/msys2/msys2-installer.git HEAD' -LogName (Split-Path -Leaf $httpsLog)
        if ($LASTEXITCODE -ne 0) {
            throw "$Label Git HTTPS probe failed. See $httpsLog."
        }
    }
}

function Assert-CaBundle {
    param([string]$Label)

    Write-RunnerLog "$Label checking CA bundle: $CaBundlePath"
    if (-not (Test-Path -LiteralPath $CaBundlePath)) {
        throw "$Label expected CA bundle to exist: $CaBundlePath"
    }

    $item = Get-Item -LiteralPath $CaBundlePath
    if ($item.Length -le 0) {
        throw "$Label CA bundle is empty: $CaBundlePath"
    }
}

function Assert-CurlHttps {
    param([string]$Label)

    $logName = "curl-https-{0}.log" -f (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'))
    Invoke-ZshLauncherCommand -Command 'command -v curl; curl --version; curl --fail --silent --show-error --location --max-time 60 --head https://github.com/' -LogName $logName
}

function Assert-ZshNewUserStartupPath {
    param([string]$Label)

    $safeLabel = (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'))
    if (-not $safeLabel) {
        $safeLabel = 'probe'
    }
    $logName = "zsh-newuser-path-{0}.log" -f $safeLabel
    $command = @'
set -u
probe_home="$(mktemp -d /tmp/wzi-zsh-newuser.XXXXXX)"
probe_log="/tmp/wzi-zsh-newuser-probe.log"
printf "q\n" | HOME="$probe_home" ZDOTDIR="$probe_home" zsh -i >"$probe_log" 2>&1
zsh_status=$?
cat "$probe_log"
printf "zsh_status=%s\n" "$zsh_status"
printf "PATH=%s\n" "$PATH"
command -v rm
if grep -F "command not found: rm" "$probe_log" >/dev/null; then
  rm -rf "$probe_home" "$probe_log"
  exit 97
fi
rm -rf "$probe_home" "$probe_log"
exit 0
'@
    Invoke-Msys2Command -Command $command -LogName $logName
}

function Assert-CommonToolFeature {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $installState = 'C:\ProgramData\WindowsZshInstaller\install-state.json'
    if (-not (Test-Path -LiteralPath $installState)) {
        throw "$Label install state marker was not created."
    }

    $state = Get-Content -LiteralPath $installState -Raw | ConvertFrom-Json
    if (-not $state.optionalFeatures.PSObject.Properties['commonTools']) {
        throw "$Label install state is missing optionalFeatures.commonTools."
    }
    if (-not $state.optionalFeatures.commonTools.PSObject.Properties[$CommonToolFeatureName]) {
        throw "$Label install state is missing common tool feature: $CommonToolFeatureName."
    }
    if ([bool]$state.optionalFeatures.commonTools.$CommonToolFeatureName -ne $Expected) {
        throw "$Label common tool state for $CommonToolFeatureName does not match expected=$Expected."
    }

    $exists = Test-Path -LiteralPath $CommonToolExePath
    Write-RunnerLog "$Label common tool path exists=$exists path=$CommonToolExePath"
    if ($Expected -and -not $exists) {
        throw "$Label expected common tool package to exist at $CommonToolExePath"
    }
    if (-not $Expected -and $exists) {
        throw "$Label expected common tool package to be removed, but found $CommonToolExePath"
    }

    if ($Expected) {
        $logName = "common-tool-{0}-{1}.log" -f $CommonToolFeatureName, (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'))
        Invoke-ZshLauncherCommand -Command "command -v $CommonToolCommandName; $CommonToolCommandName $CommonToolVersionArguments" -LogName $logName
    }
}

function Get-InstallStateForTest {
    param([string]$Label)

    $installState = 'C:\ProgramData\WindowsZshInstaller\install-state.json'
    if (-not (Test-Path -LiteralPath $installState)) {
        throw "$Label install state marker was not created."
    }

    return (Get-Content -LiteralPath $installState -Raw | ConvertFrom-Json)
}

function Assert-EnvironmentProfileFeatures {
    param(
        [string[]]$ExpectedNames,
        [string]$Label
    )

    $knownProfiles = [ordered]@{
        msys = [pscustomobject]@{ ShortcutName = 'Zsh Prompt (MSYS).lnk'; ShellArg = 'msys' }
        mingw32 = [pscustomobject]@{ ShortcutName = 'Zsh Prompt (MINGW32).lnk'; ShellArg = 'mingw32' }
        mingw64 = [pscustomobject]@{ ShortcutName = 'Zsh Prompt (MINGW64).lnk'; ShellArg = 'mingw64' }
        clang64 = [pscustomobject]@{ ShortcutName = 'Zsh Prompt (CLANG64).lnk'; ShellArg = 'clang64' }
        clangarm64 = [pscustomobject]@{ ShortcutName = 'Zsh Prompt (CLANGARM64).lnk'; ShellArg = 'clangarm64' }
    }

    $expected = @{}
    foreach ($name in $ExpectedNames) {
        $expected[$name] = $true
    }

    $state = Get-InstallStateForTest -Label $Label
    if (-not $state.optionalFeatures.PSObject.Properties['environmentProfiles']) {
        throw "$Label install state is missing optionalFeatures.environmentProfiles."
    }

    $programs = [Environment]::GetFolderPath('CommonPrograms')
    $wsh = New-Object -ComObject WScript.Shell
    foreach ($name in $knownProfiles.Keys) {
        $definition = $knownProfiles[$name]
        $shouldExist = [bool]$expected[$name]
        $shortcutPath = Join-Path $programs $definition.ShortcutName
        $exists = Test-Path -LiteralPath $shortcutPath
        Write-RunnerLog "$Label environment profile $name exists=$exists path=$shortcutPath"

        if ($shouldExist -and -not $exists) {
            throw "$Label expected environment profile shortcut to exist: $shortcutPath"
        }
        if (-not $shouldExist -and $exists) {
            throw "$Label expected environment profile shortcut to be absent: $shortcutPath"
        }

        if (-not $state.optionalFeatures.environmentProfiles.PSObject.Properties[$name]) {
            throw "$Label install state is missing environment profile: $name."
        }
        if ([bool]$state.optionalFeatures.environmentProfiles.$name -ne $shouldExist) {
            throw "$Label environment profile state for $name does not match expected=$shouldExist."
        }

        if ($exists) {
            $shortcut = $wsh.CreateShortcut($shortcutPath)
            if ($shortcut.TargetPath -notmatch 'msys2_shell\.cmd' -or
                $shortcut.Arguments -notmatch ('-' + [regex]::Escape($definition.ShellArg)) -or
                $shortcut.Arguments -notmatch '-shell zsh') {
                throw "$Label environment profile shortcut has unexpected launcher: Target=$($shortcut.TargetPath) Args=$($shortcut.Arguments)"
            }
        }
    }
}

function Assert-ExplorerContextMenuFeature {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $verbName = 'WindowsZshInstaller.OpenZshPromptHere'
    $keys = @(
        [pscustomobject]@{ Path = "HKLM:\Software\Classes\Directory\Background\shell\$verbName"; Token = '%V' },
        [pscustomobject]@{ Path = "HKLM:\Software\Classes\Directory\shell\$verbName"; Token = '%1' },
        [pscustomobject]@{ Path = "HKLM:\Software\Classes\Drive\shell\$verbName"; Token = '%1' }
    )

    foreach ($entry in $keys) {
        $exists = Test-Path -LiteralPath $entry.Path
        Write-RunnerLog "$Label Explorer context menu exists=$exists path=$($entry.Path)"
        if ($Expected -and -not $exists) {
            throw "$Label expected Explorer context menu key to exist: $($entry.Path)"
        }
        if (-not $Expected -and $exists) {
            throw "$Label expected Explorer context menu key to be absent: $($entry.Path)"
        }

        $commandKey = Join-Path $entry.Path 'command'
        if ($Expected) {
            $muiVerb = (Get-ItemProperty -LiteralPath $entry.Path -Name 'MUIVerb').MUIVerb
            $command = (Get-Item -LiteralPath $commandKey).GetValue('')
            if ($muiVerb -ne 'Open Zsh Prompt here' -or
                $command -notmatch 'msys2_shell\.cmd' -or
                $command -notmatch '-shell zsh' -or
                $command -notmatch [regex]::Escape($entry.Token)) {
                throw "$Label Explorer context menu command is unexpected: MUIVerb=$muiVerb Command=$command"
            }
        }
    }
}

function Assert-ShAssociationFeature {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $key = 'HKLM:\Software\Classes\SystemFileAssociations\.sh\shell\WindowsZshInstaller.RunWithZsh'
    $commandKey = Join-Path $key 'command'
    $wrapper = 'C:\ProgramData\WindowsZshInstaller\bin\run-sh-with-zsh.cmd'
    $exists = Test-Path -LiteralPath $key
    $wrapperExists = Test-Path -LiteralPath $wrapper
    Write-RunnerLog "$Label .sh association exists=$exists wrapperExists=$wrapperExists"

    if ($Expected -and (-not $exists -or -not $wrapperExists)) {
        throw "$Label expected .sh association key and wrapper to exist."
    }
    if (-not $Expected -and ($exists -or $wrapperExists)) {
        throw "$Label expected .sh association key and wrapper to be absent."
    }

    if ($Expected) {
        $muiVerb = (Get-ItemProperty -LiteralPath $key -Name 'MUIVerb').MUIVerb
        $command = (Get-Item -LiteralPath $commandKey).GetValue('')
        if ($muiVerb -ne 'Run with Zsh' -or
            $command -notmatch [regex]::Escape($wrapper) -or
            $command -notmatch '%1') {
            throw "$Label .sh association command is unexpected: MUIVerb=$muiVerb Command=$command"
        }

        $scriptPath = Join-Path $env:TEMP "wzi-sh-association-$Label.sh"
        $logPath = Join-Path $HostLogsDir "sh-association-$Label.log"
        [System.IO.File]::WriteAllText($scriptPath, 'print -r SH_ASSOC_OK', [System.Text.UTF8Encoding]::new($false))
        & $wrapper $scriptPath *> $logPath
        if ($LASTEXITCODE -ne 0) {
            throw "$Label .sh wrapper probe failed with exit code $LASTEXITCODE. See $logPath."
        }
        $probe = Get-Content -LiteralPath $logPath -Raw
        if ($probe -notmatch 'SH_ASSOC_OK') {
            throw "$Label .sh wrapper probe did not run through zsh. See $logPath."
        }
    }
}

function Get-ShellItemVerbNames {
    param([string]$Path)

    $shell = New-Object -ComObject Shell.Application
    try {
        $parent = Split-Path -Parent $Path
        $leaf = Split-Path -Leaf $Path
        $folder = $shell.Namespace($parent)
        if (-not $folder) {
            throw "Shell namespace could not open parent: $parent"
        }

        $item = $folder.ParseName($leaf)
        if (-not $item) {
            throw "Shell namespace could not parse item: $Path"
        }

        $names = @()
        foreach ($verb in @($item.Verbs())) {
            $name = ([string]$verb.Name()).Replace('&', '').Trim()
            if ($name) {
                $names += $name
            }
        }
        return @($names)
    } finally {
        if ($shell) {
            [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) | Out-Null
        }
    }
}

function Assert-ShellUiVerbsForAdvancedIntegrations {
    param(
        [bool]$Expected,
        [string]$Label
    )

    $safeLabel = (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'))
    if (-not $safeLabel) {
        $safeLabel = 'shell-ui'
    }
    $logPath = Join-Path $HostLogsDir "shell-ui-verbs-$safeLabel.log"

    $parent = Join-Path $env:TEMP "wzi-shell-ui-$safeLabel"
    $directoryPath = Join-Path $parent 'TargetFolder'
    $scriptPath = Join-Path $parent 'target-script.sh'
    New-Item -ItemType Directory -Force -Path $directoryPath | Out-Null
    [System.IO.File]::WriteAllText($scriptPath, 'print -r SHELL_UI_OK', [System.Text.UTF8Encoding]::new($false))

    Start-Sleep -Seconds 2
    $directoryVerbs = @(Get-ShellItemVerbNames -Path $directoryPath)
    $scriptVerbs = @(Get-ShellItemVerbNames -Path $scriptPath)

    $lines = @(
        "Label: $Label",
        "Expected: $Expected",
        "Directory: $directoryPath",
        "DirectoryVerbs:",
        ($directoryVerbs | ForEach-Object { "  $_" }),
        "Script: $scriptPath",
        "ScriptVerbs:",
        ($scriptVerbs | ForEach-Object { "  $_" })
    )
    [System.IO.File]::WriteAllLines($logPath, [string[]]$lines, [System.Text.UTF8Encoding]::new($false))

    $hasExplorerVerb = $directoryVerbs -contains 'Open Zsh Prompt here'
    $hasShVerb = $scriptVerbs -contains 'Run with Zsh'
    Write-RunnerLog "$Label shell UI verbs: explorer=$hasExplorerVerb sh=$hasShVerb"

    if ($Expected -and (-not $hasExplorerVerb -or -not $hasShVerb)) {
        throw "$Label expected shell UI verbs to be visible. See $logPath."
    }
    if (-not $Expected -and ($hasExplorerVerb -or $hasShVerb)) {
        throw "$Label expected shell UI verbs to be absent. See $logPath."
    }
}

function Assert-RuntimeMounts {
    $logName = 'runtime-mounts.log'
    $bash = 'C:\Program Files\MSYS2\usr\bin\bash.exe'
    $logPath = Join-Path $HostLogsDir $logName
    Write-RunnerLog 'Checking MSYS2 usertemp runtime mounts.'
    $mountOutput = & $bash -lc 'mount' 2>&1
    $exitCode = $LASTEXITCODE
    foreach ($line in $mountOutput) {
        Add-Content -LiteralPath $logPath -Value ([string]$line) -Encoding UTF8
    }
    if ($exitCode -ne 0) {
        throw "mount command failed with exit code $exitCode. See $logPath."
    }

    $mountText = ($mountOutput | ForEach-Object { [string]$_ }) -join "`n"
    foreach ($mountPoint in @('/tmp', '/var/tmp', '/dev/shm', '/dev/mqueue')) {
        $pattern = '\son\s+' + [regex]::Escape($mountPoint) + '\s+type\s+\S+\s+\([^)]*\busertemp\b'
        if ($mountText -notmatch $pattern) {
            throw "Missing usertemp mount for $mountPoint. See $logPath."
        }
    }
}

function Assert-NoMsys2RootUserState {
    $homeRoot = 'C:\Program Files\MSYS2\home'
    if (-not (Test-Path -LiteralPath $homeRoot)) {
        return
    }

    $children = @(Get-ChildItem -LiteralPath $homeRoot -Force -ErrorAction SilentlyContinue)
    if ($children.Count -gt 0) {
        $names = ($children | Select-Object -ExpandProperty Name) -join ', '
        throw "MSYS2 machine root should not contain per-user home entries: $names"
    }
}

function Assert-ShimDirectoryAcl {
    $shimRoot = 'C:\ProgramData\WindowsZshInstaller\bin'
    if (-not (Test-Path -LiteralPath $shimRoot)) {
        throw "Shim directory is missing: $shimRoot"
    }

    $acl = Get-Acl -LiteralPath $shimRoot
    $writeRights = [System.Security.AccessControl.FileSystemRights]::WriteData `
        -bor [System.Security.AccessControl.FileSystemRights]::AppendData `
        -bor [System.Security.AccessControl.FileSystemRights]::WriteAttributes `
        -bor [System.Security.AccessControl.FileSystemRights]::WriteExtendedAttributes `
        -bor [System.Security.AccessControl.FileSystemRights]::Delete `
        -bor [System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles `
        -bor [System.Security.AccessControl.FileSystemRights]::ChangePermissions `
        -bor [System.Security.AccessControl.FileSystemRights]::TakeOwnership
    $ordinaryUserPatterns = @(
        'Everyone',
        'S-1-1-0',
        'BUILTIN\\Users',
        'S-1-5-32-545',
        'NT AUTHORITY\\Authenticated Users',
        'S-1-5-11'
    )
    $ordinaryUserSids = @(
        'S-1-1-0',
        'S-1-5-11',
        'S-1-5-32-545'
    )

    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
            continue
        }

        $identity = [string]$rule.IdentityReference
        $sid = $null
        try {
            $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {
        }
        $isOrdinaryUser = $ordinaryUserSids -contains $sid
        foreach ($pattern in $ordinaryUserPatterns) {
            if ($identity -match $pattern) {
                $isOrdinaryUser = $true
                break
            }
        }
        if (-not $isOrdinaryUser) {
            continue
        }

        if (($rule.FileSystemRights -band $writeRights) -ne 0) {
            throw "Shim directory grants write-like rights to $identity`: $($rule.FileSystemRights)"
        }
    }
}

function Assert-Installed {
    param(
        [bool]$ExpectCommandShim,
        [bool]$ExpectWindowsTerminalProfile
    )

    Write-RunnerLog 'Asserting installed state.'

    $paths = @(
        'C:\Program Files\MSYS2\usr\bin\bash.exe',
        'C:\Program Files\MSYS2\usr\bin\zsh.exe',
        'C:\Program Files\MSYS2\etc\nsswitch.conf',
        'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Zsh Prompt.lnk',
        'C:\opt'
    )
    if ($ExpectCommandShim) {
        $paths += 'C:\ProgramData\WindowsZshInstaller\bin\zsh.cmd'
    }
    if ($ExpectWindowsTerminalProfile) {
        $paths += 'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json'
    }
    foreach ($linkName in $ExpectedOptLinkNames) {
        $paths += "C:\opt\$linkName"
    }

    foreach ($path in $paths) {
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Expected path is missing: $path"
        }
    }

    $officialUserShortcuts = Join-Path ([Environment]::GetFolderPath('Programs')) 'MSYS2'
    if (Test-Path -LiteralPath $officialUserShortcuts) {
        throw "MSYS2 base archive should not create a per-user Start Menu folder: $officialUserShortcuts"
    }

    $nsswitch = Get-Content -LiteralPath 'C:\Program Files\MSYS2\etc\nsswitch.conf' -Raw
    if ($nsswitch -notmatch '(?m)^\s*db_home\s*:\s*windows\s*$') {
        throw 'nsswitch.conf does not contain db_home: windows.'
    }

    $zshrc = 'C:\Program Files\MSYS2\etc\zsh\zshrc'
    if (-not (Test-Path -LiteralPath $zshrc)) {
        throw 'Machine-level zshrc was not created.'
    }

    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $hasShimPath = $machinePath -match [regex]::Escape('C:\ProgramData\WindowsZshInstaller\bin')
    if ($ExpectCommandShim -and -not $hasShimPath) {
        throw 'Machine PATH does not contain the zsh shim directory.'
    }
    if (-not $ExpectCommandShim -and $hasShimPath) {
        throw 'Machine PATH should not contain the optional zsh shim directory.'
    }
    if (-not $ExpectCommandShim -and (Test-Path -LiteralPath 'C:\ProgramData\WindowsZshInstaller\bin\zsh.cmd')) {
        throw 'Optional zsh shim should not be created by default.'
    }

    $wtFragment = 'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json'
    $hasWtFragment = Test-Path -LiteralPath $wtFragment
    if ($ExpectWindowsTerminalProfile -and -not $hasWtFragment) {
        throw 'Windows Terminal profile fragment should exist.'
    }
    if (-not $ExpectWindowsTerminalProfile -and $hasWtFragment) {
        throw 'Windows Terminal profile fragment should not exist.'
    }
    if ($ExpectWindowsTerminalProfile) {
        $fragmentText = Get-Content -LiteralPath $wtFragment -Raw
        if ($fragmentText -notmatch 'Zsh Prompt' -or
            $fragmentText -notmatch 'msys2_shell\.cmd' -or
            $fragmentText -notmatch '-use-full-path') {
            throw 'Windows Terminal profile fragment does not contain the expected zsh launcher.'
        }
    }

    $installState = 'C:\ProgramData\WindowsZshInstaller\install-state.json'
    if (-not (Test-Path -LiteralPath $installState)) {
        throw 'Install state marker was not created.'
    }
    $state = Get-Content -LiteralPath $installState -Raw | ConvertFrom-Json
    if (-not $state.installedVersion) {
        throw 'Install state marker does not contain installedVersion.'
    }
    if ([bool]$state.optionalFeatures.commandShim -ne $ExpectCommandShim) {
        throw 'Install state commandShim flag does not match expected state.'
    }
    if ([bool]$state.optionalFeatures.windowsTerminalProfile -ne $ExpectWindowsTerminalProfile) {
        throw 'Install state windowsTerminalProfile flag does not match expected state.'
    }

    $probeLog = Join-Path $HostLogsDir 'zsh-probe.log'
    $launcher = "C:\opt\$Msys2OptLinkName\MSYS2\msys2_shell.cmd"
    & $launcher -defterm -here -no-start "-$Msys2Environment" -shell zsh -lic 'echo ZSH_VERSION=$ZSH_VERSION; echo HOME=$HOME; echo ROOT=$(cygpath -w /); command -v zsh' *> $probeLog
    if ($LASTEXITCODE -ne 0) {
        throw "zsh probe failed. See $probeLog."
    }

    if ($ExpectCommandShim) {
        $shimProbeLog = Join-Path $HostLogsDir 'zsh-shim-probe.log'
        $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $env:Path = (($machinePath, $userPath) -join ';')
        & cmd.exe /d /c 'zsh -lc "echo SHIM_OK; command -v zsh"' *> $shimProbeLog
        if ($LASTEXITCODE -ne 0) {
            throw "zsh command shim probe failed. See $shimProbeLog."
        }

        $shimProbe = Get-Content -LiteralPath $shimProbeLog -Raw
        if ($shimProbe -notmatch 'SHIM_OK') {
            throw "zsh command shim probe did not run zsh. See $shimProbeLog."
        }

        Assert-ShimDirectoryAcl
    }

    Assert-RuntimeMounts
    Assert-NoMsys2RootUserState

    Write-RunnerLog 'Installed state assertions passed.'
}

function Assert-Clean {
    Write-RunnerLog 'Asserting clean state.'

    $removedPaths = @(
        'C:\Program Files\MSYS2',
        'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Zsh Prompt.lnk',
        'C:\ProgramData\WindowsZshInstaller\bin\zsh.cmd',
        'C:\ProgramData\WindowsZshInstaller\install-state.json',
        'C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json'
    )

    foreach ($path in $removedPaths) {
        if (Test-Path -LiteralPath $path) {
            throw "Path should have been removed: $path"
        }
    }

    $keptPaths = @('C:\opt')
    foreach ($linkName in $ExpectedOptLinkNames) {
        $keptPaths += "C:\opt\$linkName"
    }

    foreach ($path in $keptPaths) {
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Compatibility layout should have been kept: $path"
        }
    }

    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if ($machinePath -match [regex]::Escape('C:\ProgramData\WindowsZshInstaller\bin')) {
        throw 'Machine PATH should not contain the zsh shim directory after clean.'
    }

    Write-RunnerLog 'Clean state assertions passed.'
}

function Invoke-MsiLifecycleTest {
    $oldMsi = Get-MsiPayloadPath 'old.msi'
    $newMsi = Get-MsiPayloadPath 'new.msi'

    Write-RunnerLog "MSI lifecycle old package: $oldMsi"
    Write-RunnerLog "MSI lifecycle new package: $newMsi"

    Invoke-MsiExecForTest -Label 'old-install-default' -Arguments @('/i', $oldMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-install'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $false -Label 'after-msi-old-install'
    Assert-CurlHttps -Label 'after-msi-old-install'

    Invoke-MsiExecForTest -Label 'old-modify-add-integrations' -Arguments @(
        '/i', $oldMsi,
        '/qn',
        '/norestart',
        'ADDLOCAL=WindowsIntegrationsFeature,CmdShimFeature,WindowsTerminalFeature'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-add-integrations'
    Assert-Installed -ExpectCommandShim $true -ExpectWindowsTerminalProfile $true
    if ($InstallWindowsTerminal) {
        Assert-WindowsTerminalProfileLaunch -Label 'after-msi-wt-profile-add'
    }

    Invoke-MsiExecForTest -Label 'old-repair' -Arguments @('/fa', $oldMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-repair'
    Assert-Installed -ExpectCommandShim $true -ExpectWindowsTerminalProfile $true

    Invoke-MsiExecForTest -Label 'old-modify-remove-integrations' -Arguments @(
        '/i', $oldMsi,
        '/qn',
        '/norestart',
        'REMOVE=CmdShimFeature,WindowsTerminalFeature'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-remove-integrations'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    if ($InstallWindowsTerminal) {
        Assert-WindowsTerminalProfileRemovedFromUi -Label 'after-msi-wt-profile-remove'
    }

    Invoke-MsiExecForTest -Label 'old-modify-add-openssh' -Arguments @(
        '/i', $oldMsi,
        '/qn',
        '/norestart',
        'ADDLOCAL=CommonToolsFeature,CommonOpenSshFeature'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-add-openssh'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $true -Label 'after-msi-old-add-openssh'

    Invoke-MsiExecForTest -Label 'old-repair-openssh' -Arguments @('/fa', $oldMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-repair-openssh'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $true -Label 'after-msi-old-repair-openssh'

    Invoke-MsiExecForTest -Label 'old-modify-remove-openssh' -Arguments @(
        '/i', $oldMsi,
        '/qn',
        '/norestart',
        'REMOVE=CommonOpenSshFeature'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-old-remove-openssh'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $false -Label 'after-msi-old-remove-openssh'

    Install-ExtraGitPackage
    Assert-ExtraGitPackage -Expected $true -Label 'after-msi-manual-pacman-git'
    Assert-CaBundle -Label 'after-msi-manual-pacman-git'

    Invoke-MsiExecForTest -Label 'upgrade-old-to-new' -Arguments @('/i', $newMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-upgrade'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-ExtraGitPackage -Expected $true -Label 'after-msi-upgrade'
    Assert-CaBundle -Label 'after-msi-upgrade'
    Assert-ZshNewUserStartupPath -Label 'after-msi-upgrade'

    Invoke-MsiExecForTest -Label 'new-modify-add-advanced-integrations' -Arguments @(
        '/i', $newMsi,
        '/qn',
        '/norestart',
        'ADDLOCAL=WindowsIntegrationsFeature,ExplorerContextMenuFeature,ShAssociationFeature,EnvironmentProfilesFeature,EnvMingw64Feature,EnvClang64Feature'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-add-advanced'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-ExplorerContextMenuFeature -Expected $true -Label 'after-msi-add-advanced'
    Assert-ShAssociationFeature -Expected $true -Label 'after-msi-add-advanced'
    Assert-ShellUiVerbsForAdvancedIntegrations -Expected $true -Label 'after-msi-add-advanced'
    Assert-EnvironmentProfileFeatures -ExpectedNames @('mingw64', 'clang64') -Label 'after-msi-add-advanced'
    Assert-ExtraGitPackage -Expected $true -Label 'after-msi-add-advanced'

    Invoke-MsiExecForTest -Label 'new-repair-advanced-integrations' -Arguments @('/fa', $newMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-repair-advanced'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-ExplorerContextMenuFeature -Expected $true -Label 'after-msi-repair-advanced'
    Assert-ShAssociationFeature -Expected $true -Label 'after-msi-repair-advanced'
    Assert-EnvironmentProfileFeatures -ExpectedNames @('mingw64', 'clang64') -Label 'after-msi-repair-advanced'
    Assert-ExtraGitPackage -Expected $true -Label 'after-msi-repair-advanced'

    Invoke-MsiExecForTest -Label 'new-modify-remove-advanced-integrations' -Arguments @(
        '/i', $newMsi,
        '/qn',
        '/norestart',
        'REMOVE=ExplorerContextMenuFeature,ShAssociationFeature,EnvMingw64Feature,EnvClang64Feature'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-remove-advanced'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-ExplorerContextMenuFeature -Expected $false -Label 'after-msi-remove-advanced'
    Assert-ShAssociationFeature -Expected $false -Label 'after-msi-remove-advanced'
    Assert-ShellUiVerbsForAdvancedIntegrations -Expected $false -Label 'after-msi-remove-advanced'
    Assert-EnvironmentProfileFeatures -ExpectedNames @() -Label 'after-msi-remove-advanced'
    Assert-ExtraGitPackage -Expected $true -Label 'after-msi-remove-advanced'

    Invoke-MsiExecForTest -Label 'new-reinstall-same-version' -Arguments @(
        '/i', $newMsi,
        '/qn',
        '/norestart',
        'REINSTALL=ALL',
        'REINSTALLMODE=vomus'
    )
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-reinstall'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-ExtraGitPackage -Expected $true -Label 'after-msi-reinstall'
    Assert-CaBundle -Label 'after-msi-reinstall'

    Invoke-MsiExecForTest -Label 'new-restore-reset' -Arguments @('/i', $newMsi, '/qn', '/norestart', 'WZI_RESTORE=1')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-restore'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $false -Label 'after-msi-restore'
    Assert-ExtraGitPackage -Expected $false -Label 'after-msi-restore'
    Assert-ZshNewUserStartupPath -Label 'after-msi-restore'

    Invoke-MsiExecForTest -Label 'new-uninstall-after-restore' -Arguments @('/x', $newMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $false -Label 'after-msi-uninstall'
    Assert-Clean

    Invoke-MsiExecForTest -Label 'new-fresh-reinstall' -Arguments @('/i', $newMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-msi-fresh-reinstall'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $false -Label 'after-msi-fresh-reinstall'
    Assert-ZshNewUserStartupPath -Label 'after-msi-fresh-reinstall'

    Invoke-MsiExecForTest -Label 'new-final-uninstall' -Arguments @('/x', $newMsi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $false -Label 'after-msi-final-uninstall'
    Assert-Clean
}

function Get-InstallerTopLevelWindow {
    param([int]$TimeoutSeconds = 30)

    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $windowCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window
    )

    while ((Get-Date) -lt $deadline) {
        $windows = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Children,
            $windowCondition
        ))

        $installerWindows = @($windows | Where-Object {
            $processName = ''
            try {
                $processName = (Get-Process -Id $_.Current.ProcessId -ErrorAction Stop).ProcessName
            } catch {
            }
            $processName -eq 'msiexec'
        })

        $productWindow = @($installerWindows | Where-Object {
            $_.Current.Name -match 'Windows Zsh Installer Setup|Windows Zsh Installer'
        } | Select-Object -First 1)
        if ($productWindow.Count -gt 0) {
            Restore-TestWindow -Handle ([IntPtr]$productWindow[0].Current.NativeWindowHandle)
            return $productWindow[0]
        }

        $installerWindow = @($installerWindows | Where-Object {
            $_.Current.Name -match 'Windows Installer'
        } | Select-Object -First 1)
        if ($installerWindow.Count -gt 0) {
            Restore-TestWindow -Handle ([IntPtr]$installerWindow[0].Current.NativeWindowHandle)
            return $installerWindow[0]
        }

        Start-Sleep -Milliseconds 250
    }

    $snapshotPath = Join-Path $HostLogsDir 'msi-ui-top-level-timeout.log'
    $lines = [System.Collections.Generic.List[string]]::new()
    $windows = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        $windowCondition
    ))
    foreach ($window in $windows) {
        $processName = '<unknown>'
        try {
            $processName = (Get-Process -Id $window.Current.ProcessId -ErrorAction Stop).ProcessName
        } catch {
        }
        $lines.Add(('Name="{0}" ProcessId={1} ProcessName="{2}" NativeWindowHandle={3} IsOffscreen={4}' -f
            $window.Current.Name,
            $window.Current.ProcessId,
            $processName,
            $window.Current.NativeWindowHandle,
            $window.Current.IsOffscreen))
    }
    $msiexecProcesses = @(Get-Process -Name 'msiexec' -ErrorAction SilentlyContinue)
    foreach ($process in $msiexecProcesses) {
        $process.Refresh()
        $lines.Add(('msiexec ProcessId={0} HasExited={1} MainWindowHandle={2}' -f
            $process.Id,
            $process.HasExited,
            $process.MainWindowHandle))
    }
    [System.IO.File]::WriteAllLines($snapshotPath, $lines, [System.Text.UTF8Encoding]::new($false))
    throw "Windows Zsh Installer MSI window did not appear. See $snapshotPath."
}

function Get-ElementNames {
    param([System.Windows.Automation.AutomationElement]$Root)

    $names = New-Object System.Collections.Generic.List[string]
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $queue = New-Object System.Collections.Generic.Queue[System.Windows.Automation.AutomationElement]
    $queue.Enqueue($Root)

    while ($queue.Count -gt 0 -and $names.Count -lt 500) {
        $current = $queue.Dequeue()
        if ($current.Current.Name) {
            $names.Add($current.Current.Name)
        }

        $child = $walker.GetFirstChild($current)
        while ($child) {
            $queue.Enqueue($child)
            $child = $walker.GetNextSibling($child)
        }
    }

    return @($names)
}

function Write-MsiUiSnapshot {
    param(
        [System.Windows.Automation.AutomationElement]$Window,
        [string]$Label
    )

    $safeLabel = (($Label -replace '[^A-Za-z0-9]+', '-').Trim('-'))
    if (-not $safeLabel) {
        $safeLabel = 'snapshot'
    }
    $path = Join-Path $HostLogsDir "msi-ui-$safeLabel.log"
    [System.IO.File]::WriteAllLines($path, (Get-ElementNames -Root $Window), [System.Text.UTF8Encoding]::new($false))
    return $path
}

function Assert-MsiUiText {
    param(
        [System.Windows.Automation.AutomationElement]$Window,
        [string]$Pattern,
        [string]$Label
    )

    $names = @(Get-ElementNames -Root $Window)
    $text = $names -join "`n"
    if ($text -notmatch $Pattern) {
        $snapshotPath = Write-MsiUiSnapshot -Window $Window -Label "missing-$Label"
        throw "MSI UI did not expose expected text for $Label. Pattern: $Pattern. See $snapshotPath."
    }
}

function Wait-MsiUiText {
    param(
        [string]$Pattern,
        [string]$Label,
        [int]$TimeoutSeconds = 30
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastWindow = $null
    while ((Get-Date) -lt $deadline) {
        $lastWindow = Get-InstallerTopLevelWindow -TimeoutSeconds 5
        $names = @(Get-ElementNames -Root $lastWindow)
        $text = $names -join "`n"
        if ($text -match $Pattern) {
            Write-MsiUiSnapshot -Window $lastWindow -Label $Label | Out-Null
            return $lastWindow
        }
        Start-Sleep -Milliseconds 500
    }

    if ($lastWindow) {
        $snapshotPath = Write-MsiUiSnapshot -Window $lastWindow -Label "missing-$Label"
        throw "MSI UI did not expose expected text for $Label. Pattern: $Pattern. See $snapshotPath."
    }

    throw "MSI UI did not expose expected text for $Label. Pattern: $Pattern."
}

function Invoke-MsiUiElement {
    param(
        [System.Windows.Automation.AutomationElement]$Window,
        [System.Windows.Automation.ControlType]$ControlType,
        [string]$NamePattern,
        [string]$Label
    )

    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        $ControlType
    )
    $elements = @($Window.FindAll(
        [System.Windows.Automation.TreeScope]::Descendants,
        $condition
    ))
    $element = @($elements | Where-Object { $_.Current.Name -match $NamePattern } | Select-Object -First 1)
    if ($element.Count -eq 0) {
        $allElements = @($Window.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition
        ))
        $element = @($allElements |
            Where-Object { $_.Current.Name -match $NamePattern } |
            Sort-Object @{ Expression = {
                if ($_.Current.ControlType.ProgrammaticName -eq $ControlType.ProgrammaticName) { 0 } else { 1 }
            } } |
            Select-Object -First 1)
    }
    if ($element.Count -eq 0) {
        $snapshotPath = Write-MsiUiSnapshot -Window $Window -Label "missing-control-$Label"
        throw "Could not find MSI UI control $Label matching $NamePattern. See $snapshotPath."
    }

    $targetElement = $element[0]
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $currentElement = $targetElement
    for ($i = 0; $i -lt 6 -and $currentElement; $i++) {
        $isDesiredType = $false
        try {
            $isDesiredType = ($currentElement.Current.ControlType.ProgrammaticName -eq $ControlType.ProgrammaticName)
        } catch {
        }

        if ($isDesiredType) {
            $targetElement = $currentElement
            break
        }

        try {
            [void]$currentElement.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
            $targetElement = $currentElement
            break
        } catch {
        }

        try {
            [void]$currentElement.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
            $targetElement = $currentElement
            break
        } catch {
        }

        $currentElement = $walker.GetParent($currentElement)
    }

    try {
        $invokePattern = $targetElement.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $invokePattern.Invoke()
    } catch {
        try {
            $selectionPattern = $targetElement.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
            $selectionPattern.Select()
        } catch {
            try {
                Add-TestUser32Type
                Restore-TestWindow -Handle ([IntPtr]$Window.Current.NativeWindowHandle)
                $rectangle = $targetElement.Current.BoundingRectangle
                if ($rectangle.Width -gt 0 -and $rectangle.Height -gt 0) {
                    $x = [int]($rectangle.Left + ($rectangle.Width / 2))
                    $y = [int]($rectangle.Top + ($rectangle.Height / 2))
                    [void][WindowsZshInstallerTestUser32]::SetCursorPos($x, $y)
                    Start-Sleep -Milliseconds 100
                    [WindowsZshInstallerTestUser32]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
                    [WindowsZshInstallerTestUser32]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
                } else {
                    Add-Type -AssemblyName System.Windows.Forms
                    try {
                        $Window.SetFocus()
                    } catch {
                    }
                    Start-Sleep -Milliseconds 100
                    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
                }
            } catch {
                throw "Could not invoke MSI UI control $Label`: $($_.Exception.Message)"
            }
        }
    }
    Start-Sleep -Milliseconds 500
}

function Invoke-MsiUiButton {
    param(
        [System.Windows.Automation.AutomationElement]$Window,
        [string]$NamePattern,
        [string]$Label
    )

    $keyboardShortcuts = @{
        'welcome-next'             = '{ENTER}'
        'license-next'             = '{ENTER}'
        'friendly-next'            = '{ENTER}'
        'summary-cancel'           = '{ESC}'
        'cancel-confirm'           = '%y'
        'maintenance-welcome-next' = '{ENTER}'
        'maintenance-restore'      = '%r'
        'restore-confirm-cancel'   = '{ESC}'
        'restore-cancel-confirm'   = '%y'
    }

    if ($keyboardShortcuts.ContainsKey($Label)) {
        Send-MsiUiKeys -Window $Window -Keys $keyboardShortcuts[$Label] -Label $Label
        return
    }

    Invoke-MsiUiElement -Window $Window -ControlType ([System.Windows.Automation.ControlType]::Button) -NamePattern $NamePattern -Label $Label
}

function Invoke-MsiUiRadioButton {
    param(
        [System.Windows.Automation.AutomationElement]$Window,
        [string]$NamePattern,
        [string]$Label
    )

    Invoke-MsiUiElement -Window $Window -ControlType ([System.Windows.Automation.ControlType]::RadioButton) -NamePattern $NamePattern -Label $Label
}

function Send-MsiUiKeys {
    param(
        [System.Windows.Automation.AutomationElement]$Window,
        [string]$Keys,
        [string]$Label
    )

    try {
        Add-Type -AssemblyName System.Windows.Forms
        try {
            $Window.SetFocus()
        } catch {
        }
        Start-Sleep -Milliseconds 100
        [System.Windows.Forms.SendKeys]::SendWait($Keys)
        Start-Sleep -Milliseconds 500
        Write-RunnerLog "Sent MSI UI keys for $Label."
    } catch {
        $snapshotPath = Write-MsiUiSnapshot -Window $Window -Label "sendkeys-failed-$Label"
        throw "Could not send MSI UI keys for $Label`: $($_.Exception.Message). See $snapshotPath."
    }
}

function Invoke-MsiUiSmokeTest {
    $sourceMsi = Get-MsiPayloadPath 'new.msi'
    $msi = Join-Path $WorkDir ("new-ui-smoke-{0}.msi" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Copy-Item -LiteralPath $sourceMsi -Destination $msi -Force
    Write-RunnerLog 'Waiting for Sandbox shell startup before opening the MSI UI.'
    Start-Sleep -Seconds 25
    $explorerProcesses = @(Get-Process -Name 'explorer' -ErrorAction SilentlyContinue)
    Write-RunnerLog "Explorer process count before MSI UI smoke: $($explorerProcesses.Count)"

    Write-RunnerLog "Starting MSI UI smoke test: $msi"

    $initialUiLog = Join-Path $HostLogsDir 'msi-ui-initial-install.log'
    $process = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList @('/i', $msi, '/l*v', $initialUiLog) -PassThru
    Write-RunnerLog "Started msiexec MSI UI smoke process id $($process.Id)."
    try {
        $window = Wait-MsiUiText -Pattern 'Welcome|Setup Wizard' -Label 'welcome' -TimeoutSeconds 360
        Invoke-MsiUiButton -Window $window -NamePattern 'Next' -Label 'welcome-next'

        $window = Wait-MsiUiText -Pattern 'License|Agreement|terms' -Label 'license' -TimeoutSeconds 30
        Send-MsiUiKeys -Window $window -Keys '%a' -Label 'license-accept'
        Invoke-MsiUiButton -Window $window -NamePattern 'Next' -Label 'license-next'

        $window = Wait-MsiUiText -Pattern 'Custom Setup' -Label 'friendly-setup' -TimeoutSeconds 30
        Assert-MsiUiText -Window $window -Pattern 'Zsh Prompt shortcut' -Label 'friendly-shortcut'
        Assert-MsiUiText -Window $window -Pattern 'Add zsh command' -Label 'friendly-shim'
        Assert-MsiUiText -Window $window -Pattern 'Install Git' -Label 'friendly-git'
        Invoke-MsiUiButton -Window $window -NamePattern 'Next' -Label 'friendly-next'

        $window = Wait-MsiUiText -Pattern 'Summary' -Label 'summary' -TimeoutSeconds 30
        Assert-MsiUiText -Window $window -Pattern 'MSYS2 under' -Label 'summary-msys2'
        Assert-MsiUiText -Window $window -Pattern 'C:\\opt' -Label 'summary-opt'

        Invoke-MsiUiButton -Window $window -NamePattern 'Cancel' -Label 'summary-cancel'
        $cancelWindow = Get-InstallerTopLevelWindow -TimeoutSeconds 20
        Invoke-MsiUiButton -Window $cancelWindow -NamePattern 'Yes|OK' -Label 'cancel-confirm'
        Write-RunnerLog 'MSI UI smoke test passed.'
    } finally {
        try {
            $process.Refresh()
            if ($process.ProcessName -ne 'explorer' -and -not $process.HasExited) {
                if ($process.MainWindowHandle -ne 0) {
                    [void]$process.CloseMainWindow()
                    [void]$process.WaitForExit(5000)
                    $process.Refresh()
                }
                if (-not $process.HasExited) {
                    Write-RunnerLog "Killing lingering MSI UI smoke process id $($process.Id)."
                    $process.Kill()
                }
            }
        } catch {
        }
    }

    Invoke-MsiExecForTest -Label 'ui-smoke-install-for-maintenance' -Arguments @('/i', $msi, '/qn', '/norestart')
    Assert-MsiProductFiles -Expected $true -Label 'after-ui-smoke-maintenance-install'

    $maintenanceProcess = $null
    try {
        $maintenanceUiLog = Join-Path $HostLogsDir 'msi-ui-maintenance.log'
        $maintenanceProcess = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList @('/i', $msi, '/l*v', $maintenanceUiLog) -PassThru

        $window = Wait-MsiUiText -Pattern 'Welcome|Maintenance' -Label 'maintenance-welcome' -TimeoutSeconds 360
        Invoke-MsiUiButton -Window $window -NamePattern 'Next' -Label 'maintenance-welcome-next'

        $window = Wait-MsiUiText -Pattern 'Change, repair, restore, or remove installation|Restore factory settings' -Label 'maintenance-type' -TimeoutSeconds 30
        Assert-MsiUiText -Window $window -Pattern 'Restore' -Label 'maintenance-restore-button'
        Assert-MsiUiText -Window $window -Pattern 'pacman' -Label 'maintenance-restore-warning'
        Invoke-MsiUiButton -Window $window -NamePattern 'Restore' -Label 'maintenance-restore'

        $window = Wait-MsiUiText -Pattern 'Restore factory settings|Confirm the destructive restore operation' -Label 'restore-confirm' -TimeoutSeconds 30
        Assert-MsiUiText -Window $window -Pattern 'removes packages installed later with pacman' -Label 'restore-confirm-pacman-warning'
        Assert-MsiUiText -Window $window -Pattern 'keeps Windows user HOME files|keeps the C:\\opt compatibility layout' -Label 'restore-confirm-kept-state'

        Invoke-MsiUiButton -Window $window -NamePattern 'Cancel' -Label 'restore-confirm-cancel'
        $cancelWindow = Get-InstallerTopLevelWindow -TimeoutSeconds 20
        Invoke-MsiUiButton -Window $cancelWindow -NamePattern 'Yes|OK' -Label 'restore-cancel-confirm'
        Write-RunnerLog 'MSI maintenance Restore UI smoke test passed.'
    } finally {
        try {
            if ($maintenanceProcess) {
                $maintenanceProcess.Refresh()
                if (-not $maintenanceProcess.HasExited) {
                    if ($maintenanceProcess.MainWindowHandle -ne 0) {
                        [void]$maintenanceProcess.CloseMainWindow()
                        if (-not $maintenanceProcess.WaitForExit(5000)) {
                            Write-RunnerLog "Killing lingering MSI maintenance UI process id $($maintenanceProcess.Id)."
                            $maintenanceProcess.Kill()
                        }
                    } else {
                        Write-RunnerLog "Killing lingering MSI maintenance UI process id $($maintenanceProcess.Id)."
                        $maintenanceProcess.Kill()
                    }
                }
            }
        } catch {
        }

        Invoke-MsiExecForTest -Label 'ui-smoke-uninstall-after-maintenance' -Arguments @('/x', $msi, '/qn', '/norestart')
        Assert-MsiProductFiles -Expected $false -Label 'after-ui-smoke-maintenance-uninstall'
        Assert-Clean
    }
}

function Get-PayloadManifestHash {
    $path = Join-Path $PayloadDir 'payload-manifest.json'
    if (-not (Test-Path -LiteralPath $path)) {
        return $null
    }
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}

function Write-PayloadManifestSummary {
    $payloadManifestPath = Join-Path $PayloadDir 'payload-manifest.json'
    if (Test-Path -LiteralPath $payloadManifestPath) {
        $payloadManifest = Get-Content -LiteralPath $payloadManifestPath -Raw | ConvertFrom-Json
        Write-RunnerLog "Payload manifest generatedAt=$($payloadManifest.generatedAt)"
        Write-RunnerLog "Payload manifest newMsiPath=$($payloadManifest.newMsiPath)"
        foreach ($entry in @($payloadManifest.entries | Where-Object {
            $_.relativePath -in @('WindowsZshInstaller.ps1', 'msi\new.msi', 'Run-SandboxTest.ps1', 'resources\en-US\strings.psd1')
        })) {
            Write-RunnerLog "Payload manifest file $($entry.relativePath) len=$($entry.length) sha256=$($entry.sha256)"
        }
    } else {
        Write-RunnerLog 'Payload manifest is missing.'
    }
}

function Copy-PayloadToWorkDir {
    Stop-StaleMsiExecForTest
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    Get-ChildItem -LiteralPath $PayloadDir -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $WorkDir -Recurse -Force
    }
    Write-RunnerLog 'Copied payload into sandbox work directory.'
}

function Write-IterationResult {
    param(
        [string]$Iteration,
        [string]$Status,
        [string]$Message
    )

    $result = [ordered]@{
        time = [DateTimeOffset]::Now.ToString('o')
        iteration = $Iteration
        status = $Status
        message = $Message
        workDir = $WorkDir
        log = $RunnerLog
    }
    $json = $result | ConvertTo-Json -Depth 5
    $path = Join-Path $HostLogsDir "sandbox-result-$Iteration.json"
    [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText($ResultPath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Invoke-SelectedSandboxTest {
    if ($MsiLifecycle) {
        Invoke-MsiLifecycleTest
        return 'Sandbox MSI lifecycle and upgrade package preservation test passed.'
    }

    if ($MsiUiSmoke) {
        Invoke-MsiUiSmokeTest
        return 'Sandbox MSI UI smoke test passed.'
    }

    throw 'WatchPayload requires -MsiLifecycle or -MsiUiSmoke so the long-running runner knows which MSI test to repeat.'
}

try {
    New-Item -ItemType Directory -Force -Path $HostLogsDir | Out-Null
    Remove-Item -LiteralPath $ResultPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $RunnerLog -Force -ErrorAction SilentlyContinue

    Write-RunnerLog 'Sandbox test started.'
    Write-RunnerLog "Payload: $PayloadDir"
    Write-RunnerLog "Logs: $HostLogsDir"
    Write-RunnerLog "InstallWindowsTerminal=$InstallWindowsTerminal"
    Write-RunnerLog "WatchPayload=$WatchPayload"
    Write-PayloadManifestSummary

    Install-WindowsTerminalForTest

    if ($WatchPayload) {
        $lastManifestHash = $null
        while ($true) {
            $manifestHash = Get-PayloadManifestHash
            if ($manifestHash -and $manifestHash -ne $lastManifestHash) {
                $lastManifestHash = $manifestHash
                $iteration = Get-Date -Format 'yyyyMMdd-HHmmss'
                Write-RunnerLog "Detected payload manifest change for iteration $iteration hash=$manifestHash."
                try {
                    Write-PayloadManifestSummary
                    Copy-PayloadToWorkDir
                    $message = Invoke-SelectedSandboxTest
                    Write-IterationResult -Iteration $iteration -Status 'ok' -Message $message
                    Write-RunnerLog "Long-running sandbox iteration $iteration passed."
                } catch {
                    $message = $_.Exception.Message
                    Write-RunnerLog "Long-running sandbox iteration $iteration failed: $message"
                    try {
                        Save-FailureDiagnostics -Reason $message
                    } catch {
                        Write-RunnerLog "Could not save failure diagnostics: $($_.Exception.Message)"
                    }
                    Write-IterationResult -Iteration $iteration -Status 'failed' -Message $message
                }
            }

            Start-Sleep -Seconds 5
        }
    }

    Copy-PayloadToWorkDir

    if ($MsiLifecycle) {
        Invoke-MsiLifecycleTest
        Write-Result -Status 'ok' -Message 'Sandbox MSI lifecycle and upgrade package preservation test passed.'
        Write-RunnerLog 'Sandbox MSI lifecycle test passed.'
        exit 0
    }

    if ($MsiUiSmoke) {
        Invoke-MsiUiSmokeTest
        Write-Result -Status 'ok' -Message 'Sandbox MSI UI smoke test passed.'
        Write-RunnerLog 'Sandbox MSI UI smoke test passed.'
        exit 0
    }

    $expectScriptFirstMsiRegistration = Test-ScriptFirstMsiRegistrationPackageAvailable
    Write-RunnerLog "Script-first MSI registration package available=$expectScriptFirstMsiRegistration"

    Invoke-InstallerAction 'status'
    Invoke-InstallerAction 'install'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    if ($expectScriptFirstMsiRegistration) {
        Assert-MsiProductFiles -Expected $true -Label 'after-script-install-msi-registration'
    }
    Assert-CurlHttps -Label 'after-install'
    Assert-ZshNewUserStartupPath -Label 'after-install'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-AddCommonTool', $CommonToolFeatureName)
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $true -Label 'after-common-tool-add'

    Invoke-InstallerAction 'repair'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $true -Label 'after-common-tool-repair'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-RemoveCommonTool', $CommonToolFeatureName)
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $false -Label 'after-common-tool-remove'

    Install-ExtraGitPackage
    Assert-ExtraGitPackage -Expected $true -Label 'after-pacman-install'
    Assert-CaBundle -Label 'after-pacman-install'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-AddCommandShim', '-AddWindowsTerminalProfile')
    Assert-Installed -ExpectCommandShim $true -ExpectWindowsTerminalProfile $true
    if ($InstallWindowsTerminal) {
        Assert-WindowsTerminalProfileLaunch -Label 'after-wt-profile-add'
    }
    Assert-ExtraGitPackage -Expected $true -Label 'after-modify-add'
    Assert-CaBundle -Label 'after-modify-add'

    Invoke-InstallerAction 'repair'
    Assert-Installed -ExpectCommandShim $true -ExpectWindowsTerminalProfile $true
    Assert-ExtraGitPackage -Expected $true -Label 'after-repair'
    Assert-CaBundle -Label 'after-repair'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-RemoveCommandShim')
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $true
    Assert-ExtraGitPackage -Expected $true -Label 'after-modify-remove'
    Assert-CaBundle -Label 'after-modify-remove'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-RemoveWindowsTerminalProfile')
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    if ($InstallWindowsTerminal) {
        Assert-WindowsTerminalProfileRemovedFromUi -Label 'after-wt-profile-remove'
    }
    Assert-ExtraGitPackage -Expected $true -Label 'after-modify-remove-wt'
    Assert-CaBundle -Label 'after-modify-remove-wt'

    Invoke-InstallerAction 'repair'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-ExtraGitPackage -Expected $true -Label 'after-repair-disabled'
    Assert-CaBundle -Label 'after-repair-disabled'

    Invoke-InstallerAction 'restore'
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CommonToolFeature -Expected $false -Label 'after-restore'
    Assert-ExtraGitPackage -Expected $false -Label 'after-restore'
    Assert-ZshNewUserStartupPath -Label 'after-restore'
    Invoke-InstallerAction 'status'

    Invoke-InstallerAction 'clean'
    Assert-Clean
    if ($expectScriptFirstMsiRegistration) {
        Assert-MsiProductFiles -Expected $false -Label 'after-script-clean-msi-registration'
    }

    Write-Result -Status 'ok' -Message 'Sandbox install/modify/repair/restore package preservation test passed.'
    Write-RunnerLog 'Sandbox test passed.'
} catch {
    $message = $_.Exception.Message
    Write-RunnerLog "Sandbox test failed: $message"
    try {
        Save-FailureDiagnostics -Reason $message
    } catch {
        Write-RunnerLog "Could not save failure diagnostics: $($_.Exception.Message)"
    }
    Write-Result -Status 'failed' -Message $message
    exit 1
}
