# Packaging Plan

The installation logic is intentionally kept in `WindowsZshInstaller.ps1`.
Packaging layers should call the same actions instead of duplicating behavior.

## Stage 1: PowerShell core

Implemented:

```powershell
.\WindowsZshInstaller.ps1 install
.\WindowsZshInstaller.ps1 clean
.\WindowsZshInstaller.ps1 restore
.\WindowsZshInstaller.ps1 repair
.\WindowsZshInstaller.ps1 modify
.\WindowsZshInstaller.ps1 status
```

Action boundaries:

```text
install  -> initial machine-wide MSYS2 + zsh setup
clean    -> remove the installer-owned MSYS2 root and Windows entries
restore  -> clean, then install again; this deletes pacman-installed packages
repair   -> refresh Windows entries and defaults without deleting MSYS2 packages
modify   -> change explicit optional feature selections
status   -> inspect current state
```

## Stage 2: Double-click entry points

Implemented:

```text
Install.cmd
Clean.cmd
Restore.cmd
Repair.cmd
```

These are for early manual testing and for users before an MSI exists.

## Stage 3: MSI

The MSI layer is generated with WiX v3 and maps to the same PowerShell
backend:

```text
Install   -> WindowsZshInstaller.ps1 install -Quiet
Uninstall -> WindowsZshInstaller.ps1 clean -Quiet
Repair    -> WindowsZshInstaller.ps1 repair -Quiet
Modify    -> WindowsZshInstaller.ps1 modify -Quiet
Reset     -> WindowsZshInstaller.ps1 restore -Quiet
```

Build it with:

```powershell
.\packaging\Build-Msi.ps1
```

The script writes:

```text
out\WindowsZshInstaller-<version>.msi
```

If WiX v3.11 is not installed, the build script downloads the official WiX
3.11.2 binaries into ignored `outside\tools\wix-3.11.2`. Pass
`-SkipToolDownload` to require an already-installed WiX toolset.

By default the build suppresses WiX ICE validation with `light.exe -sval`,
because some development environments cannot run the Windows Installer ICE
actions reliably. Use `-RunIceValidation` when the local Windows Installer
validation environment is known-good.

The first MSI UI uses `WixUI_FeatureTree`. It is intentionally plain, because
all real behavior still lives in `WindowsZshInstaller.ps1`.

If the user selects "Add zsh command to cmd.exe and PowerShell PATH" during
install, append `-AddCommandShim` to the install command. If the user changes
that feature later, use MSI Modify:

```text
Enable zsh command  -> WindowsZshInstaller.ps1 modify -Quiet -AddCommandShim
Disable zsh command -> WindowsZshInstaller.ps1 modify -Quiet -RemoveCommandShim
```

Windows Terminal profile support should also be an optional MSI feature. It
should not be a hard prerequisite and should not make install fail on systems
where Windows Terminal is absent.

Preferred machine-wide implementation:

```text
C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json
```

The fragment should declare a `Zsh Prompt` profile that launches:

```text
C:\opt\x86_64\MSYS2\msys2_shell.cmd -defterm -here -no-start -use-full-path -ucrt64 -shell zsh
```

Use Windows Terminal's documented UUIDv5 fragment GUID rule for the profile ID.
Do not use a random GUID that changes between builds.

MSI running as SYSTEM should not directly rewrite every user's Windows Terminal
`settings.json`. For users with older manually-created profiles, use Active
Setup or a comparable user-context repair step that runs:

```text
WindowsZshInstaller.ps1 user-repair -Quiet
```

That step migrates only clearly identified stale `Zsh Prompt` profiles. If
Windows Terminal settings are missing, skip migration.

MSI Modify mapping for the WT feature:

```text
Enable WT profile  -> WindowsZshInstaller.ps1 modify -Quiet -AddWindowsTerminalProfile
Disable WT profile -> WindowsZshInstaller.ps1 modify -Quiet -RemoveWindowsTerminalProfile
```

Common Unix Tools should be exposed as a feature tree, but only for tools that
are proven removable outside the MSYS2 base package set. In 0.1.x the removable
set is:

```text
Git
OpenSSH
```

MSI mapping:

```text
Enable selected tools  -> WindowsZshInstaller.ps1 modify -Quiet -AddCommonTool git,openssh
Disable selected tools -> WindowsZshInstaller.ps1 modify -Quiet -RemoveCommonTool openssh
```

`-AddCommonTool all` maps to the current removable set. Do not expose curl,
wget, OpenSSL, or CA certificates as removable MSI leaves until package
ownership tests prove they can be safely uninstalled; they may be base/runtime
support for MSYS2 itself.

Uninstall always calls `clean` and removes the shim if it exists.

MSI Repair should be non-destructive. It should recreate `Zsh Prompt.lnk`,
refresh machine-level zsh defaults, verify the `C:\opt` compatibility layout,
and repair an existing optional shim if it is already configured. It should not
change optional feature selections. `restore` remains available as an explicit
reset-to-initial-state operation, not as normal MSI Repair.

Major upgrades must also be non-destructive. The old product's uninstall phase
must not run `clean`; the new product should use the repair path to refresh
machine-level entries while preserving the MSYS2 root and user-installed
packages.

The MSI exposes reset for command-line testing with:

```powershell
msiexec /i out\WindowsZshInstaller-<version>.msi WZI_RESTORE=1
```

The MSI should present the `C:\opt` compatibility layout as a required
precondition. The layout is created or verified during install/repair, but it is
not removed during uninstall.

The MSI should hide the PowerShell window and send detailed output to the MSI
log. The script already emits JSONL progress events that a custom action or
helper can consume.

MSI UI, shell integration names, shortcut text, and Windows Terminal profile
metadata should be MUI-ready. Do not bake a one-off language mapping into custom
actions.

## Stage 4: Rich installer UI

A future bootstrapper or custom UI can:

1. start PowerShell hidden
2. pass explicit `-LogPath` and `-ProgressPath`
3. read the JSONL progress stream
4. display a progress bar and detailed log panel

This can be implemented with WiX Burn, a small C# helper, or another installer
framework without changing the core installation semantics.

## Release zip

The script package can be built with:

```powershell
.\packaging\New-ReleasePackage.ps1
```

It writes `out\WindowsZshInstaller-<version>.zip`. The `out\` directory is
ignored by Git.

## Sandbox WT test input

Default Windows Sandbox images do not include Windows Terminal. For a with-WT
Sandbox run, place a Windows Terminal `.msixbundle` plus any needed AppX
dependencies under `outside\`, then run:

```powershell
.\sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal
```

If no local package is present, the Sandbox runner tries `winget install
Microsoft.WindowsTerminal`. If `winget` is also unavailable, it downloads the
latest stable `.msixbundle` from the official `microsoft/terminal` GitHub
release. For sideloaded WT packages, it also installs
`Microsoft.UI.Xaml.2.8.<arch>.appx` first, using `outside\` or the official
`microsoft-ui-xaml` GitHub release.
