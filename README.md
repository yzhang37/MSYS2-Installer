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

## First-launch `rm` warning

On a brand-new zsh profile, zsh may run its built-in `zsh-newuser-install`
helper. If zsh was started by a stale Windows Terminal profile, a custom
shortcut, or a direct `zsh.exe` command that did not initialize the MSYS2 Unix
PATH, the helper can end with:

```text
zsh-newuser-install:1118: command not found: rm
```

That does not mean MSYS2 failed to install `rm.exe`. The `rm` command lives at:

```text
C:\Program Files\MSYS2\usr\bin\rm.exe
```

The failure means zsh started without `/usr/bin` in `PATH`, so the first-run
helper could not find the external `rm` command during cleanup. Installer-owned
entry points avoid this by launching through:

```text
C:\opt\x86_64\MSYS2\msys2_shell.cmd -defterm -here -no-start -use-full-path -ucrt64 -shell zsh
```

If this warning appears, refresh the installer-owned Start Menu shortcut or
Windows Terminal profile instead of editing `Program Files` by hand.

Windows Terminal support is optional. The core installer creates a normal Start
Menu shortcut and does not require Windows Terminal to exist. When
`-AddWindowsTerminalProfile` is used, the installer adds a profile through the
official machine-wide fragment location:

```text
C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json
```

That profile is harmless on machines without Windows Terminal. If Windows
Terminal is installed later, it can discover the fragment then. Existing
hand-written user profiles are user-owned configuration; the installer does not
rewrite Windows Terminal `settings.json`.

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
```

Current action semantics:

```text
install  -> initial machine-wide MSYS2 + zsh setup
clean    -> remove the installer-owned MSYS2 root and Windows entries
restore  -> clean, then install again; this is a destructive factory reset
repair   -> refresh Windows entries and defaults without deleting MSYS2 packages
modify   -> change explicit optional feature selections
status   -> inspect current state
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
.\eng\Bootstrap-BuildEnvironment.ps1 -InstallMissing
.\packaging\Build-Msi.ps1
```

`Bootstrap-BuildEnvironment.ps1` installs missing portable build tools such as
WiX v3.11.2 under `%USERPROFILE%\Projects\Common Files` or the directory named
by `WZI_COMMON_FILES`. It does not install WiX system-wide, does not modify the
global PATH, and does not create repo-local `outside\tools` caches. On offline
machines, place `wix311-binaries.zip` directly under Common Files first, then
run the same bootstrap command.

It writes:

```text
out\WindowsZshInstaller-<version>.msi
```

MSI mapping:

```text
Install   -> WindowsZshInstaller.ps1 phase ... -MsiManaged
Uninstall -> WindowsZshInstaller.ps1 clean -MsiManaged
Repair    -> WindowsZshInstaller.ps1 repair -MsiManaged
Modify    -> WindowsZshInstaller.ps1 modify -MsiManaged
Reset     -> WindowsZshInstaller.ps1 restore -MsiManaged
```

MSI and No-GUI entry points are treated as one product, not two parallel
installers. `WindowsZshInstaller.ps1` is the shared maintenance backend for
both surfaces. MSI custom actions pass `-MsiManaged`, while direct script
actions verify that any existing Windows Installer registration matches the
same product identity and MSYS2 root before they maintain the shared state.

When a direct script install, repair, or modify completes, the script looks for
a same-version `WindowsZshInstaller-<version>.msi` next to the script, in
`out\`, or in a parent `out\` directory. If it finds one, it invokes Windows
Installer in adopt/register-existing mode so Windows Settings / Apps &
Features shows the product even for a script-first install. Script `modify` also
uses that same-version MSI to refresh Windows Installer feature state. If no
same-version local MSI is available, the script logs a warning and leaves the
actual zsh installation in place. It does not fall back to an arbitrary older or
newer `WindowsZshInstaller-*.msi`.

When a direct script clean runs against an MSI-registered product, it removes
the Windows Installer registration with `WZI_SKIP_CLEAN=1` after the script has
performed the real cleanup. This prevents MSI uninstall from recursively
calling the same clean action again.

If the MSI is installed over a compatible earlier No-GUI MSYS2 root, it adopts
the existing `C:\Program Files\MSYS2` tree instead of downloading and extracting
a second copy. Adoption is intentionally non-destructive: it refreshes machine
configuration and writes MSI-managed product state.

The MSI first shows a friendly custom setup page with checkboxes for the zsh
command shim, Windows Terminal profile, Git, and OpenSSH. Users who want the
full MSI feature tree can choose advanced customization from that page. The
friendly page writes its checkbox state into the MSI feature state before the
feature tree opens, so the two views describe the same selected features.
The summary page is intentionally compact: it reviews selected choices, while
download, extraction, package update, and cleanup details appear as progress
text and logs.
Command-line reset testing is exposed through `WZI_RESTORE=1`; normal MSI
Repair remains non-destructive.

User-visible MSI strings, shell verb names, shortcut names/descriptions, and
Windows Terminal profile names are centralized in:

```text
resources\en-US\strings.psd1
```

`Build-Msi.ps1` generates a WiX `.wxl` localization file from that table and
installs the same resource file beside the script, so later repair/modify runs
reuse the same names. The current package ships English resources only.
