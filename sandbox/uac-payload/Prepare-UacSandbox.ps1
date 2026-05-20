Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$DesktopDir = [Environment]::GetFolderPath('Desktop')
$MappedRoot = Join-Path $DesktopDir 'uac-payload'
$SourceDir = Join-Path $MappedRoot 'installer'
$TestDir = 'C:\UACTest'
$UserName = 'TestAdmin'
$Password = 'Passw0rd!123'
$LogPath = Join-Path $MappedRoot 'prepare-uac-sandbox.log'

function Write-PrepLog {
    param([string]$Message)
    $time = [DateTimeOffset]::Now.ToString('o')
    $line = "[{0}] {1}" -f $time, $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    Write-Host $line
}

New-Item -ItemType Directory -Force -Path $MappedRoot | Out-Null
Remove-Item -LiteralPath $LogPath -Force -ErrorAction SilentlyContinue

Write-PrepLog 'Preparing UAC sandbox.'

if (-not (Test-Path -LiteralPath $SourceDir)) {
    throw "Missing installer source directory: $SourceDir"
}

if (Test-Path -LiteralPath $TestDir) {
    Remove-Item -LiteralPath $TestDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $TestDir | Out-Null
Get-ChildItem -LiteralPath $SourceDir -Force | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $TestDir -Recurse -Force
}
Write-PrepLog "Copied installer payload to $TestDir."

$existingUser = & net.exe user $UserName 2>$null
if ($LASTEXITCODE -ne 0) {
    & net.exe user $UserName $Password /add /y | Out-Null
    Write-PrepLog "Created local user $UserName."
} else {
    & net.exe user $UserName $Password | Out-Null
    Write-PrepLog "Updated password for existing local user $UserName."
}

& net.exe localgroup Administrators $UserName /add 2>$null | Out-Null
& net.exe user $UserName /active:yes | Out-Null
& wmic.exe UserAccount where "Name='$UserName'" set PasswordExpires=false | Out-Null
Write-PrepLog "Ensured $UserName is in Administrators."

$testShell = Join-Path $TestDir 'TestAdminShell.cmd'
[System.IO.File]::WriteAllLines($testShell, @(
    '@echo off',
    'cd /d C:\UACTest',
    'title TestAdmin CMD - should start non-elevated',
    'echo Current user:',
    'whoami',
    'echo.',
    'echo net session result. A non-elevated admin shell should show Access is denied:',
    'net session',
    'echo.',
    'echo Groups and integrity level:',
    'whoami /groups',
    'echo.',
    'echo Run Install.cmd from this window to test UAC elevation.',
    'echo.'
), [System.Text.UTF8Encoding]::new($false))

$openCmd = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'Open TestAdmin CMD.cmd'
[System.IO.File]::WriteAllLines($openCmd, @(
    '@echo off',
    'echo User: TestAdmin',
    'echo Password: Passw0rd!123',
    'echo.',
    'echo Type the password when runas asks for it.',
    'runas /user:%COMPUTERNAME%\TestAdmin "cmd.exe /k C:\UACTest\TestAdminShell.cmd"',
    'pause'
), [System.Text.UTF8Encoding]::new($false))

$readme = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'UAC Test Instructions.txt'
[System.IO.File]::WriteAllLines($readme, @(
    'UAC test sandbox',
    '',
    'Prepared user:',
    '  TestAdmin',
    '  Password: Passw0rd!123',
    '',
    'Steps:',
    '1. Double-click "Open TestAdmin CMD.cmd" on the desktop.',
    '2. Enter the password when runas prompts for it.',
    '3. In the TestAdmin cmd window, verify net session says Access is denied.',
    '4. Run Install.cmd from C:\UACTest.',
    '5. The installer should request UAC elevation before writing Program Files / ProgramData / C:\opt.',
    '',
    'Nothing runs automatically except this preparation script.'
), [System.Text.UTF8Encoding]::new($false))

Write-PrepLog 'Created desktop helpers.'
Write-PrepLog 'UAC sandbox preparation complete.'
