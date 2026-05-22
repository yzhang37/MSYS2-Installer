param(
    [int]$StartupTimeoutSeconds = 90,
    [int]$NoRunnerTimeoutSeconds = 180,
    [int]$IdleTimeoutSeconds = 300,
    [int]$MaxSeconds = 900,
    [switch]$KeepLogs,
    [switch]$CloseOnFailure,
    [switch]$CloseOnResult,
    [switch]$WithWindowsTerminal
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$SandboxDir = $PSScriptRoot
$ProjectRoot = Split-Path -Parent $SandboxDir
$PayloadDir = Join-Path $SandboxDir 'payload'
$LogsDir = Join-Path $SandboxDir 'logs'
$WsbPath = Join-Path $SandboxDir 'MSYS2InstallerTest.generated.wsb'
$ResultPath = Join-Path $LogsDir 'sandbox-result.json'
$RunnerLog = Join-Path $LogsDir 'sandbox-runner.log'
$MonitorLog = Join-Path $LogsDir 'host-monitor.log'

$SandboxProcessNames = @(
    'WindowsSandboxRemoteSession',
    'WindowsSandboxServer',
    'vmmemWindowsSandbox',
    'vmwp'
)

function Write-Monitor {
    param([string]$Message)
    $time = [DateTimeOffset]::Now.ToString('o')
    $line = "[{0}] {1}" -f $time, $Message
    Add-Content -LiteralPath $MonitorLog -Value $line -Encoding UTF8
    Write-Host $line
}

function Get-SandboxProcesses {
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $SandboxProcessNames -contains $_.ProcessName }
}

function Get-SandboxRemoteSession {
    @(Get-Process -Name 'WindowsSandboxRemoteSession' -ErrorAction SilentlyContinue |
        Sort-Object StartTime |
        Select-Object -First 1)
}

function Add-SandboxWindowInteropType {
    if ('WindowsZshInstallerSandboxUser32' -as [type]) {
        return
    }

    Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class WindowsZshInstallerSandboxUser32
{
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@
}

function Restore-NativeWindow {
    param([IntPtr]$Handle)

    if ($Handle -eq [IntPtr]::Zero) {
        return $false
    }

    Add-SandboxWindowInteropType
    [void][WindowsZshInstallerSandboxUser32]::ShowWindowAsync($Handle, 9)
    Start-Sleep -Milliseconds 150
    [void][WindowsZshInstallerSandboxUser32]::SetForegroundWindow($Handle)
    Start-Sleep -Milliseconds 150
    return $true
}

function Get-SandboxTopLevelWindows {
    param(
        [int]$ExpectedProcessId,
        [switch]$IncludeTitleFallback
    )

    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes

    $windowCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window
    )

    $windows = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        $windowCondition
    ))

    @($windows | Where-Object {
        $_.Current.ProcessId -eq $ExpectedProcessId -or
        ($IncludeTitleFallback -and $_.Current.Name -eq 'Windows Sandbox')
    })
}

function Restore-SandboxWindowsForProcess {
    param([int]$ExpectedProcessId)

    $restored = 0
    foreach ($window in @(Get-SandboxTopLevelWindows -ExpectedProcessId $ExpectedProcessId)) {
        $handle = [IntPtr]$window.Current.NativeWindowHandle
        if (Restore-NativeWindow -Handle $handle) {
            $restored++
        }
    }

    if ($restored -gt 0) {
        Write-Monitor "Restored $restored Windows Sandbox window(s) for process id $ExpectedProcessId."
    }
    return $restored
}

function Confirm-SandboxCloseDialog {
    param(
        [int]$ExpectedProcessId,
        [int]$TimeoutSeconds = 20
    )

    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $buttonCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button
    )

    while ((Get-Date) -lt $deadline) {
        foreach ($window in @(Get-SandboxTopLevelWindows -ExpectedProcessId $ExpectedProcessId -IncludeTitleFallback)) {
            [void](Restore-NativeWindow -Handle ([IntPtr]$window.Current.NativeWindowHandle))

            $buttonElements = @($window.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                $buttonCondition
            ))
            if ($buttonElements.Count -lt 2) {
                continue
            }

            $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
            $names = New-Object System.Collections.Generic.List[string]
            $toVisit = New-Object System.Collections.Generic.Queue[System.Windows.Automation.AutomationElement]
            $toVisit.Enqueue($window)
            while ($toVisit.Count -gt 0 -and $names.Count -lt 200) {
                $current = $toVisit.Dequeue()
                if ($current.Current.Name) {
                    $names.Add($current.Current.Name)
                }

                $child = $walker.GetFirstChild($current)
                while ($child) {
                    $toVisit.Enqueue($child)
                    $child = $walker.GetNextSibling($child)
                }
            }

            $dialogText = ($names -join "`n")
            $windowName = $window.Current.Name
            if ($windowName -ne 'Windows Sandbox' -and $dialogText -notmatch 'Windows') {
                continue
            }

            $hasCancelButton = @($buttonElements | Where-Object {
                $_.Current.Name -match 'Cancel|No|\u53d6\u6d88|\u5426'
            }).Count -gt 0
            if (-not $hasCancelButton) {
                continue
            }

            $button = @($buttonElements | Where-Object {
                $_.Current.Name -match '^(OK|Yes)$|\u786e\u5b9a|\u662f'
            } | Select-Object -First 1)
            if ($button.Count -eq 0) {
                $button = @($buttonElements | Where-Object {
                    $_.Current.Name -notmatch 'Cancel|No|\u53d6\u6d88|\u5426'
                } | Select-Object -First 1)
            }
            if ($button.Count -eq 0) {
                $button = @($buttonElements | Where-Object {
                    $_.Current.IsKeyboardFocusable
                } | Select-Object -First 1)
            }
            if ($button.Count -eq 0) {
                $button = @($buttonElements | Select-Object -First 1)
            }

            $invokePattern = $button[0].GetCurrentPattern(
                [System.Windows.Automation.InvokePattern]::Pattern
            )
            $invokePattern.Invoke()
            Write-Monitor 'Confirmed Windows Sandbox close dialog.'
            return $true
        }

        Start-Sleep -Milliseconds 250
    }

    Write-Monitor 'Windows Sandbox close dialog was not found before timeout.'
    return $false
}

function Close-SandboxWindowSafely {
    param([int]$TimeoutSeconds = 90)

    $session = Get-SandboxRemoteSession
    if (-not $session) {
        Write-Monitor 'No visible WindowsSandboxRemoteSession window is available to close safely.'
        return $false
    }

    Write-Monitor "Requesting normal close for Windows Sandbox process id $($session.Id)."
    [void](Restore-SandboxWindowsForProcess -ExpectedProcessId $session.Id)
    $session.Refresh()
    if ($session.MainWindowHandle -eq 0) {
        Write-Monitor "WindowsSandboxRemoteSession process id $($session.Id) has no restorable main window handle."
        return $false
    }
    [void](Restore-NativeWindow -Handle ([IntPtr]$session.MainWindowHandle))
    [void]$session.CloseMainWindow()
    [void](Confirm-SandboxCloseDialog -ExpectedProcessId $session.Id)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $remaining = @(Get-SandboxProcesses)
        if ($remaining.Count -eq 0) {
            Write-Monitor 'Windows Sandbox exited cleanly after normal window close.'
            return $true
        }
        Start-Sleep -Seconds 2
    }

    $remainingText = @(Get-SandboxProcesses | Select-Object Id, ProcessName | ForEach-Object {
        '{0}:{1}' -f $_.ProcessName, $_.Id
    }) -join ', '
    Write-Monitor "Windows Sandbox did not fully exit after normal close. Remaining: $remainingText"
    return $false
}

function Complete-HostTest {
    param([int]$ExitCode)

    if ($CloseOnResult -or ($CloseOnFailure -and $ExitCode -ne 0)) {
        [void](Close-SandboxWindowSafely)
    }
    exit $ExitCode
}

function Assert-SafePath {
    param(
        [string]$Path,
        [string]$ExpectedParent
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $fullParent = [System.IO.Path]::GetFullPath($ExpectedParent).TrimEnd('\')
    if (-not $fullPath.StartsWith($fullParent, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to touch path outside sandbox directory: $Path"
    }
}

function Sync-Payload {
    New-Item -ItemType Directory -Force -Path $PayloadDir | Out-Null
    New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null

    $payloadAssets = Join-Path $PayloadDir 'assets'
    $payloadOutside = Join-Path $PayloadDir 'outside'
    Assert-SafePath -Path $payloadAssets -ExpectedParent $SandboxDir
    if (Test-Path -LiteralPath $payloadAssets) {
        Remove-Item -LiteralPath $payloadAssets -Recurse -Force
    }
    Assert-SafePath -Path $payloadOutside -ExpectedParent $SandboxDir
    if (Test-Path -LiteralPath $payloadOutside) {
        Remove-Item -LiteralPath $payloadOutside -Recurse -Force
    }

    foreach ($name in @('WindowsZshInstaller.ps1', 'Install.cmd', 'Clean.cmd', 'Restore.cmd', 'Repair.cmd', 'README.md')) {
        Copy-Item -LiteralPath (Join-Path $ProjectRoot $name) -Destination (Join-Path $PayloadDir $name) -Force
    }

    Copy-Item -LiteralPath (Join-Path $SandboxDir 'Run-SandboxTest.ps1') -Destination (Join-Path $PayloadDir 'Run-SandboxTest.ps1') -Force

    $assets = Join-Path $ProjectRoot 'assets'
    if (Test-Path -LiteralPath $assets) {
        Copy-Item -LiteralPath $assets -Destination $payloadAssets -Recurse -Force
    } else {
        New-Item -ItemType Directory -Force -Path $payloadAssets | Out-Null
    }

    if ($WithWindowsTerminal) {
        New-Item -ItemType Directory -Force -Path $payloadOutside | Out-Null
        $outside = Join-Path $ProjectRoot 'outside'
        if (Test-Path -LiteralPath $outside) {
            Get-ChildItem -LiteralPath $outside -File -Force |
                Where-Object {
                    $_.Extension -in @('.msixbundle', '.msix', '.appx', '.appxbundle') -and
                    $_.Name -match 'WindowsTerminal|Microsoft\.Terminal|Microsoft\.WindowsTerminal|VCLibs|UI\.Xaml'
                } |
                ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $payloadOutside $_.Name) -Force
                }
        }
    }
}

function Write-Wsb {
    $hostFolder = $SandboxDir
    $runnerArguments = ''
    if ($WithWindowsTerminal) {
        $runnerArguments = ' -InstallWindowsTerminal'
    }
    $xml = @"
<Configuration>
  <Networking>Enable</Networking>
  <ClipboardRedirection>Enable</ClipboardRedirection>
  <MappedFolders>
    <MappedFolder>
      <HostFolder>$hostFolder</HostFolder>
      <ReadOnly>false</ReadOnly>
    </MappedFolder>
  </MappedFolders>
  <LogonCommand>
    <Command>cmd.exe /c powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\Desktop\sandbox\payload\Run-SandboxTest.ps1"$runnerArguments</Command>
  </LogonCommand>
</Configuration>
"@
    [System.IO.File]::WriteAllText($WsbPath, $xml, [System.Text.UTF8Encoding]::new($false))
}

function Get-LatestLogWriteTime {
    $files = @(Get-ChildItem -LiteralPath $LogsDir -File -Force -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) {
        return $null
    }

    return ($files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1).LastWriteTimeUtc
}

function Show-UsefulTail {
    foreach ($name in @('sandbox-runner.log', 'install.log', 'install.console.log', 'clean.log', 'restore.log')) {
        $path = Join-Path $LogsDir $name
        if (Test-Path -LiteralPath $path) {
            Write-Host ''
            Write-Host "--- $name ---"
            Get-Content -LiteralPath $path -Tail 12
        }
    }
}

if (Get-SandboxProcesses) {
    throw 'Windows Sandbox is already running. Close it first, then run this test again.'
}

New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null

if (-not $KeepLogs) {
    Get-ChildItem -LiteralPath $LogsDir -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch '^host-run-.*\.(out|err)\.log$' } |
        Remove-Item -Force
}

Sync-Payload
Write-Wsb

Write-Monitor "Starting Windows Sandbox with $WsbPath"
$windowsSandbox = Join-Path $env:SystemRoot 'System32\WindowsSandbox.exe'
if (-not (Test-Path -LiteralPath $windowsSandbox)) {
    throw "WindowsSandbox.exe was not found at $windowsSandbox"
}

$process = Start-Process -FilePath $windowsSandbox -ArgumentList ('"' + $WsbPath + '"') -PassThru
Write-Monitor "Launcher process id: $($process.Id)"

$started = $false
$lastPrintedAt = -999
$startTime = Get-Date

while ($true) {
    $elapsed = [int]((Get-Date) - $startTime).TotalSeconds
    $procs = @(Get-SandboxProcesses)

    if ($procs.Count -gt 0) {
        $started = $true
    }

    if (Test-Path -LiteralPath $ResultPath) {
        Write-Monitor 'Sandbox result file appeared.'
        $result = Get-Content -LiteralPath $ResultPath -Raw
        Write-Host $result
        try {
            $parsed = $result | ConvertFrom-Json
            if ($parsed.status -eq 'ok') {
                Complete-HostTest -ExitCode 0
            }
            Complete-HostTest -ExitCode 10
        } catch {
            Complete-HostTest -ExitCode 11
        }
    }

    if ($started -and $procs.Count -eq 0) {
        Write-Monitor 'Sandbox exited before writing a result file.'
        Show-UsefulTail
        Complete-HostTest -ExitCode 2
    }

    if (-not $started -and $elapsed -ge $StartupTimeoutSeconds) {
        Write-Monitor "Sandbox did not start within $StartupTimeoutSeconds seconds."
        Complete-HostTest -ExitCode 3
    }

    if ($started -and -not (Test-Path -LiteralPath $RunnerLog) -and $elapsed -ge $NoRunnerTimeoutSeconds) {
        Write-Monitor "Runner log did not appear within $NoRunnerTimeoutSeconds seconds. LogonCommand or mapped folder likely failed."
        Complete-HostTest -ExitCode 4
    }

    $latestWrite = Get-LatestLogWriteTime
    if ($latestWrite) {
        $idle = [int](([DateTime]::UtcNow) - $latestWrite).TotalSeconds
        if ($idle -ge $IdleTimeoutSeconds) {
            Write-Monitor "No sandbox log changed for $IdleTimeoutSeconds seconds."
            Show-UsefulTail
            Complete-HostTest -ExitCode 5
        }
    }

    if ($elapsed -ge $MaxSeconds) {
        Write-Monitor "Timed out after $MaxSeconds seconds."
        Show-UsefulTail
        Complete-HostTest -ExitCode 6
    }

    $status = "elapsed=${elapsed}s sandboxProcesses=$($procs.Count)"
    if (($elapsed - $lastPrintedAt) -ge 30) {
        Write-Monitor $status
        $lastPrintedAt = $elapsed
    }

    Start-Sleep -Seconds 5
}
