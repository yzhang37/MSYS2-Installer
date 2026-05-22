# Windows Zsh Installer Plan

This document tracks the project shape and open work. The product goal is small:
install a clean machine-wide MSYS2 + zsh prompt for Windows, without becoming a
general Windows package manager.

## Product Boundary

Windows Zsh Installer owns:

- machine-wide MSYS2 base installation
- zsh availability
- `C:\opt` compatibility junction layout
- machine-level zsh defaults
- All Users `Zsh Prompt.lnk`
- optional `zsh.cmd` shim managed by this installer
- optional Windows Terminal profile integration managed as a shell integration,
  not as a hard dependency
- optional Common Unix Tools features selected explicitly by the user
- clean, restore, repair, modify, and status operations

Installation principle:

- Windows application files belong under `Program Files`. The MSYS2 program
  root should remain a machine-level application install under `Program Files`,
  unless Windows itself provides a better official machine-level application
  location.
- `C:\opt` is a compatibility layer, not the primary installation root. It must
  not become a workaround that silently moves Windows applications out of
  `Program Files`.
- Mutable runtime state must be separated from immutable application files.
  Problems in `/tmp`, `/var`, shell caches, CA bundle generation, logs, and
  pacman metadata should be solved by explicit state/cache/temp placement,
  permissions, or supported configuration, not by abandoning `Program Files`.

Windows Zsh Installer does not own:

- per-user zsh files such as `~/.zshrc`, `~/.zsh`, or `~/.zsh_history`
- arbitrary user-authored Windows Terminal profiles
- packages users later install with `pacman`
- Git, Node, Python, build tools, or Unix utilities as first-class Windows apps
- long-running background services

## Optional Component Model

The script layer should expose stable feature flags before the MSI exists. The
MSI feature tree should map directly to these flags instead of duplicating
installer behavior.

Feature tree shape:

```text
Windows Zsh Installer
  Zsh Prompt                         required
  Windows Integration                optional
    zsh command shim                 optional
    Windows Terminal profile         optional
    Explorer context menu            future optional
    .sh association                  future optional
  Common Unix Tools                  optional
    Git                              optional
    OpenSSH                          optional
  Included MSYS2 runtime tools       base-owned, not removable in 0.1.x
    curl / wget / OpenSSL            detected or repaired as runtime support
```

Script mapping:

```text
Install selected tools  -> install/restore -AddCommonTool git,openssh
Modify add tools        -> modify -AddCommonTool git,openssh
Modify remove tools     -> modify -RemoveCommonTool openssh
Select all common tools -> -AddCommonTool all
```

Rules:

- Common Unix Tools are not installed by default.
- `modify` is the only normal operation that changes selected optional tools
  after install.
- `repair` must preserve the current optional tool selection and reinstall
  missing selected packages if needed.
- Removing a Common Unix Tools feature means removing the corresponding MSYS
  package selection from this installer, not exposing a global package manager.
- Do not expose a tool as a removable optional feature until Sandbox proves that
  it is not owned by MSYS2's base package set.
- Do not create global Windows PATH exposure for these tools unless a separate
  explicit shim/PATH feature is selected.
- Keep using MSYS packages for the 0.1.x Common Unix Tools set. Do not use
  UCRT/MINGW Git for this feature while the `p11-kit` / `trust.exe`
  `Program Files` issue remains unresolved.
- `wget`, `curl`, OpenSSL, and CA certificates may be present because the MSYS2
  base payload or package manager needs them. Treat them as base/runtime
  support until separate package-ownership tests prove they can be safely
  selected and removed.

## Done

- Install MSYS2 base archive instead of MSYS2 GUI installer.
- Install MSYS2 under `C:\Program Files\MSYS2`.
- Create hidden/system `C:\opt` compatibility layout.
- Configure `db_home: windows` so MSYS2 home maps to each Windows user profile.
- Install `zsh` with `pacman`.
- Create All Users `Zsh Prompt.lnk`.
- Keep Windows Terminal optional; launcher works through normal console hosting.
- Avoid adding full MSYS2 directories to the machine PATH.
- Launch zsh with MSYS2 `-use-full-path` so Windows PATH tools such as Git for
  Windows are available inside zsh without exposing all MSYS2 commands globally.
- Add optional `zsh.cmd` shim through `-AddCommandShim`.
- Add optional Windows Terminal profile fragment through
  `-AddWindowsTerminalProfile`.
- Add current-user Windows Terminal stale profile migration through
  `user-repair`.
- Add `install`, `clean`, `restore`, `repair`, and `status`.
- Add `modify` for explicit optional feature changes.
- Add `Repair.cmd`.
- Define destructive `restore` separately from non-destructive `repair`.
- Define `modify` separately from `repair`; repair must not change optional
  feature selections.
- Configure `db_home: windows` before MSYS2 first-run.
- Redirect `/tmp`, `/var/tmp`, `/dev/shm`, and `/dev/mqueue` with `usertemp`
  before MSYS2 first-run.
- Add machine zsh temp defaults for `TMPDIR` and `TMPPREFIX`.
- Add installed-version marker under `C:\ProgramData\WindowsZshInstaller`.
- Move default logs to `C:\ProgramData\WindowsZshInstaller\logs`, with a temp
  fallback when ProgramData is not writable before elevation.
- Add release zip packaging script under `packaging\New-ReleasePackage.ps1`.
- Verify in Windows Sandbox that `repair` preserves a pacman-installed package
  and `restore` removes it. Git is used only as the test fixture.
- Verify in Windows Sandbox that the installer-owned runtime mounts keep
  ordinary-user temp writes out of `C:\Program Files\MSYS2` while preserving
  program directory protections.
- Verify in Windows Sandbox that the no-Windows-Terminal path installs,
  modifies, repairs, restores, and cleans without requiring Windows Terminal.
- Verify in Windows Sandbox that the with-Windows-Terminal path can prepare a
  missing Windows Terminal install for test, then exercise the optional
  installer-owned profile fragment.
- Verify in Windows Sandbox that Windows Terminal visually lists `Zsh Prompt`
  in the new-tab dropdown, can open it interactively, and stops listing it
  after the installer removes the fragment.
- Harden `C:\ProgramData\WindowsZshInstaller` and its `bin` shim directory so
  normal users cannot replace machine-level command shims.
- Commit initial 0.1.3 version to Git.

## Current MVP 0.1.x

The 0.1.x line should stay focused on the script-based installer and manual
entry points.

- Keep `Install.cmd`, `Clean.cmd`, `Restore.cmd`, and `Repair.cmd`.
- Keep `restore` as an explicit reset-to-initial-state operation.
- Keep `repair` non-destructive.
- Keep Windows Terminal support optional. zsh must remain launchable without
  Windows Terminal.
- Use `status` to distinguish script version from installed machine state.
- Re-run manual Sandbox testing after each behavioral change.
- Package release zip under `out/`, with `out/` ignored by Git.
- Add a dedicated Windows Terminal Sandbox path that installs WT in Sandbox
  first, because default Windows Sandbox images do not include Windows Terminal.
- Add script-level Common Unix Tools feature flags so the future MSI tree has a
  deterministic backend.

## Blocking Runtime State Separation Audit

The current implementation proves that zsh can launch, but it does not yet prove
that the runtime layout is safe. Treat this audit as blocking before calling the
installer healthy.

Known high-risk areas:

- `C:\Program Files\MSYS2` is the real MSYS2 root today. This mixes immutable
  program files with MSYS2 runtime state such as `/tmp`, `/var`, pacman metadata,
  trust database output, shell caches, and first-run skeleton files.
- `C:\opt\x86_64 -> Program Files` is only a compatibility facade. It does not
  reliably hide spaces from Windows-native helpers that resolve their own real
  executable path.
- `/tmp` must not depend on ordinary users writing inside the machine install
  root. zsh here-doc temp files, Oh My Zsh metadata writes, and other shell
  operations need a user-writable temp location.
- UCRT/MINGW `ca-certificates` / `p11-kit extract` is a known risk when the
  real root is under `Program Files`. In Sandbox, `p11-kit` split
  `C:\Program Files\MSYS2\ucrt64\bin\trust.exe` at the space and failed with
  `Files/MSYS2/ucrt64/bin/trust.exe is not a valid command`. Git for Windows can
  hide the same class of issue by shipping a prebuilt `ca-bundle.crt`, but the
  `p11-kit` refresh path itself is still not a reliable supported path here.
- Installer logs must not default to `logs\` beside the script. Keep this
  invariant: logs should go to an explicit mutable location such as
  `%ProgramData%`, a caller-supplied path, or a temp fallback before elevation.
- The machine PATH shim directory under `C:\ProgramData\WindowsZshInstaller\bin`
  contains executable command shims. Its ACL must be verified so normal users
  cannot replace machine-level commands.
- MSYS2 first-run behavior must be checked for per-installing-user state created
  inside the machine root before `db_home: windows` is applied.

Possible direction:

- keep the real MSYS2 application root under `Program Files`
- keep Windows integration machine-wide: All Users shortcut, optional machine
  `zsh.cmd`, and future MSI registration
- make user-writable runtime state explicit: `$HOME`, temp files, shell caches,
  and logs should not silently fall back into the machine install tree
- investigate supported ways to redirect or permission runtime-writable MSYS2
  locations such as `/tmp`, package caches, trust database output, and shell
  cache metadata without making ordinary users owners of application binaries

Write-permission model:

- Ordinary users may write only user/runtime state:
  `$HOME`, `/tmp`, `/var/tmp`, `/dev/shm`, and `/dev/mqueue`.
- Ordinary users must not be able to write program payload directories:
  `/usr`, `/bin`, `/ucrt64/bin`, `/ucrt64/lib`, `/ucrt64/include`,
  `/mingw64`, `/mingw32`, `/clang64`, or `/clangarm64`.
- Ordinary users must not be able to replace machine shell defaults, package
  hooks, package databases, command shims, DLLs, EXEs, or generated trust files.
- Administrator / package-maintenance operations may write machine state:
  `/etc`, `/etc/zsh`, `/etc/pacman.d`, `/etc/pacman.d/gnupg`,
  `/var/lib/pacman`, `/var/cache/pacman`, `/var/log/pacman.log`,
  `/ucrt64/etc/ssl/certs`, and `/ucrt64/etc/pki/ca-trust`.
- Do not solve `/tmp` by granting broad write access to the MSYS2 root or to
  `/usr`, `/ucrt64`, or package payload directories.
- `pacman` should run only from an elevated maintenance context for the
  machine-wide installation.
- Configure `db_home: windows` before the first MSYS2 login/first-run command,
  so the installing user's skeleton files do not get created under
  `C:\Program Files\MSYS2\home`.
- If a writable location stays inside the MSYS2 root, it must be narrowly scoped
  and documented, with Sandbox tests proving normal users cannot modify program
  binaries or command shims through it.

User-writable runtime redirection plan:

- `$HOME`: keep `db_home: windows`, but write it before the first MSYS2
  first-run/login command. The installer should not create
  `C:\Program Files\MSYS2\home\<installing-user>` during setup.
- `/tmp`: prefer an `/etc/fstab` `usertemp` mount so `/tmp` resolves to the
  current Windows user's `%TEMP%`, not to `C:\Program Files\MSYS2\tmp`.
- zsh temp files: set machine zsh defaults so interactive zsh has a writable
  temp prefix, for example `TMPDIR=/tmp` and `TMPPREFIX=/tmp/zsh`, after `/tmp`
  is redirected.
- `/var/tmp`: test whether `usertemp` works directly for `/var/tmp`. If not,
  test a bind mount or symlink strategy that makes `/var/tmp` follow `/tmp`.
- `/dev/shm` and `/dev/mqueue`: test `usertemp` or another runtime mount first.
  If MSYS2 does not support a clean redirect for these paths, use only narrow
  leaf-directory ACLs as a fallback, never broad write access to the MSYS2 root.
- Sandbox validation must prove ordinary users can write the redirected runtime
  paths and still cannot write `/usr`, `/ucrt64/bin`, `/ucrt64/lib`, package
  hooks, package databases, command shims, DLLs, or EXEs.

Sandbox result, 2026-05-21:

- Detailed trial-and-error notes are kept in `EXPERIMENTS.md`. Keep those
  failed attempts documented; they are part of the design record.
- Before runtime redirection, a standard user could not write `/tmp`,
  `/var/tmp`, `/dev/shm`, or `/dev/mqueue`; all of them resolved inside
  `C:\Program Files\MSYS2`.
- `db_home: windows` correctly gives a standard user `HOME=/c/Users/<user>`,
  and that HOME is writable.
- The current installer still creates the installing user's skeleton directory
  under `C:\Program Files\MSYS2\home` before `db_home: windows` is applied.
  This confirms that installer ordering must be fixed.
- `usertemp` works in Sandbox for all four tested runtime mount points:
  `/tmp`, `/var/tmp`, `/dev/shm`, and `/dev/mqueue`.
- After adding the `usertemp` mounts, a standard user can write `/tmp`,
  `/var/tmp`, `/dev/shm`, and `/dev/mqueue`.
- After adding the `usertemp` mounts, a standard user still cannot write
  `/usr/bin`, `/ucrt64/bin`, or `/var/lib/pacman`.
- zsh here-doc temp file creation succeeds after the runtime temp redirect.
- Test scripts must write MSYS2 config files as UTF-8 without BOM or ASCII.
  PowerShell 5 `Set-Content -Encoding UTF8` adds a BOM and can break MSYS2
  config parsing such as `/etc/fstab`.

Implementation result, 2026-05-21:

- Version 0.1.6 configures `db_home: windows` and runtime `usertemp` mounts
  before the first MSYS2 login/first-run command.
- Sandbox product verification showed `/home` no longer gets an installing-user
  skeleton directory before `db_home: windows`.
- Sandbox product verification showed `/tmp`, `/var/tmp`, `/dev/shm`, and
  `/dev/mqueue` are mounted to the current user's `%TEMP%` immediately after
  install.
- Sandbox product verification showed a standard user can write `$HOME` and the
  runtime temp mounts, still cannot write `/usr/bin`, `/ucrt64/bin`, or
  `/var/lib/pacman`, and `zsh` here-doc temp creation succeeds.

Implementation result, 0.1.8:

- `install`, `restore`, and `modify` can create the optional machine-wide
  Windows Terminal fragment with `-AddWindowsTerminalProfile`.
- `modify -RemoveWindowsTerminalProfile` and `clean` remove the fragment.
- `repair` refreshes the fragment only when it already exists; repair does not
  turn optional Windows Terminal integration on or off.
- `user-repair` can migrate the current user's stale Windows Terminal
  `settings.json` profile when it clearly points to `MSYS2\msys2_shell.cmd`
  with `-shell zsh` but lacks `-use-full-path`.
- `install-state.json` records the installed script version and optional
  feature state.
- Default logs use ProgramData with a temp fallback.
- `packaging\New-ReleasePackage.ps1` creates the ignored `out\` release zip.
- `sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal` can prepare a Sandbox
  run that installs WT from local AppX packages in `outside\` or, if available,
  from `winget`. If neither is available, it downloads the latest stable
  `.msixbundle` from the official `microsoft/terminal` GitHub release. The
  with-WT runner also installs `Microsoft.UI.Xaml.2.8.<arch>.appx` first when
  sideloading WT, because the WT package depends on that framework.

Implementation result, 2026-05-22:

- The no-Windows-Terminal Sandbox matrix passed end to end.
- The with-Windows-Terminal Sandbox matrix passed end to end after installing
  Windows Terminal into Sandbox through the GitHub MSIX fallback path.
- The test fixture now uses MSYS `git` for HTTPS package-preservation checks.
  UCRT/MINGW `p11-kit extract` remains a documented risk under `Program Files`
  and is not treated as a supported 0.1.x runtime path.
- The optional shim directory ACL is hardened and verified so ordinary users
  have read/execute only.
- The remaining WT visual test debt is paid: Sandbox opens Windows Terminal,
  verifies `Zsh Prompt` appears in the dropdown, launches it with the profile
  selector, removes the fragment, and verifies the dropdown no longer exposes
  `Zsh Prompt`.

Implementation result, 0.1.9:

- Added script-level Common Unix Tools feature flags:
  `-AddCommonTool` and `-RemoveCommonTool`.
- `-AddCommonTool all` currently expands to the removable 0.1.x optional set:
  `git` and `openssh`.
- `install` and `restore` accept add selections but reject remove selections.
- `modify` can add/remove selected Common Unix Tools.
- `repair` preserves existing Common Unix Tools selections and reinstalls
  missing selected packages.
- Sandbox showed `wget` is owned by the MSYS2 `base` package set and cannot be
  treated as a removable optional leaf.
- Sandbox showed `openssh` cannot be removed while MSYS Git is installed,
  because Git depends on OpenSSH. The test matrix now verifies OpenSSH
  add/repair/remove before installing Git as the separate user pacman fixture.
- No-WT and with-WT Sandbox matrices passed with the Common Unix Tools flow.

## MSI 0.2

The MSI calls the same PowerShell logic instead of duplicating behavior.

Expected mapping:

```text
Install   -> WindowsZshInstaller.ps1 install -Quiet
Uninstall -> WindowsZshInstaller.ps1 clean -Quiet
Repair    -> WindowsZshInstaller.ps1 repair -Quiet
Modify    -> WindowsZshInstaller.ps1 modify -Quiet
Reset     -> WindowsZshInstaller.ps1 restore -Quiet
```

MSI UI options:

- required notice for the `C:\opt` compatibility layout
- optional "Add zsh command to cmd.exe and PowerShell PATH"
- optional "Add Windows Terminal profile"
- optional "Common Unix Tools" feature tree:
  Git and OpenSSH for 0.1.x; keep curl, wget, OpenSSL, and CA certificates as
  base/runtime support until removability is proven
- optional Windows Explorer integration, if implemented
- optional `.sh` file association, if implemented

MSI requirements:

- hide the PowerShell window
- write detailed MSI logs
- consume JSONL progress if using a custom helper or bootstrapper
- support MUI-ready resources for MSI UI, shell integrations, and shortcuts;
  do not rely on one-off language string mappings
- never map MSI Repair to `restore`
- never use MSI Repair to change optional feature selections
- map MSI Modify feature changes to `modify -AddCommonTool` and
  `modify -RemoveCommonTool`
- preserve user HOME files
- leave `C:\opt` in place on uninstall
- keep Windows Terminal integration optional and non-fatal. MSI must succeed on
  machines where Windows Terminal is not installed.

Current MSI builder:

```powershell
.\packaging\Build-Msi.ps1
```

Output:

```text
out\WindowsZshInstaller-<version>.msi
```

Implementation notes:

- WiX v3 `WixUI_FeatureTree` is the first MSI UI.
- The builder suppresses ICE validation by default because the local build
  environment may not be able to run Windows Installer ICE actions; pass
  `-RunIceValidation` for a stricter release validation machine.
- Core installer files are installed under
  `C:\Program Files\Windows Zsh Installer`.
- Optional MSI feature markers are stored under
  `HKLM\Software\WindowsZshInstaller\MSI`; the actual runtime state remains
  owned by `WindowsZshInstaller.ps1`.
- Normal MSI uninstall maps to `clean`.
- Normal MSI repair maps to non-destructive `repair`.
- MajorUpgrade removes the old MSI registration without running `clean`; the
  new MSI uses the `repair` path so upgrading the package does not delete the
  MSYS2 root or pacman-installed packages.
- MSI feature selection changes map to `modify`.
- Command-line reset testing is exposed through `WZI_RESTORE=1`; a richer reset
  button belongs to a later custom UI/bootstrapper.

## Windows Integrations

Potential optional integrations:

- `zsh.cmd` shim in `C:\ProgramData\WindowsZshInstaller\bin`
- Explorer context menu: "Open Zsh Prompt here"
- Windows Terminal profile, but never required
- `.sh` file association through a wrapper

Design notes:

- Do not put full MSYS2 `usr\bin`, `ucrt64\bin`, or similar directories into the
  machine PATH by default.
- The current product-owned shim is `zsh.cmd` only.
- Windows Terminal support uses an official JSON fragment instead of
  directly rewriting every user's `settings.json` as the primary path.
- Machine-level Windows Terminal fragment location:
  `C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json`.
- Current-user Windows Terminal fragment location, if a future user-only install
  mode exists:
  `%LOCALAPPDATA%\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json`.
- The Windows Terminal profile uses a stable GUID generated with Windows
  Terminal's documented UUIDv5 fragment rule, using the Windows Terminal
  fragment namespace, an application namespace for `WindowsZshInstaller`, and
  profile name `Zsh Prompt`.
- Fragment command line should launch the same MSYS2 entry point as the Start
  Menu shortcut:
  `C:\opt\x86_64\MSYS2\msys2_shell.cmd -defterm -here -no-start -use-full-path -ucrt64 -shell zsh`.
- Windows Terminal fragments are declarative. They add/update the installer
  profile for users who have Windows Terminal, and they are harmless for users
  who do not have it.
- Do not treat a missing Windows Terminal install as an installer error.
- Per-user Windows Terminal `settings.json` migration is separate from fragment
  creation. Only touch `settings.json` when a known old `Zsh Prompt` profile is
  detected, such as a profile whose command line points at `MSYS2\msys2_shell.cmd`
  with `-shell zsh` but lacks required launcher flags like `-use-full-path`.
- Because MSI runs elevated or as SYSTEM, per-user Windows Terminal migration
  should call `user-repair` from a user-context mechanism, for example Active
  Setup or a future first-run helper. The user-context migration must skip
  missing Windows Terminal settings and must not rewrite unrelated profiles.
- Do not add tool-specific shims such as `git.cmd` to the current product
  roadmap. Advanced users can configure absolute tool paths or maintain their
  own shims.
- `.sh` association should be optional because `zsh` is not a strict `bash`
  script compatibility layer.
- If `.sh` association exists, prefer "Run with Zsh" / "Run with Bash" style
  verbs over silently taking over all shell scripts.

## Pacman And Shim Ideas

`pacman` remains the MSYS2 package manager. The installer should not become a
package manager.

Possible advanced features:

- `shims refresh`: scan selected pacman-installed commands and regenerate
  Windows shim files.
- `shims add git`: explicitly create a shim for one command.
- `shims remove git`: remove one shim.
- optional pacman wrapper that runs real `pacman` and refreshes shims afterward.
- optional pacman hook, only if the permission model is clean.

Open questions:

- Should shims be machine-level only, user-level only, or both?
- Should shim generation use an allowlist, denylist, or explicit per-command
  opt-in?
- How should helper executables from packages be filtered out?
- How should conflicts with Windows commands such as `find.exe` and `sort.exe`
  be reported?

Current preference:

- default to only `zsh.cmd`
- let users configure Windows apps such as VS Code with absolute tool paths
- add more shims only as explicit advanced choices

## Not Default

These may be useful but should not be default behavior:

- installing Git for Windows
- installing Git, Node, Python, build tools, or editors through pacman
- exposing all pacman-installed commands globally
- adding full MSYS2 directories to machine PATH
- associating `.sh` files automatically
- installing pacman hooks automatically
- running a background service to watch package changes

## Test Matrix

Minimum Sandbox checks:

- fresh install creates MSYS2, zsh, `C:\opt`, and `Zsh Prompt.lnk`
- default install does not create `zsh.cmd`
- `modify -AddCommandShim` creates `zsh.cmd`
- `modify -RemoveCommandShim` removes `zsh.cmd`
- `repair` preserves the current optional shim selection
- `repair` preserves pacman-installed packages
- `restore` removes pacman-installed packages
- `clean` removes MSYS2 and Windows entries but keeps `C:\opt`
- Start Menu entry opens zsh for a fresh Windows user
- optional Windows Terminal fragment appears as `Zsh Prompt` when Windows
  Terminal is installed. Default Sandbox does not include Windows Terminal, so
  use `sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal` for this path.
- installing without Windows Terminal does not fail
- existing stale user Windows Terminal profile that launches `msys2_shell.cmd`
  without `-use-full-path` is migrated by user-context repair
- unrelated user Windows Terminal profiles remain unchanged
- HOME resolves to the Windows user profile
- `/tmp` or the configured zsh temp prefix is writable by a normal user
- Oh My Zsh or an equivalent compinit cache probe does not rebuild every launch
- MSYS `curl` can access HTTPS after install
- MSYS `git` can access HTTPS after installing Git with pacman
- `modify -AddCommonTool git` installs MSYS Git and records the feature state
- `repair` preserves selected Common Unix Tools
- `modify -RemoveCommonTool openssh` removes the selected feature and package
- MSYS `ca-bundle.crt` exists and is non-empty after install/repair
- `p11-kit extract` either succeeds or is explicitly not part of the supported
  runtime path
- no installing-user home/cache files remain inside the machine MSYS2 root
- installer logs can be written when the script is installed in a read-only
  program directory
- `C:\ProgramData\WindowsZshInstaller\bin` is not writable by normal users

Future checks:

- MSI install, repair, uninstall, reset
- non-admin launch triggers UAC when needed
- ARM64 path strategy
- Explorer context menu behavior
- `.sh` association behavior
