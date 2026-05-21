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
        $GitPackageName = 'mingw-w64-ucrt-x86_64-git'
        $GitExePath = 'C:\Program Files\MSYS2\ucrt64\bin\git.exe'
    }
    'Arm64' {
        $ExpectedOptLinkNames = @('aarch64', 'x86_64', 'i386')
        $Msys2OptLinkName = 'aarch64'
        $Msys2Environment = 'clangarm64'
        $GitPackageName = 'mingw-w64-clang-aarch64-git'
        $GitExePath = 'C:\Program Files\MSYS2\clangarm64\bin\git.exe'
    }
    default {
        throw "Unsupported sandbox OS architecture: $OsArchitecture"
    }
}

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

function Invoke-Msys2Command {
    param(
        [string]$Command,
        [string]$LogName
    )

    $bash = 'C:\Program Files\MSYS2\usr\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $bash)) {
        throw "MSYS2 bash is missing: $bash"
    }

    $logPath = Join-Path $HostLogsDir $LogName
    Write-RunnerLog "Running MSYS2 command: $Command"
    & $bash -lc $Command *> $logPath
    $exitCode = $LASTEXITCODE
    Write-RunnerLog "MSYS2 command exited with $exitCode"

    if ($exitCode -ne 0) {
        throw "MSYS2 command failed with exit code $exitCode. See $logPath."
    }
}

function Install-ExtraGitPackage {
    Invoke-Msys2Command -Command "pacman -S --needed --noconfirm $GitPackageName" -LogName 'extra-git-install.log'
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
        & $GitExePath --version *> $versionLog
        if ($LASTEXITCODE -ne 0) {
            throw "$Label Git version probe failed. See $versionLog."
        }
    }
}

function Assert-Installed {
    param([bool]$ExpectCommandShim)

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
    }

    Write-RunnerLog 'Installed state assertions passed.'
}

function Assert-Clean {
    Write-RunnerLog 'Asserting clean state.'

    $removedPaths = @(
        'C:\Program Files\MSYS2',
        'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Zsh Prompt.lnk',
        'C:\ProgramData\WindowsZshInstaller\bin\zsh.cmd'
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

try {
    New-Item -ItemType Directory -Force -Path $HostLogsDir | Out-Null
    Remove-Item -LiteralPath $ResultPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $RunnerLog -Force -ErrorAction SilentlyContinue

    Write-RunnerLog 'Sandbox test started.'
    Write-RunnerLog "Payload: $PayloadDir"
    Write-RunnerLog "Logs: $HostLogsDir"

    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    Get-ChildItem -LiteralPath $PayloadDir -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $WorkDir -Recurse -Force
    }
    Write-RunnerLog 'Copied payload into sandbox work directory.'

    Invoke-InstallerAction 'status'
    Invoke-InstallerAction 'install'
    Assert-Installed -ExpectCommandShim $false
    Install-ExtraGitPackage
    Assert-ExtraGitPackage -Expected $true -Label 'after-pacman-install'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-AddCommandShim')
    Assert-Installed -ExpectCommandShim $true
    Assert-ExtraGitPackage -Expected $true -Label 'after-modify-add'

    Invoke-InstallerAction 'repair'
    Assert-Installed -ExpectCommandShim $true
    Assert-ExtraGitPackage -Expected $true -Label 'after-repair'

    Invoke-InstallerAction 'modify' -ExtraArguments @('-RemoveCommandShim')
    Assert-Installed -ExpectCommandShim $false
    Assert-ExtraGitPackage -Expected $true -Label 'after-modify-remove'

    Invoke-InstallerAction 'repair'
    Assert-Installed -ExpectCommandShim $false
    Assert-ExtraGitPackage -Expected $true -Label 'after-repair-disabled'

    Invoke-InstallerAction 'restore'
    Assert-Installed -ExpectCommandShim $false
    Assert-ExtraGitPackage -Expected $false -Label 'after-restore'
    Invoke-InstallerAction 'status'

    Write-Result -Status 'ok' -Message 'Sandbox install/modify/repair/restore package preservation test passed.'
    Write-RunnerLog 'Sandbox test passed.'
} catch {
    $message = $_.Exception.Message
    Write-RunnerLog "Sandbox test failed: $message"
    Write-Result -Status 'failed' -Message $message
    exit 1
}
