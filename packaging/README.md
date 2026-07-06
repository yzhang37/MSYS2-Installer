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
Install   -> WindowsZshInstaller.ps1 phase ... -Quiet -MsiManaged
Uninstall -> WindowsZshInstaller.ps1 clean -Quiet -MsiManaged
Repair    -> WindowsZshInstaller.ps1 repair -Quiet -MsiManaged
Modify    -> WindowsZshInstaller.ps1 modify -Quiet -MsiManaged
Reset     -> WindowsZshInstaller.ps1 restore -Quiet -MsiManaged
```

Normal MSI install is more granular than the No-GUI command line. The MSI calls
the shared PowerShell `phase` action for each visible install stage:

```text
prepare-opt
download-msys2
extract-msys2
configure-msys2-runtime
first-run-msys2
update-msys2-core
update-msys2-packages
install-zsh
clean-package-cache
configure-zsh
create-shortcut
write-state
```

The No-GUI `install` action uses the same phase dispatcher internally, so MSI
and script installs share implementation while still giving MSI action-level
progress text.

MSI and script ownership rules:

- Every MSI custom action passes `-MsiManaged`.
- MSI-managed writes mark `install-state.json` with `owner: "msi"` and
  `managedByMsi: true`.
- No-GUI mutating actions no longer fail merely because Windows Installer has a
  product registration. They verify that the registration and install state
  refer to the same product identity and MSYS2 root, then maintain the shared
  product state.
- Script install, repair, and modify try to synchronize Windows Installer
  registration after the real action completes. They look for a local
  `WindowsZshInstaller-<version>.msi` and run it with
  `WZI_ADOPT_EXISTING=1`.
- Script clean performs the real cleanup first, then unregisters matching MSI
  products with `WZI_SKIP_CLEAN=1` so Windows Installer does not recursively run
  clean a second time.
- MSI install can adopt a compatible No-GUI `C:\Program Files\MSYS2` root by
  skipping download/extract and continuing through the shared repair/config
  phases.
- Adoption records optional MSI features from the script-observed state when a
  local MSI package is available. Same-version feature-state refresh is still a
  cautious area: it should avoid creating duplicate product registrations if a
  developer rebuilt the same version with a different ProductCode.

Bootstrap the local build tools, then build:

```powershell
.\eng\Bootstrap-BuildEnvironment.ps1 -InstallMissing
.\packaging\Build-Msi.ps1
```

The bootstrap script installs missing portable build tools under
`%USERPROFILE%\Projects\Common Files` or `WZI_COMMON_FILES`. It does not install
WiX system-wide, does not modify global PATH, and does not create repo-local
`outside\tools` caches. On offline machines, place `wix311-binaries.zip`
directly under Common Files first, then run the same bootstrap command.

The build script writes:

```text
out\WindowsZshInstaller-<version>.msi
```

The release zip builder also includes the same-version MSI when it exists in
`out\`. That lets a script-first release package install the real files first
and then register the product in Windows Settings / Apps & Features through the
same MSI control plane.

WiX discovery order is: explicit `-WixToolsetPath`, `candle.exe` on PATH,
`wix-3.11.2` under the shared Common Files directory, and common WiX v3.11
Program Files install locations. The shared directory is `WZI_COMMON_FILES` when
set, otherwise `%USERPROFILE%\Projects\Common Files`. If WiX is missing,
`-SkipToolDownload` fails with a bootstrap hint; without `-SkipToolDownload`,
`Build-Msi.ps1` downloads the portable `wix311-binaries.zip` into Common Files.
It must never fall back to repo-local `outside\tools`.

By default the build suppresses WiX ICE validation with `light.exe -sval`,
because some development environments cannot run the Windows Installer ICE
actions reliably. Use `-RunIceValidation` when the local Windows Installer
validation environment is known-good.

The MSI UI has a friendly first-run path in front of `WixUI_FeatureTree`.
The first custom setup page exposes simple checkboxes for:

```text
Zsh Prompt shortcut                    required
Add zsh command to cmd.exe/PowerShell  optional
Add Windows Terminal profile           optional
Install Git for the zsh environment    optional
Install OpenSSH for the zsh environment optional
```

If the user selects "Choose advanced customization of components", the MSI
continues to the stock WiX feature tree. Otherwise it shows a summary page and
then starts the install. All real behavior still lives in
`WindowsZshInstaller.ps1`.

The friendly page is not an independent option store. Pressing Next publishes
the checkbox state into MSI feature state before opening either the summary page
or the advanced feature tree. Returning from the advanced feature tree performs
a best-effort reverse sync back into the friendly checkbox properties.
When the advanced feature tree is used, its Next button also syncs the current
feature state back into summary properties and routes through the summary page
before installation.

The summary page intentionally stays compact. It reviews required components
and selected optional features; phase details such as downloading, extracting,
package updates, and cache cleanup belong to the progress page and logs.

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

MSI running as SYSTEM must not rewrite any user's Windows Terminal
`settings.json`. Current-user WT settings are user-owned configuration, so
install, repair, modify, upgrade, and uninstall only manage the machine-level
fragment. If Windows Terminal keeps an orphaned imported profile after the
fragment is removed, leave that cleanup to Windows Terminal's own UI.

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
helper can consume. MSI phase actions use WiX `CAQuietExec64` with per-action
CustomActionData instead of direct EXE custom actions, with `QtExec64` referenced
only to embed the WiX `WixCA` helper. The script launches native child processes
with `CreateNoWindow` plus redirected stdout/stderr to avoid PowerShell/conhost
window flashes during normal MSI execution.

The WiX `MajorUpgrade` authoring allows same-version upgrades because local
development rebuilds use `Product Id="*"`, which creates a new ProductCode for
each MSI. This lets a fixed rebuild replace older registrations instead of
leaving duplicate Apps & Features entries. The package also sets `MsiLogging` so
Windows Installer creates a default log when a GUI install fails.

Repair and modify paths treat common tool packages as idempotent. Before running
`pacman -S`, the script checks each requested package with `pacman -Qq` and
skips packages that are already installed. This avoids taking the pacman
database write lock during repair when Git or OpenSSH is already present.

MSI UI, shell integration names, shortcut text, and Windows Terminal profile
metadata are centralized in `resources\en-US\strings.psd1`. `Build-Msi.ps1`
loads that table, generates a WiX `.wxl` file in `out\msi-build`, and packages
the same resource file under `resources\en-US` beside the installed script. New
UI-facing text should get a stable resource key instead of being hard-coded in
custom actions, MSI XML, registry verbs, shortcut metadata, or Windows Terminal
profile names. The current package ships English resources only.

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

Default Windows Sandbox images do not include Windows Terminal. The checked-in
static `.wsb` files were removed because Windows Sandbox requires absolute host
paths. Generate the active Sandbox configuration from the current repository
root instead:

```powershell
.\sandbox\Start-SandboxTest.ps1
.\sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal
```

For a with-WT Sandbox run, place a Windows Terminal `.msixbundle` plus any
needed AppX dependencies directly under the shared Common Files directory, then
run the with-WT command above.

If no local package is present, the Sandbox runner tries `winget install
Microsoft.WindowsTerminal`. If `winget` is also unavailable, it downloads the
latest stable `.msixbundle` from the official `microsoft/terminal` GitHub
release. For sideloaded WT packages, it also installs
`Microsoft.UI.Xaml.2.8.<arch>.appx` first, using `Common Files` or the official
`microsoft-ui-xaml` GitHub release.
