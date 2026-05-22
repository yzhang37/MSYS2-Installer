# MSYS2 Installer

This project installs a machine-wide MSYS2 + zsh environment for Windows.

## User entry points

- `Install.cmd`
- `Clean.cmd`
- `Restore.cmd`
- `Repair.cmd`

Each command opens PowerShell with execution policy bypass for this script only.
If administrator rights are required, the PowerShell script asks for UAC elevation.

The command entry points switch the console to UTF-8 and run installer subprocesses
with `LANG=C.UTF-8` / `LC_ALL=C.UTF-8`. This avoids mojibake in classic Console
Host when MSYS2 tools emit UTF-8 output.

## Machine-level state

The installer owns the MSYS2 root and the Start Menu shortcut:

```text
C:\Program Files\MSYS2
C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Zsh Prompt.lnk
```

The installer can optionally create:

```text
C:\ProgramData\WindowsZshInstaller\bin\zsh.cmd
```

When `-AddCommandShim` is used, the installer adds only
`C:\ProgramData\WindowsZshInstaller\bin` to the machine PATH. That directory
contains a small `zsh.cmd` shim, so `cmd.exe` and PowerShell can start zsh by
running:

```cmd
zsh
```

The full MSYS2 `usr\bin` directory is intentionally not added to PATH, because
it contains tools such as `find.exe` and `sort.exe` whose names collide with
Windows tools.

The Zsh launcher uses MSYS2's `-use-full-path` mode. This lets zsh see normal
Windows command-line tools that are already on the Windows PATH, such as Git for
Windows, while still keeping the MSYS2 directories out of the machine PATH.

Windows Terminal support is optional. The core installer creates a normal Start
Menu shortcut and does not require Windows Terminal to exist. When
`-AddWindowsTerminalProfile` is used, the installer adds a profile through the
official machine-wide fragment location:

```text
C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json
```

That profile is harmless on machines without Windows Terminal. If Windows
Terminal is installed later, it can discover the fragment then. Existing
hand-written user profiles are not the primary configuration surface. The
`user-repair` action only migrates a clearly recognized old `Zsh Prompt`
profile that launches MSYS2 zsh without the current launcher flags.

The script uses the official MSYS2 base self-extracting archive, not the GUI
installer. The base archive contains the MSYS2 files only and does not create
per-user Start Menu entries, a registry uninstall entry, or other Windows shell
integration. This wrapper owns the machine-wide Windows integration explicitly.

`Clean.cmd` removes the machine-wide MSYS2 root. Packages later installed with
`pacman`, such as `git`, `vim`, `make`, or `gcc`, are removed with that root.

`Restore.cmd` is a full rebuild. It runs the equivalent of clean and then install,
so it also removes packages later installed with `pacman`. Use it only when the
machine-wide MSYS2 root should return to the initial installer-owned state.

`Repair.cmd` refreshes Windows integration and machine-level defaults without
deleting the MSYS2 root or user-installed `pacman` packages.

## Required C:\opt compatibility layout

The installer also requires a hidden/system `C:\opt` compatibility layout. This
layout avoids path problems caused by spaces in `Program Files`.

The targets are resolved through Windows Known Folder APIs, not hard-coded
directory strings.

On AMD64/X64 Windows:

```text
C:\opt\x86_64 -> official 64-bit Program Files
C:\opt\i386   -> official x86 Program Files
```

On ARM64 Windows:

```text
C:\opt\aarch64 -> official native Program Files
C:\opt\x86_64  -> official x64/native Program Files
C:\opt\i386    -> official x86 Program Files
```

`Clean.cmd` and MSI uninstall intentionally do not remove this layout. It is a
shared machine compatibility layer, contains only junctions, and uses negligible
disk space.

This installer supports AMD64/X64 and ARM64 Windows only.

## User data

The installer does not create or remove per-user zsh files:

```text
%USERPROFILE%\.zshrc
%USERPROFILE%\.zsh\
%USERPROFILE%\.zsh_history
```

MSYS2 is configured with `db_home: windows`, so each Windows user gets their own
home directory automatically.

## Runtime state

The MSYS2 application payload stays under:

```text
C:\Program Files\MSYS2
```

User-writable runtime state is redirected away from that machine application
root:

```text
$HOME       -> C:\Users\<user>
/tmp        -> current user's %TEMP%
/var/tmp    -> current user's %TEMP%
/dev/shm    -> current user's %TEMP%
/dev/mqueue -> current user's %TEMP%
```

The installer writes these MSYS2 mounts with `usertemp` before the first MSYS2
login/first-run command. Ordinary users can write runtime temp locations, but
cannot write program payload directories such as `/usr/bin`, `/ucrt64/bin`, or
`/var/lib/pacman`.

## Default zsh behavior

The installer writes a machine-level `/etc/zsh/zshrc` inside the MSYS2 root.
It provides writable temp defaults, a default prompt, history settings, and
completion setup. A user's own `~/.zshrc` runs after this file and can override
it.

## Logging and future MSI UI

The PowerShell installer writes:

- human-readable logs to `C:\ProgramData\WindowsZshInstaller\logs\*.log`
- machine-readable progress events to
  `C:\ProgramData\WindowsZshInstaller\logs\*.jsonl`

The JSONL progress stream can be consumed by a future richer bootstrapper or
custom installer UI. If ProgramData is not writable before elevation, the script
falls back to the current user's temp directory until an explicit log path is
supplied.

## Direct PowerShell usage

```powershell
.\WindowsZshInstaller.ps1 install
.\WindowsZshInstaller.ps1 clean
.\WindowsZshInstaller.ps1 restore
.\WindowsZshInstaller.ps1 repair
.\WindowsZshInstaller.ps1 modify
.\WindowsZshInstaller.ps1 status
.\WindowsZshInstaller.ps1 user-repair
```

Current action semantics:

```text
install  -> initial machine-wide MSYS2 + zsh setup
clean    -> remove the installer-owned MSYS2 root and Windows entries
restore  -> clean, then install again; this is a destructive factory reset
repair   -> refresh Windows entries and defaults without deleting MSYS2 packages
modify   -> change explicit optional feature selections
status   -> inspect current state
user-repair -> migrate current-user Windows Terminal settings when needed
```

To also create the optional `zsh` command for `cmd.exe` and PowerShell:

```powershell
.\WindowsZshInstaller.ps1 install -AddCommandShim
.\WindowsZshInstaller.ps1 restore -AddCommandShim
.\WindowsZshInstaller.ps1 modify -AddCommandShim
```

To also create the optional Windows Terminal profile fragment:

```powershell
.\WindowsZshInstaller.ps1 install -AddWindowsTerminalProfile
.\WindowsZshInstaller.ps1 restore -AddWindowsTerminalProfile
.\WindowsZshInstaller.ps1 modify -AddWindowsTerminalProfile
```

To remove the optional command shim later:

```powershell
.\WindowsZshInstaller.ps1 modify -RemoveCommandShim
```

To remove the optional Windows Terminal profile fragment later:

```powershell
.\WindowsZshInstaller.ps1 modify -RemoveWindowsTerminalProfile
```

To install optional Common Unix Tools:

```powershell
.\WindowsZshInstaller.ps1 install -AddCommonTool git,openssh
.\WindowsZshInstaller.ps1 restore -AddCommonTool all
.\WindowsZshInstaller.ps1 modify -AddCommonTool git
```

To remove an optional Common Unix Tools feature later:

```powershell
.\WindowsZshInstaller.ps1 modify -RemoveCommonTool openssh
```

`all` currently means the removable 0.1.x Common Unix Tools set: `git` and
`openssh`. Tools such as `curl`, `wget`, OpenSSL, and CA certificates can be
part of the MSYS2 base/runtime set, so they are not exposed as removable
optional leaves yet.

`repair` does not change optional feature selections. If the command shim or
Windows Terminal profile fragment is already configured, `repair` refreshes it;
if an optional feature is not configured, `repair` leaves it disabled.

The first MSI is generated with:

```powershell
.\packaging\Build-Msi.ps1
```

It writes:

```text
out\WindowsZshInstaller-<version>.msi
```

MSI mapping:

```text
Install   -> WindowsZshInstaller.ps1 install
Uninstall -> WindowsZshInstaller.ps1 clean
Repair    -> WindowsZshInstaller.ps1 repair
Modify    -> WindowsZshInstaller.ps1 modify
Reset     -> WindowsZshInstaller.ps1 restore
```

The MSI uses a WiX feature tree for the optional command shim, optional Windows
Terminal profile fragment, and optional Common Unix Tools leaves. Command-line
reset testing is exposed through `WZI_RESTORE=1`; normal MSI Repair remains
non-destructive.
