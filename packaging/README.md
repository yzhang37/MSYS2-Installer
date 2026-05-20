# Packaging Plan

The installation logic is intentionally kept in `WindowsZshInstaller.ps1`.
Packaging layers should call the same actions instead of duplicating behavior.

## Stage 1: PowerShell core

Implemented:

```powershell
.\WindowsZshInstaller.ps1 install
.\WindowsZshInstaller.ps1 clean
.\WindowsZshInstaller.ps1 restore
.\WindowsZshInstaller.ps1 status
```

## Stage 2: Double-click entry points

Implemented:

```text
Install.cmd
Clean.cmd
Restore.cmd
```

These are for early manual testing and for users before an MSI exists.

## Stage 3: MSI

Future MSI mapping:

```text
Install   -> WindowsZshInstaller.ps1 install -Quiet
Uninstall -> WindowsZshInstaller.ps1 clean -Quiet
Repair    -> WindowsZshInstaller.ps1 restore -Quiet
```

If the user selects "Add zsh command to cmd.exe and PowerShell PATH", append
`-AddCommandShim` to the install or repair command. Uninstall always calls
`clean` and removes the shim if it exists.

The MSI should present the `C:\opt` compatibility layout as a required
precondition. The layout is created or verified during install/repair, but it is
not removed during uninstall.

The MSI should hide the PowerShell window and send detailed output to the MSI
log. The script already emits JSONL progress events that a custom action or
helper can consume.

## Stage 4: Rich installer UI

A future bootstrapper or custom UI can:

1. start PowerShell hidden
2. pass explicit `-LogPath` and `-ProgressPath`
3. read the JSONL progress stream
4. display a progress bar and detailed log panel

This can be implemented with WiX Burn, a small C# helper, or another installer
framework without changing the core installation semantics.
