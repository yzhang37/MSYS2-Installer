param(
    [string]$MsiPath = (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'out') 'WindowsZshInstaller-0.1.29.msi'),
    [int]$Iterations = 50,
    [int]$DelaySeconds = 5,
    [switch]$CleanBeforeEach,
    [switch]$UninstallAfterSuccess,
    [switch]$ClearStopFile,
    [switch]$NoElevate,
    [string]$RunRoot
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$InstallerScript = Join-Path $ProjectRoot 'WindowsZshInstaller.ps1'
if (-not $RunRoot) {
    $RunRoot = Join-Path $env:ProgramData ("WindowsZshInstaller\host-torture\{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
$LogPath = Join-Path $RunRoot 'host-torture.log'
$ResultPath = Join-Path $RunRoot 'result.jsonl'
$StopFile = Join-Path (Join-Path $env:ProgramData 'WindowsZshInstaller\host-torture') 'STOP'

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

function Invoke-ProcessForTest {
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
    $output = [System.Collections.Generic.List[string]]::new()
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        if ($stdout) {
            $output.Add($stdout.TrimEnd())
        }
        if ($stderr) {
            $output.Add($stderr.TrimEnd())
        }
        [System.IO.File]::WriteAllLines($StdoutPath, $output, [System.Text.UTF8Encoding]::new($false))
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

function Copy-ProductLogs {
    param([string]$Destination)

    $productLogs = Join-Path $env:ProgramData 'WindowsZshInstaller\logs'
    if (Test-Path -LiteralPath $productLogs) {
        Copy-Item -LiteralPath $productLogs -Destination $Destination -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Write-MsiFailureSummary {
    param(
        [string]$MsiLog,
        [string]$SummaryPath
    )

    if (-not (Test-Path -LiteralPath $MsiLog)) {
        return
    }

    $patterns = 'Return value 3|CustomAction .*returned actual error|CAQuietExec|Error 0x|WZI_[A-Za-z0-9]+'
    $matches = Select-String -Path $MsiLog -Pattern $patterns -Context 3,8
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($match in @($matches | Select-Object -First 120)) {
        foreach ($line in $match.Context.PreContext) {
            $lines.Add($line)
        }
        $lines.Add($match.Line)
        foreach ($line in $match.Context.PostContext) {
            $lines.Add($line)
        }
        $lines.Add('')
    }
    [System.IO.File]::WriteAllLines($SummaryPath, $lines, [System.Text.UTF8Encoding]::new($false))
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
        '-Iterations', [string]$Iterations,
        '-DelaySeconds', [string]$DelaySeconds,
        '-RunRoot', $RunRoot,
        '-NoElevate'
    )
    if ($CleanBeforeEach) { $args += '-CleanBeforeEach' }
    if ($UninstallAfterSuccess) { $args += '-UninstallAfterSuccess' }
    if ($ClearStopFile) { $args += '-ClearStopFile' }
    $argumentLine = ($args | ForEach-Object { ConvertTo-Argument $_ }) -join ' '
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $argumentLine -Verb RunAs -WindowStyle Hidden
    Write-Host "Started elevated host MSI torture runner. Logs will appear under $RunRoot"
    return
}

New-Item -ItemType Directory -Force -Path $RunRoot | Out-Null
if ($ClearStopFile -and (Test-Path -LiteralPath $StopFile)) {
    Remove-Item -LiteralPath $StopFile -Force
}
Write-RunLog "Host MSI torture started. User=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) Admin=$(Test-Admin)"
Write-RunLog "MSI=$MsiPath"
Write-RunLog "Iterations=$Iterations CleanBeforeEach=$CleanBeforeEach UninstallAfterSuccess=$UninstallAfterSuccess"
Write-RunLog "Stop file: $StopFile"

$results = [System.Collections.Generic.List[object]]::new()
for ($iteration = 1; $iteration -le $Iterations; $iteration++) {
    if (Test-Path -LiteralPath $StopFile) {
        Write-RunLog "Stop file found; ending before iteration $iteration."
        break
    }

    $iterationRoot = Join-Path $RunRoot ("iteration-{0:000}" -f $iteration)
    New-Item -ItemType Directory -Force -Path $iterationRoot | Out-Null
    $startedAt = [DateTimeOffset]::Now
    Write-RunLog "Iteration $iteration started."

    Stop-MsiExecForTest

    $cleanExit = $null
    if ($CleanBeforeEach) {
        $cleanLog = Join-Path $iterationRoot 'clean.log'
        $cleanProgress = Join-Path $iterationRoot 'clean.jsonl'
        $cleanConsole = Join-Path $iterationRoot 'clean.console.log'
        $cleanExit = Invoke-ProcessForTest -Label "iteration $iteration clean" -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Arguments @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $InstallerScript,
            'clean',
            '-Quiet',
            '-NoElevate',
            '-LogPath', $cleanLog,
            '-ProgressPath', $cleanProgress
        ) -StdoutPath $cleanConsole
    }

    Stop-MsiExecForTest

    $msiLog = Join-Path $iterationRoot 'install.msi.log'
    $msiExit = Invoke-ProcessForTest -Label "iteration $iteration msiexec install" -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') -Arguments @(
        '/i', $MsiPath,
        '/qn',
        '/norestart',
        '/L*v', $msiLog
    ) -StdoutPath (Join-Path $iterationRoot 'install.console.log')

    Copy-ProductLogs -Destination (Join-Path $iterationRoot 'product-logs')
    Write-MsiFailureSummary -MsiLog $msiLog -SummaryPath (Join-Path $iterationRoot 'install.failure-summary.log')

    $statusExit = $null
    if ($msiExit -eq 0) {
        $statusExit = Invoke-ProcessForTest -Label "iteration $iteration status" -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Arguments @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $InstallerScript,
            'status',
            '-Quiet',
            '-NoElevate',
            '-LogPath', (Join-Path $iterationRoot 'status.log'),
            '-ProgressPath', (Join-Path $iterationRoot 'status.jsonl')
        ) -StdoutPath (Join-Path $iterationRoot 'status.console.log')

        if ($UninstallAfterSuccess) {
            $uninstallLog = Join-Path $iterationRoot 'uninstall.msi.log'
            [void](Invoke-ProcessForTest -Label "iteration $iteration msiexec uninstall" -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') -Arguments @(
                '/x', $MsiPath,
                '/qn',
                '/norestart',
                '/L*v', $uninstallLog
            ) -StdoutPath (Join-Path $iterationRoot 'uninstall.console.log'))
        }
    }

    $finishedAt = [DateTimeOffset]::Now
    $result = [ordered]@{
        iteration = $iteration
        startedAt = $startedAt.ToString('o')
        finishedAt = $finishedAt.ToString('o')
        cleanExit = $cleanExit
        installExit = $msiExit
        statusExit = $statusExit
        iterationRoot = $iterationRoot
    }
    $results.Add([pscustomobject]$result)
    Add-Content -LiteralPath $ResultPath -Value (($result | ConvertTo-Json -Compress)) -Encoding UTF8
    Write-RunLog "Iteration $iteration finished. cleanExit=$cleanExit installExit=$msiExit statusExit=$statusExit"

    if ($DelaySeconds -gt 0) {
        Start-Sleep -Seconds $DelaySeconds
    }
}

$summary = [ordered]@{
    runRoot = $RunRoot
    msiPath = $MsiPath
    iterationsRequested = $Iterations
    iterationsCompleted = $results.Count
    successCount = @($results | Where-Object { $_.installExit -eq 0 }).Count
    failureCount = @($results | Where-Object { $_.installExit -ne 0 }).Count
    finishedAt = [DateTimeOffset]::Now.ToString('o')
}
[System.IO.File]::WriteAllText((Join-Path $RunRoot 'summary.json'), ($summary | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
Write-RunLog "Host MSI torture finished. Completed=$($summary.iterationsCompleted) Success=$($summary.successCount) Failure=$($summary.failureCount)"
