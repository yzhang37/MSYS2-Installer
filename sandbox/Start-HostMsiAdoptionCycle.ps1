param(
    [string]$MsiPath = (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'out') 'WindowsZshInstaller-0.1.29.msi'),
    [switch]$FinalCleanup,
    [switch]$NoElevate,
    [string]$RunRoot
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$InstallerScript = Join-Path $ProjectRoot 'WindowsZshInstaller.ps1'
if (-not $RunRoot) {
    $RunRoot = Join-Path $env:ProgramData ("WindowsZshInstaller\host-adoption\{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
$LogPath = Join-Path $RunRoot 'host-adoption.log'
$SummaryPath = Join-Path $RunRoot 'summary.json'

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-Argument {
    param([string]$Value)

    if ($null -eq $Value) {
        return '""'
    }
    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    $quoted = [System.Text.StringBuilder]::new()
    [void]$quoted.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            [void]$quoted.Append(('\' * (($backslashes * 2) + 1)))
            [void]$quoted.Append('"')
            $backslashes = 0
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

function Write-RunLog {
    param([string]$Message)

    $line = "[{0}] {1}" -f ([DateTimeOffset]::Now.ToString('o')), $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    Write-Host $line
}

function Invoke-TestProcess {
    param(
        [string]$Label,
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$StdoutPath
    )

    Write-RunLog "$Label`: $FilePath $($Arguments -join ' ')"
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = ($Arguments | ForEach-Object { ConvertTo-Argument $_ }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        [System.IO.File]::WriteAllText($StdoutPath, (($stdout + $stderr).TrimEnd() + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
        Write-RunLog "$Label exited with $($process.ExitCode)."
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Stop-MsiExecForTest {
    foreach ($process in @(Get-Process -Name 'msiexec' -ErrorAction SilentlyContinue)) {
        try {
            Write-RunLog "Stopping stale msiexec process id $($process.Id)."
            Stop-Process -Id $process.Id -Force -ErrorAction Stop
        } catch {
            Write-RunLog "Could not stop stale msiexec process id $($process.Id): $($_.Exception.Message)"
        }
    }
}

if (-not (Test-Path -LiteralPath $MsiPath)) {
    throw "MSI file does not exist: $MsiPath"
}
if (-not (Test-Path -LiteralPath $InstallerScript)) {
    throw "Installer script does not exist: $InstallerScript"
}

if (-not $NoElevate -and -not (Test-Admin)) {
    $args = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $PSCommandPath,
        '-MsiPath', $MsiPath,
        '-RunRoot', $RunRoot,
        '-NoElevate'
    )
    if ($FinalCleanup) { $args += '-FinalCleanup' }
    $argumentLine = ($args | ForEach-Object { ConvertTo-Argument $_ }) -join ' '
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $argumentLine -Verb RunAs -WindowStyle Hidden
    Write-Host "Started elevated host MSI adoption runner. Logs will appear under $RunRoot"
    return
}

New-Item -ItemType Directory -Force -Path $RunRoot | Out-Null
Write-RunLog "Host MSI adoption cycle started. User=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) Admin=$(Test-Admin)"
Write-RunLog "MSI=$MsiPath"
Write-RunLog "FinalCleanup=$FinalCleanup"

$msiexec = Join-Path $env:SystemRoot 'System32\msiexec.exe'
$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$results = [ordered]@{}

Stop-MsiExecForTest
$results.cleanExit = Invoke-TestProcess -Label 'clean' -FilePath $powershell -Arguments @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-File', $InstallerScript,
    'clean',
    '-Quiet',
    '-NoElevate',
    '-LogPath', (Join-Path $RunRoot 'clean.log'),
    '-ProgressPath', (Join-Path $RunRoot 'clean.jsonl')
) -StdoutPath (Join-Path $RunRoot 'clean.console.log')

Stop-MsiExecForTest
$results.freshInstallExit = Invoke-TestProcess -Label 'fresh install' -FilePath $msiexec -Arguments @(
    '/i', $MsiPath,
    '/qn',
    '/norestart',
    '/L*v', (Join-Path $RunRoot 'fresh-install.msi.log')
) -StdoutPath (Join-Path $RunRoot 'fresh-install.console.log')

if ($results.freshInstallExit -eq 0) {
    $results.freshStatusExit = Invoke-TestProcess -Label 'fresh status' -FilePath $powershell -Arguments @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $InstallerScript,
        'status',
        '-Quiet',
        '-NoElevate',
        '-LogPath', (Join-Path $RunRoot 'fresh-status.log'),
        '-ProgressPath', (Join-Path $RunRoot 'fresh-status.jsonl')
    ) -StdoutPath (Join-Path $RunRoot 'fresh-status.console.log')

    $results.skipCleanUninstallExit = Invoke-TestProcess -Label 'uninstall keep root' -FilePath $msiexec -Arguments @(
        '/x', $MsiPath,
        '/qn',
        '/norestart',
        'WZI_SKIP_CLEAN=1',
        '/L*v', (Join-Path $RunRoot 'uninstall-keep-root.msi.log')
    ) -StdoutPath (Join-Path $RunRoot 'uninstall-keep-root.console.log')
}

$results.rootAfterSkipCleanUninstall = Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'MSYS2')

if ($results.skipCleanUninstallExit -eq 0 -and $results.rootAfterSkipCleanUninstall) {
    $results.adoptInstallExit = Invoke-TestProcess -Label 'adopt install' -FilePath $msiexec -Arguments @(
        '/i', $MsiPath,
        '/qn',
        '/norestart',
        '/L*v', (Join-Path $RunRoot 'adopt-install.msi.log')
    ) -StdoutPath (Join-Path $RunRoot 'adopt-install.console.log')

    if ($results.adoptInstallExit -eq 0) {
        $results.adoptStatusExit = Invoke-TestProcess -Label 'adopt status' -FilePath $powershell -Arguments @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $InstallerScript,
            'status',
            '-Quiet',
            '-NoElevate',
            '-LogPath', (Join-Path $RunRoot 'adopt-status.log'),
            '-ProgressPath', (Join-Path $RunRoot 'adopt-status.jsonl')
        ) -StdoutPath (Join-Path $RunRoot 'adopt-status.console.log')
    }
}

if ($FinalCleanup -and $results.adoptInstallExit -eq 0) {
    $results.finalCleanupUninstallExit = Invoke-TestProcess -Label 'final cleanup uninstall' -FilePath $msiexec -Arguments @(
        '/x', $MsiPath,
        '/qn',
        '/norestart',
        '/L*v', (Join-Path $RunRoot 'final-cleanup-uninstall.msi.log')
    ) -StdoutPath (Join-Path $RunRoot 'final-cleanup-uninstall.console.log')
}

$results.rootAtEnd = Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'MSYS2')
$results.finishedAt = [DateTimeOffset]::Now.ToString('o')
[System.IO.File]::WriteAllText($SummaryPath, ($results | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
Write-RunLog "Host MSI adoption cycle finished. freshInstall=$($results.freshInstallExit) adoptInstall=$($results.adoptInstallExit) finalCleanup=$($results.finalCleanupUninstallExit)"
