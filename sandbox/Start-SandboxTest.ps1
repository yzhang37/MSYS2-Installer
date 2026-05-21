param(
    [int]$StartupTimeoutSeconds = 90,
    [int]$NoRunnerTimeoutSeconds = 180,
    [int]$IdleTimeoutSeconds = 300,
    [int]$MaxSeconds = 900,
    [switch]$KeepLogs,
    [switch]$CloseOnFailure,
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

function Stop-SandboxProcesses {
    Get-SandboxProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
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
    Get-ChildItem -LiteralPath $LogsDir -File -Force -ErrorAction SilentlyContinue | Remove-Item -Force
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
                exit 0
            }
            if ($CloseOnFailure) { Stop-SandboxProcesses }
            exit 10
        } catch {
            if ($CloseOnFailure) { Stop-SandboxProcesses }
            exit 11
        }
    }

    if ($started -and $procs.Count -eq 0) {
        Write-Monitor 'Sandbox exited before writing a result file.'
        Show-UsefulTail
        exit 2
    }

    if (-not $started -and $elapsed -ge $StartupTimeoutSeconds) {
        Write-Monitor "Sandbox did not start within $StartupTimeoutSeconds seconds."
        if ($CloseOnFailure) { Stop-SandboxProcesses }
        exit 3
    }

    if ($started -and -not (Test-Path -LiteralPath $RunnerLog) -and $elapsed -ge $NoRunnerTimeoutSeconds) {
        Write-Monitor "Runner log did not appear within $NoRunnerTimeoutSeconds seconds. LogonCommand or mapped folder likely failed."
        if ($CloseOnFailure) { Stop-SandboxProcesses }
        exit 4
    }

    $latestWrite = Get-LatestLogWriteTime
    if ($latestWrite) {
        $idle = [int](([DateTime]::UtcNow) - $latestWrite).TotalSeconds
        if ($idle -ge $IdleTimeoutSeconds) {
            Write-Monitor "No sandbox log changed for $IdleTimeoutSeconds seconds."
            Show-UsefulTail
            if ($CloseOnFailure) { Stop-SandboxProcesses }
            exit 5
        }
    }

    if ($elapsed -ge $MaxSeconds) {
        Write-Monitor "Timed out after $MaxSeconds seconds."
        Show-UsefulTail
        if ($CloseOnFailure) { Stop-SandboxProcesses }
        exit 6
    }

    $status = "elapsed=${elapsed}s sandboxProcesses=$($procs.Count)"
    if (($elapsed - $lastPrintedAt) -ge 30) {
        Write-Monitor $status
        $lastPrintedAt = $elapsed
    }

    Start-Sleep -Seconds 5
}
