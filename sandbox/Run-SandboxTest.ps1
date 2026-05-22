param(
    [switch]$InstallWindowsTerminal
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

function Assert-WindowsTerminalProfileLaunch {
    param([string]$Label)

    $terminalExe = Get-WindowsTerminalExecutableForTest
    if (-not $terminalExe) {
        throw "$Label expected Windows Terminal to be installed."
    }

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        Close-WindowsTerminalForTest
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
            continue
        }

        Write-RunnerLog "$Label launching Windows Terminal with Zsh Prompt profile, attempt $attempt`: $terminalExe"
        Start-Process -FilePath $terminalExe -ArgumentList '-p "Zsh Prompt"' | Out-Null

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

try {
    New-Item -ItemType Directory -Force -Path $HostLogsDir | Out-Null
    Remove-Item -LiteralPath $ResultPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $RunnerLog -Force -ErrorAction SilentlyContinue

    Write-RunnerLog 'Sandbox test started.'
    Write-RunnerLog "Payload: $PayloadDir"
    Write-RunnerLog "Logs: $HostLogsDir"
    Write-RunnerLog "InstallWindowsTerminal=$InstallWindowsTerminal"

    Install-WindowsTerminalForTest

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
    Assert-Installed -ExpectCommandShim $false -ExpectWindowsTerminalProfile $false
    Assert-CurlHttps -Label 'after-install'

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
    Invoke-InstallerAction 'status'

    Write-Result -Status 'ok' -Message 'Sandbox install/modify/repair/restore package preservation test passed.'
    Write-RunnerLog 'Sandbox test passed.'
} catch {
    $message = $_.Exception.Message
    Write-RunnerLog "Sandbox test failed: $message"
    Write-Result -Status 'failed' -Message $message
    exit 1
}
