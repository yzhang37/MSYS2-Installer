# Experiment Log

This file keeps failed attempts, debugging notes, and final observations. Do not
collapse it into only the successful path. The failed paths are part of the
design record.

## 2026-05-21 - Runtime State Separation In Windows Sandbox

Goal:

- Keep the MSYS2 application payload under `C:\Program Files\MSYS2`.
- Move user-writable runtime state away from the machine install tree.
- Prove ordinary users can write runtime paths but cannot replace program files
  or package-manager state.

Target runtime layout:

```text
$HOME       -> C:\Users\<user>
/tmp        -> current user's %TEMP%
/var/tmp    -> current user's %TEMP% or /tmp
/dev/shm    -> user runtime temp
/dev/mqueue -> user runtime temp
```

### Sandbox Harness

The runtime-state test used a Windows Sandbox payload under:

```text
sandbox/runtime-state-payload/
```

That payload is intentionally ignored by Git. It contains generated test
scripts, copied installer files, and logs. The durable record is this file.

The final harness used:

- a `.wsb` file that maps the payload directory into the Sandbox
- `SandboxBootstrap.cmd`
- `schtasks.exe` to decouple the long installer run from `LogonCommand`
- `RuntimeStateTest.ps1`
- a standard local user named `RuntimeUser`

### Trial 1 - Direct User Creation With `net user`

Attempt:

- Run a PowerShell test script from `LogonCommand`.
- Create or update the standard test user with `net.exe user`.

Failure:

```text
The user name could not be found.
```

Cause:

- The script used `$ErrorActionPreference = 'Stop'`.
- `net user RuntimeUser` wrote an error for the missing user.
- The missing-user check was intended, but stderr behavior stopped the script
  before the user could be created.

Fix:

- Use PowerShell local-user APIs instead:
  `Get-LocalUser`, `New-LocalUser`, `Set-LocalUser`, `Enable-LocalUser`.
- Use built-in group SIDs instead of localized group names:
  `S-1-5-32-545` for Users and `S-1-5-32-544` for Administrators.

Result:

- The standard user was created reliably in Windows Sandbox.

### Trial 2 - Closing Sandbox The Wrong Way

Attempt:

- Stop or kill `WindowsSandboxRemoteSession`, then inspect or kill remaining
  `vmwp` and `vmmemWindowsSandbox` processes.
- Continue host-side polling for `sandbox-result.json` even after the Sandbox
  UI/processes had already been closed.
- Try to recover a lost close surface by relaunching Sandbox.

Failure:

```text
Access is denied
```

One host poller also ran for about 18 minutes after the Sandbox was already
gone. That wait was not an installer action; it was only checking for a result
file every few seconds. Once Sandbox has stopped, no result file can be written
back, so continuing to poll is just noise.

Cause:

- `vmwp` and `vmmemWindowsSandbox` are owned by the Host Compute Service /
  virtualization stack.
- Killing those processes directly is the wrong control surface.
- It can also leave confusing partial Sandbox state during repeated tests.
- Relaunching Sandbox to regain a window can create or attach to a different
  Sandbox instance, so it is not a cleanup method.
- A generic UI Automation click on any visible confirmation button is too
  broad. It must be scoped to the Windows Sandbox close confirmation dialog.

Fix:

- Close the `WindowsSandboxRemoteSession` window normally.
- Confirm the Windows Sandbox close dialog by invoking its confirmation button
  through scoped UI Automation when needed.
- Wait for `WindowsSandboxRemoteSession`, `WindowsSandboxServer`,
  `vmmemWindowsSandbox`, and related `vmwp` processes to disappear naturally.
- If the session window is already gone but backend `vmmem`/`vmwp` remains,
  stop automation, record the residual state, and notify the user instead of
  killing virtualization processes.
- Host-side polling must check Sandbox liveness. If the Sandbox is gone, stop
  waiting for `sandbox-result.json` immediately.

Result:

- The durable rule is now recorded in `AGENT.md`: close the Sandbox window and
  confirm the close dialog; never use process-kill paths for normal Sandbox
  cleanup.

### Trial 3 - `LogonCommand` Was Too Fragile For Long Work

Attempt:

- Have the `.wsb` `LogonCommand` directly run the full test script.

Failure:

- Some reruns produced no runner log.
- During one host-side wait, the runner pipe closed before the process returned.

Cause:

- A long-running install/download/update flow is a poor direct payload for
  `LogonCommand`.
- It is hard to distinguish "Sandbox did not start", "mapped folder is not
  ready", and "long task is still running".

Fix:

- Add `SandboxBootstrap.cmd`.
- Bootstrap waits for the mapped payload directory.
- Bootstrap registers and immediately runs a scheduled task:

```text
schtasks /Create /TN WindowsZshRuntimeStateTest /SC ONLOGON ...
schtasks /Run /TN WindowsZshRuntimeStateTest
```

Result:

- The test flow consistently reached the installer and later validation steps.

### Trial 4 - Inline `bash -lc` Quoting Broke The Test

Attempt:

- Run mount and path checks through inline commands such as:

```text
bash.exe -lc 'mount; for p in ...; do printf "%s -> " "$p"; cygpath -w "$p"; done'
```

Failure:

```text
->: -c: line 2: syntax error: unexpected end of file in `for'
```

Cause:

- The command passed through PowerShell, Win32 argv parsing, and `bash -lc`.
- The inline script contained multiple nested quoting layers.
- The test failed because of the harness, not because of MSYS2 mount behavior.

Fix:

- Write temporary `.sh` files with UTF-8 no BOM.
- Run `bash.exe C:\RuntimeStateTest\<check>.sh` instead of a large inline
  command.

Result:

- The mount checks executed correctly.

### Trial 5 - Non-login Bash Had A Minimal PATH

Attempt:

- Run generated `.sh` files through non-login `bash.exe`.

Failure:

```text
mount: command not found
```

Cause:

- The test intentionally avoided login shell state.
- Without login initialization, the shell did not have the expected MSYS2 PATH.

Fix:

- Add an explicit test PATH at the top of generated scripts:

```sh
export PATH=/usr/bin:/bin:/ucrt64/bin:$PATH
```

Result:

- `mount`, `cygpath`, `touch`, `rm`, and `zsh` resolved during the tests.

### Trial 6 - PowerShell 5 UTF-8 BOM Broke `/etc/fstab`

Attempt:

- Append runtime-state mounts to `/etc/fstab` using:

```powershell
Set-Content -Encoding UTF8
```

Failure:

```text
fstab_read_flags: invalid fstab option - 'description'
```

Cause:

- Windows PowerShell 5 writes UTF-8 with BOM for `-Encoding UTF8`.
- MSYS2/Cygwin fstab parsing did not tolerate that BOM cleanly.
- The parser then misread the existing comment text.

Fix:

- Write MSYS2 config files with UTF-8 no BOM:

```powershell
[System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
```

Result:

- `/etc/fstab` parsed correctly after the change.

### Trial 7 - Result JSON Accidentally Serialized PowerShell Metadata

Attempt:

- Store the standard-user command output from:

```powershell
Get-Content -Raw
```

Failure:

- `runtime-state-result.json` became huge and included PowerShell extended
  object metadata such as `PSDrive`, provider information, and large type data.

Cause:

- The result object captured a PowerShell object with extended properties
  instead of a plain string.

Fix:

- Read log output with:

```powershell
[System.IO.File]::ReadAllText($outputPath)
```

Result:

- Result JSON stayed small and useful.

### Successful Runtime-State Test

Before fstab changes:

```text
/tmp        -> C:\Program Files\MSYS2\tmp
/var/tmp    -> C:\Program Files\MSYS2\var\tmp
/dev/shm    -> C:\Program Files\MSYS2\dev\shm
/dev/mqueue -> C:\Program Files\MSYS2\dev\mqueue
```

Standard user before fstab changes:

```text
HOME=/c/Users/RuntimeUser
HOME writable
/tmp not-writable
/var/tmp not-writable
/dev/shm not-writable
/dev/mqueue not-writable
/usr/bin not-writable
/ucrt64/bin not-writable
/var/lib/pacman not-writable
```

Experimental fstab entries:

```fstab
none /tmp usertemp binary,posix=0,noacl 0 0
none /var/tmp usertemp binary,posix=0,noacl 0 0
none /dev/shm usertemp binary,posix=0,noacl 0 0
none /dev/mqueue usertemp binary,posix=0,noacl 0 0
```

After fstab changes:

```text
/tmp        -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
/var/tmp    -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
/dev/shm    -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
/dev/mqueue -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
```

Standard user after fstab changes:

```text
HOME=/c/Users/RuntimeUser
HOME writable
/tmp writable
/var/tmp writable
/dev/shm writable
/dev/mqueue writable
/usr/bin not-writable
/ucrt64/bin not-writable
/var/lib/pacman not-writable
zsh-heredoc-ok
```

Important caveat:

- The current installer still creates the installing user's skeleton directory
  under `C:\Program Files\MSYS2\home` before `db_home: windows` is applied.
- This does not break later standard-user `HOME`, but it proves installer
  ordering is wrong and must be fixed.

### Decisions From This Experiment

- Keep MSYS2 installed under `C:\Program Files\MSYS2`.
- Keep `C:\opt` as a compatibility facade only.
- Use `db_home: windows` before first MSYS2 first-run/login.
- Use `usertemp` mounts for `/tmp`, `/var/tmp`, `/dev/shm`, and `/dev/mqueue`
  unless later package testing finds a specific incompatibility.
- Do not grant broad ordinary-user write access to the MSYS2 root.
- Write MSYS2 config files with UTF-8 no BOM or ASCII.
- Set zsh defaults after runtime temp redirect:

```zsh
export TMPDIR="${TMPDIR:-/tmp}"
export TMPPREFIX="${TMPPREFIX:-/tmp/zsh}"
```

### Follow-up Work

- Add Sandbox checks for `/ucrt64/etc/ssl/certs/ca-bundle.crt` after install
  and repair.
- Add ACL checks for the machine shim directory:
  `C:\ProgramData\WindowsZshInstaller\bin`.

## 2026-05-21 - Product Verification After Installer Fix

After the runtime-state experiment, `WindowsZshInstaller.ps1` version 0.1.6 was
updated to:

- write `db_home: windows` before the first MSYS2 first-run/login command
- write `/etc/fstab` runtime `usertemp` mounts before the first MSYS2
  first-run/login command
- write MSYS2 config files with UTF-8 no BOM
- set machine zsh defaults for `TMPDIR=/tmp` and `TMPPREFIX=/tmp/zsh`

The Sandbox payload was changed from an experiment that manually appended
`/etc/fstab` entries into a product verification that only runs the installer
and inspects the installed result.

Installed mount result:

```text
C:/Users/WDAGUtilityAccount/AppData/Local/Temp on /dev/mqueue type ntfs (binary,noacl,posix=0,usertemp)
C:/Users/WDAGUtilityAccount/AppData/Local/Temp on /dev/shm type ntfs (binary,noacl,posix=0,usertemp)
C:/Users/WDAGUtilityAccount/AppData/Local/Temp on /var/tmp type ntfs (binary,noacl,posix=0,usertemp)
C:/Users/WDAGUtilityAccount/AppData/Local/Temp on /tmp type ntfs (binary,noacl,posix=0,usertemp)
```

Installed path result:

```text
/tmp        -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
/var/tmp    -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
/dev/shm    -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
/dev/mqueue -> C:\Users\WDAGUtilityAccount\AppData\Local\Temp
```

The installer no longer created an installing-user skeleton directory under
`C:\Program Files\MSYS2\home` during first-run.

Standard-user result after install:

```text
HOME=/c/Users/RuntimeUser
HOME writable
/tmp writable
/var/tmp writable
/dev/shm writable
/dev/mqueue writable
/usr/bin not-writable
/ucrt64/bin not-writable
/var/lib/pacman not-writable
zsh-heredoc-ok
```

Conclusion:

- The install script now implements the runtime-state separation plan for
  `$HOME`, `/tmp`, `/var/tmp`, `/dev/shm`, and `/dev/mqueue`.
- Program payload and pacman database paths remained protected from a standard
  user in the Sandbox test.

## 2026-05-21 - Windows PATH Inheritance After Restore

Observation:

- After a physical-machine `restore`, Oh My Zsh startup became fast on the
  second launch, confirming the temp/cache fix.
- Oh My Zsh then printed:

```text
/c/Users/lacus/.oh-my-zsh/tools/check_for_upgrade.sh:31: command not found: git
```

Cause:

- `restore` removed pacman-installed packages from the MSYS2 root, including
  the previous MSYS2 `git`.
- Git for Windows was still installed and present on the Windows machine PATH
  through `C:\Program Files\Git\cmd`.
- The installer-created shortcut and `zsh.cmd` did not include
  `msys2_shell.cmd -use-full-path`, so Windows PATH tools were not visible
  inside zsh.

Decision:

- Do not install a second Git through pacman by default.
- Keep MSYS2 directories out of the machine PATH.
- Add `-use-full-path` to the installer-created Zsh shortcut and optional
  `zsh.cmd` shim, so Git for Windows and other normal Windows PATH tools can be
  found inside zsh.

## 2026-05-21 - Stale Windows Terminal Profile After Launcher Fix

Observation:

- The All Users `Zsh Prompt.lnk` and optional `zsh.cmd` were updated to include
  `-use-full-path`.
- Launching through the user's existing Windows Terminal profile still printed:

```text
/c/Users/lacus/.oh-my-zsh/tools/check_for_upgrade.sh:31: command not found: git
```

Diagnosis:

- The running Windows Terminal tab was not using the Start Menu shortcut or
  `zsh.cmd`.
- Its process command line was an older hand-written profile:

```text
C:\WINDOWS\system32\cmd.exe /c C:/opt/x86_64/MSYS2/msys2_shell.cmd -defterm -here -no-start -ucrt64 -shell zsh
```

- That command line lacked `-use-full-path`, so Git for Windows on the Windows
  PATH was not visible inside zsh.

Rejected approach:

- Do not make the installer primarily rewrite every user's Windows Terminal
  `settings.json`. Windows Terminal settings are user-owned JSONC files, often
  with comments, formatting, and unrelated profiles. A machine installer should
  not broadly rewrite them as its normal path.

Better approach found:

- Windows Terminal has an official JSON fragment mechanism for application
  installers.
- Machine-wide web/MSI installers can place fragments under:

```text
C:\ProgramData\Microsoft\Windows Terminal\Fragments\{app-name}\{file-name}.json
```

- Current-user installs can place fragments under:

```text
%LOCALAPPDATA%\Microsoft\Windows Terminal\Fragments\{app-name}\{file-name}.json
```

Decision:

- Treat Windows Terminal profile support as an optional shell integration.
- Use a ProgramData fragment for the machine-wide MSI feature.
- Generate the profile GUID with Windows Terminal's documented UUIDv5 fragment
  rule rather than a random one-off GUID.
- Keep Windows Terminal missing/non-installed as a non-error condition.
- Use user-context migration only for clearly recognized stale `Zsh Prompt`
  profiles that point to `MSYS2\msys2_shell.cmd` and are missing required flags
  such as `-use-full-path`.
- For MSI, run that per-user migration through Active Setup or an equivalent
  user-context first-run repair, because SYSTEM cannot safely mutate every
  user's Windows Terminal settings.

Reference:

- Microsoft Learn: Windows Terminal JSON fragment extensions
  https://learn.microsoft.com/en-us/windows/terminal/json-fragment-extensions

## 2026-05-21 - 0.1.8 Windows Terminal Integration Implementation

Implemented:

- `-AddWindowsTerminalProfile` creates:

```text
C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json
```

- `-RemoveWindowsTerminalProfile` removes that fragment.
- `repair` refreshes the fragment only if it already exists.
- `user-repair` migrates current-user stale Windows Terminal command lines
  without parsing or rewriting the whole JSONC file.
- The migration is conservative: it only replaces a `commandline` string that
  contains `MSYS2\msys2_shell.cmd`, contains `-shell zsh`, and lacks
  `-use-full-path`.
- A backup file is created next to the user's `settings.json` before writing.

Local non-destructive checks:

- `status` succeeded with explicit temp log paths.
- A fake `%LOCALAPPDATA%` Windows Terminal `settings.json` containing comments
  was migrated in place. The stale zsh command gained `-use-full-path`, the
  unrelated PowerShell profile stayed unchanged, and a backup was created.
- `packaging\New-ReleasePackage.ps1` generated:

```text
out\WindowsZshInstaller-0.1.8.zip
```

Sandbox note:

- Default Windows Sandbox does not include Windows Terminal, so the normal
  Sandbox test can validate that the fragment file is created and that install
  still succeeds without WT.
- `sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal` prepares a with-WT path.
  It copies local WT/AppX dependency packages from `outside\` when present, or
  tries `winget install Microsoft.WindowsTerminal` inside Sandbox.
- First `-WithWindowsTerminal` attempt failed because default Sandbox had no WT,
  no local package, and no `winget.exe`.
- The with-WT runner now has a third fallback: download the latest stable
  Windows Terminal `.msixbundle` from the official `microsoft/terminal` GitHub
  release and install it with `Add-AppxPackage`.
- The first GitHub-download install then failed with `0x80073CF3`. Inspecting
  the downloaded WT bundle showed the inner `AppxManifest.xml` depends on
  `Microsoft.UI.Xaml.2.8` with minimum version `8.2305.5001.0`.
- The with-WT runner now installs `Microsoft.UI.Xaml.2.8.<arch>.appx` first,
  using a local `outside\` package if present or the latest official
  `microsoft-ui-xaml` GitHub 2.8 release otherwise.
- The GitHub releases API needed `per_page=100` to find older `v2.8.x`
  releases because newer WinUI 3 releases dominate the first page. A known
  official `v2.8.6` package URL is kept as fallback.
- AppX installation failures now try to capture `Get-AppPackageLog` output into
  the Sandbox logs.
- If local package, `winget`, and GitHub download all fail, the with-WT Sandbox
  test fails clearly instead of pretending WT discovery was verified.

## 2026-05-21 - Per-Turn Experiment Logging Rule

Request:

- Add a hard rule to `AGENT.md`: every future assistant turn should silently
  write the trial/error process into `EXPERIMENTS.md`.

Action:

- Added the rule under `Documentation Discipline`.
- Removed non-ASCII confirmation-button text from the Sandbox notes so the
  agent-facing docs stay ASCII-friendly.
- This turn had no code-path experiment and no failed attempt. The durable
  record is the decision to make `EXPERIMENTS.md` a per-turn work log.

Result:

- Future turns must update `EXPERIMENTS.md` before the final response, even
  when the only record is "no failed attempt".

## 2026-05-21 - Remove Local History Scratch File

Request:

- Delete the large untracked `history.md` file and commit a cleanup.

Action:

- Removed `history.md` from the working tree.
- Added `history.md` to `.gitignore` so future local transcript dumps do not
  keep appearing as untracked project files.
- This turn had no failed code-path experiment. The only trial detail was
  confirming that `history.md` was untracked, so its deletion alone would not
  be represented in Git history.

Result:

- The cleanup is represented by the `.gitignore` and experiment-log changes.

## 2026-05-21 - Sandbox Close Method Correction

Request:

- Reconsider the attempted `Alt+F4` close implementation before running more
  Sandbox tests.

Observation:

- A host-side Sandbox run was started, then interrupted before it reached the
  close path.
- Process check afterward showed no `WindowsSandboxRemoteSession`,
  `WindowsSandboxServer`, `vmmemWindowsSandbox`, or `vmwp` residue. Only the
  unrelated `vmmemCmZygote` process was present.
- The `Alt+F4` plan is risky because keystrokes can be redirected into the
  Sandbox guest session instead of closing the host window.

Action:

- Rejected `SendKeys('%{F4}')` before using it as the close path.
- Switched the host harness back to `CloseMainWindow()` on the visible
  `WindowsSandboxRemoteSession` process.
- Kept the non-kill policy: after the close request, the harness only confirms
  a close dialog owned by the same Sandbox remote-session process and then
  waits for Sandbox processes to exit naturally.

Result:

- The leaf harness no longer has a `Stop-Process`, `taskkill`, or `Alt+F4`
  Sandbox shutdown path.

## 2026-05-22 - PLAN.md Open Item Review

Request:

- Read `PLAN.md` and print the remaining unfinished work.

Action:

- Read the full plan and separated items into unfinished work, verification
  gaps, future-version ideas, and stale-looking plan entries that appear to be
  completed later in the same file.
- This turn did not run Sandbox or modify product code. No failed code-path
  experiment occurred.

Result:

- The printed summary treats `PLAN.md` as the source of truth while calling out
  entries that likely need cleanup because implementation/result sections now
  say they are done.

## 2026-05-22 - Sandbox Minimized Close Dialog

Observation:

- During the no-WT Sandbox regression, the runner failed in a newly added
  runtime-mount assertion after install succeeded.
- The host harness sent a normal close request and reported that it confirmed
  the Windows Sandbox close dialog.
- Sandbox did not exit within the wait window. The remaining processes were
  `WindowsSandboxRemoteSession`, `WindowsSandboxServer`, `vmmemWindowsSandbox`,
  and `vmwp`.
- A likely cause is that the Sandbox window or confirmation dialog can be
  minimized/hidden. In that state, confirmation automation may not interact with
  the intended visible dialog unless the window is restored first.

Action:

- Updated the Sandbox shutdown policy and harness to restore Sandbox
  top-level windows before sending `CloseMainWindow()`.
- Updated confirmation handling to restore the Sandbox-owned close dialog before
  invoking the confirmation button.
- Kept the no-kill rule. Residual Sandbox backend processes are not terminated
  with `Stop-Process`, `taskkill`, or VM backend process manipulation.

Result:

- The next Sandbox close attempt should first restore minimized/hidden Sandbox
  UI, then confirm the close dialog.

## 2026-05-22 - Sandbox Regression Assertion Expansion

Goal:

- Complete part of the `PLAN.md` test matrix by adding Sandbox assertions for
  CA bundles, HTTPS behavior, pacman Git, runtime mounts, shim ACLs, and
  machine-root user-state leakage.

Implemented:

- Added checks for UCRT/CLANGARM64 `ca-bundle.crt` existence and non-empty
  length after pacman Git is installed, after modify, and after repair.
- Added a UCRT/CLANGARM64 `curl` HTTPS probe after install.
- Added a pacman Git HTTPS probe with `git ls-remote` whenever the extra Git
  fixture is expected to be present.
- Added a runtime mount assertion for `/tmp`, `/var/tmp`, `/dev/shm`, and
  `/dev/mqueue`.
- Added a check that `C:\Program Files\MSYS2\home` does not contain per-user
  home directories.
- Added an ACL check for `C:\ProgramData\WindowsZshInstaller\bin` when the
  optional `zsh.cmd` shim is enabled.

Trial notes:

- First host launch attempt did not start Sandbox because a manual
  `Start-Process -ArgumentList` call failed to quote the script path containing
  `MSYS2 Installer`.
- Second host launch attempt also did not start Sandbox because log cleanup
  tried to delete the currently redirected `host-run-*.err.log` file.
- Fixed host log cleanup so it preserves `host-run-*.out.log` and
  `host-run-*.err.log`.
- Third launch reached Sandbox and installed successfully, but the new runtime
  mount assertion used a malformed bash one-liner. It failed with a shell
  syntax error before the rest of the matrix could run.
- Fixed the runtime mount assertion to capture `mount` output and validate it
  from PowerShell instead of embedding a fragile shell loop.

Sandbox shutdown state:

- The host harness sent the normal `CloseMainWindow()` request and reported
  confirmation of the Sandbox close dialog.
- The Sandbox did not exit after the wait period.
- A later UI Automation probe found no top-level window for the remaining
  `WindowsSandboxRemoteSession`, and the process reported `MainWindowHandle=0`.
- No `Stop-Process`, `taskkill`, `vmwp`, or `vmmemWindowsSandbox` kill path was
  used. Further Sandbox runs are blocked until Windows naturally clears that
  instance or the user closes it from the UI/session.

## 2026-05-22 - Visible Sandbox Close Dialog Missed By Harness

Observation:

- The user showed that the Windows Sandbox discard-confirmation dialog was still
  visible on the desktop even though the harness had logged that it confirmed
  the close dialog and a later process/UIA check had reported no top-level
  Sandbox window.
- The previous diagnosis was incomplete: `MainWindowHandle=0` and a
  process-id-only UI Automation query were not sufficient proof that no
  closeable Sandbox UI remained.

Action:

- A one-off UI Automation probe was scoped to the visible `Windows Sandbox`
  dialog and invoked the confirmation button. This closed the visible dialog
  without using `Stop-Process`, `taskkill`, `vmwp`, `vmmemWindowsSandbox`, or a
  VM backend kill path.
- The one-off probe accidentally used PowerShell's read-only `$PID` automatic
  variable name in one place, which produced non-fatal errors. Future probes and
  harness code must use names like `$targetProcessId` instead.
- Updated the Sandbox close harness so confirmation lookup falls back to a
  top-level window titled `Windows Sandbox`, restores it, and then invokes the
  localized confirmation button after title/content checks. The matcher now
  also requires a cancel/no button so it does not mistake the main Sandbox
  window's title-bar close button for the confirmation dialog.
- The first syntax-check command used `[ref]$errors` before defining `$errors`,
  which produced a non-fatal PowerShell error. The check was rerun with
  initialized `$tokens` and `$parseErrors` variables and passed.

Result:

- A follow-up process check showed no `WindowsSandboxRemoteSession`,
  `WindowsSandboxServer`, `vmmemWindowsSandbox`, or `vmwp` processes remaining;
  only the unrelated `vmmemCmZygote` process was present.

## 2026-05-22 - Open Work And WT Test Status Review

Request:

- Summarize what remains unfinished and whether the Windows Terminal and
  no-Windows-Terminal Sandbox paths are blocked.

Observation:

- `PLAN.md` lists most 0.1.x product behavior as implemented, including the
  optional Windows Terminal fragment, optional `zsh.cmd`, non-destructive
  `repair`, destructive `restore`, runtime `usertemp` mounts, and ProgramData
  logging.
- The latest stored no-WT Sandbox result is still failed, but the failure is the
  already-fixed runtime-mount shell-loop quoting bug. The expanded no-WT matrix
  has not been rerun to completion after that fix and after the hardened close
  confirmation handling.
- The with-WT path is implemented in the harness, but not proven green. The
  local `outside\` cache currently contains the Git for Windows installer, not
  Windows Terminal AppX/MSIX packages, so with-WT testing will need either local
  WT packages or a network/winget/GitHub fallback inside Sandbox.

Result:

- No new Sandbox run was started in this status-review turn.
- The remaining risk is verification debt, especially a clean no-WT full matrix
  run and a with-WT run that proves the fragment is actually loaded by Windows
  Terminal.

## 2026-05-22 - No-WT Sandbox Runtime Mount Assertion False Negative

Goal:

- Rerun the no-Windows-Terminal Sandbox matrix after the runtime-mount shell
  loop and Sandbox-close fixes.

Observation:

- The Sandbox run reached install and closed cleanly through the normal Sandbox
  close dialog.
- The matrix failed in `Assert-RuntimeMounts` with "Missing usertemp mount for
  /tmp".
- `runtime-mounts.log` showed that all four paths were actually mounted through
  `usertemp`:
  `/tmp`, `/var/tmp`, `/dev/shm`, and `/dev/mqueue`.

Cause:

- The assertion expected the filesystem type itself to be `usertemp`, but MSYS2
  reports these mounts as `type ntfs (...,usertemp)`.

Action:

- Updated the mount assertion to match `usertemp` inside the mount options
  instead of expecting `type usertemp`.

## 2026-05-22 - Pacman Git CA Failure From Real Program Files Launch Path

Goal:

- Continue the no-Windows-Terminal Sandbox matrix after fixing the runtime mount
  assertion.

Observation:

- The runtime mount assertion passed.
- The Sandbox then installed `mingw-w64-ucrt-x86_64-git` as the extra pacman
  fixture.
- During `mingw-w64-ucrt-x86_64-ca-certificates` installation, `p11-kit`
  printed repeated errors like:
  `Files/MSYS2/ucrt64/bin/trust.exe is not a valid command`.
- A follow-up UCRT Git HTTPS probe failed with:
  `error adding trust anchors from file: C:/Program Files/MSYS2/ucrt64/etc/ssl/certs/ca-bundle.crt`.

Cause:

- The Sandbox test was installing pacman packages by launching
  `C:\Program Files\MSYS2\usr\bin\bash.exe` directly, and then probing Git by
  launching `C:\Program Files\MSYS2\ucrt64\bin\git.exe` directly. That is not
  the product's user-facing launch path, which goes through
  `C:\opt\<arch>\MSYS2\msys2_shell.cmd`.

Action:

- Updated the Sandbox test helper so pacman fixture installation and Git HTTPS
  probes go through the same opt-based MSYS2 launcher as the installed shortcut
  and optional `zsh.cmd`.

Follow-up:

- Rerunning through the opt-based launcher did not fix the UCRT Git HTTPS
  failure. `p11-kit` still failed while installing
  `mingw-w64-ucrt-x86_64-ca-certificates`, and UCRT Git still attempted to read
  `C:/Program Files/MSYS2/ucrt64/etc/ssl/certs/ca-bundle.crt`.
- The user pointed out that Git for Windows shows the same class of hidden
  problem: it normally works because it ships a correctly sized prebuilt
  `ca-bundle.crt`, but a later `p11-kit` refresh path that calls `trust.exe` can
  still collapse under `Program Files`.

Decision:

- Do not treat UCRT/MINGW `p11-kit extract` as a supported 0.1.x runtime path.
- Keep the package-preservation fixture on the MSYS `git` package instead of the
  UCRT/MINGW Git package. The installer is a zsh prompt installer, not a repair
  layer for native-toolchain CA bundle generation.

## 2026-05-22 - Shim ACL Assertion False Positive

Goal:

- Rerun the no-Windows-Terminal Sandbox matrix with the MSYS `git` fixture.

Observation:

- The matrix advanced past MSYS Git installation and HTTPS checks.
- It failed while checking the optional `zsh.cmd` shim directory ACL:
  `BUILTIN\Users: ReadAndExecute, Synchronize` was reported as write-like.

Cause:

- The ACL assertion included composite rights such as `Modify` and
  `FullControl` in a bitmask. Those composites overlap with ordinary read
  rights, so a normal read/execute ACE was falsely treated as write access.

Action:

- Reduced the dangerous-rights mask to direct write/delete/permission-changing
  bits only: `WriteData`, `AppendData`, write attributes, delete, change
  permissions, and take ownership.

Follow-up:

- The next Sandbox run failed with a real product ACL issue:
  `BUILTIN\Users: Write` on `C:\ProgramData\WindowsZshInstaller\bin`.
- This means the optional `zsh.cmd` shim directory could be modified by normal
  users if it inherited a permissive ProgramData ACL.

Action:

- Added installer ACL hardening for `C:\ProgramData\WindowsZshInstaller` and
  `C:\ProgramData\WindowsZshInstaller\bin`: SYSTEM and Administrators get full
  control, while BUILTIN\Users gets read/execute only.

## 2026-05-22 - No-WT And With-WT Sandbox Matrices Passed

Goal:

- Continue the pending Sandbox matrix, including the path where Windows
  Terminal is not present by default and the path where Windows Terminal must be
  prepared inside Sandbox.

No-WT result:

- `sandbox\Start-SandboxTest.ps1 -CloseOnResult` passed.
- The matrix covered install, modify, repair, restore, MSYS curl HTTPS, MSYS
  git HTTPS after pacman install, optional `zsh.cmd`, optional Windows Terminal
  fragment state, runtime mounts, CA bundle presence, and shim ACL hardening.
- Sandbox closed cleanly through the UI close-confirmation path.

With-WT result:

- `sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal -CloseOnResult` passed.
- Sandbox did not have Windows Terminal, Store login, or winget available.
- The test helper first looked for an existing `wt.exe` / AppX install, then
  local packages under `outside`, then winget, and finally used the GitHub MSIX
  fallback path.
- The successful fallback downloaded and installed
  `Microsoft.UI.Xaml.2.8.x64.appx` and the Windows Terminal
  `Microsoft.WindowsTerminal_1.24.11321.0_8wekyb3d8bbwe.msixbundle`.
- After install, `wt.exe` was available through the user's WindowsApps alias,
  and the installer-managed Windows Terminal fragment state was exercised
  through modify, repair, remove, and restore.
- Sandbox closed cleanly through the UI close-confirmation path.

Caveat:

- This verifies installing Windows Terminal into Sandbox and verifying the
  installer-owned fragment/state files. It does not yet visually launch Windows
  Terminal and assert that the `Zsh Prompt` profile appears in the dropdown and
  opens interactively.

## 2026-05-22 - PLAN Completion Review

Goal:

- Answer which `PLAN.md` items are already complete without relying on memory.

Observation:

- `PLAN.md` already had completed implementation notes under `Done`,
  `Sandbox result`, and `Implementation result`.
- The latest no-WT and with-WT Sandbox pass results were present in
  `EXPERIMENTS.md` but were not yet summarized in the `Done` list.

Action:

- Updated `PLAN.md` so the newly completed no-WT matrix, with-WT matrix, and
  shim ACL hardening are reflected in the completed-work summary.
- No failed command or runtime experiment occurred in this review pass.

## 2026-05-22 - Optional Common Tools Product Boundary

Goal:

- Evaluate whether install/modify should offer optional common Unix tools such
  as Git, curl, wget, OpenSSH, ssh-keygen, and OpenSSL.

Observation:

- The base product goal is still a clean zsh prompt, not a general Windows
  package manager.
- Real user workflows such as Oh My Zsh benefit from `git`, and network
  bootstrap commands often expect `curl`, `wget`, `ssh`, and `ssh-keygen`.
- Windows may already provide `curl.exe` and OpenSSH through System32, and the
  launcher uses `-use-full-path`, but that does not guarantee consistent MSYS
  semantics inside zsh.
- Installing UCRT/MINGW native Git exposed the `p11-kit` / `trust.exe` path
  issue under `Program Files`; the safer 0.1.x fixture is MSYS `git`.

Decision direction:

- Do not install common tools by default.
- Consider a future optional "Common Unix tools" component set for install and
  modify, using pacman packages explicitly selected by the user.
- Keep each tool or tool group independently selectable, and record selected
  optional features in install state so `repair` preserves choices while
  `modify` changes them.
- Avoid exposing all tool binaries globally through PATH by default. If Windows
  command access is needed, use explicit shims as separate advanced options.

## 2026-05-22 - MSI Feature Tree For Optional Tools

Goal:

- Evaluate the user's point that MSI already has a tree-style feature selector
  suitable for optional common tools.

Observation:

- MSI feature trees are a good UI match for optional tool groups.
- The UI is not the hard part. The hard part is mapping each MSI feature to
  deterministic installer state, pacman package operations, repair behavior,
  modify behavior, and uninstall/restore behavior.

Decision direction:

- Model optional common tools as MSI features and script-level feature flags.
- Keep the feature tree declarative: selecting a feature records intent and
  invokes pacman for the corresponding package set.
- `repair` must reinstall/fix already-selected features only.
- `modify` is the only operation that changes feature selection.
- Feature selection must not imply global PATH exposure unless a separate shim
  or PATH feature is selected.

## 2026-05-22 - Common Unix Tools Script Feature Implementation

Goal:

- Start implementing the MSI feature-tree backend at the script layer.

Action:

- Added `-AddCommonTool` and `-RemoveCommonTool` parameters.
- Added `all` expansion for the current Common Unix Tools set.
- Added install-state persistence under `optionalFeatures.commonTools`.
- Made `install` and `restore` accept add selections but reject remove
  selections.
- Made `modify` add/remove selected Common Unix Tools.
- Made `repair` preserve existing Common Unix Tools selections and reinstall
  missing selected packages.

Trial notes:

- First local status probe failed because `-AddCommonTool git,wget` arrived as
  a single `git,wget` string when called as a native process. Removed
  `ValidateSet` and added explicit comma parsing.
- First Sandbox run failed in `repair` because no selected common tools returned
  `$null`, and `StrictMode` rejected `.Count`. Wrapped common-tool result values
  in arrays.
- Second Sandbox run reached common-tool removal but the bash one-liner used
  nested `$pkg` variables and quoting that did not survive the PowerShell to
  `bash -lc` boundary. Replaced it with one simple package removal command per
  package.
- Third Sandbox run showed `wget` is owned by the MSYS2 `base` package set:
  removing it breaks dependency `wget` required by `base`. Decision: do not
  expose `wget` as a removable 0.1.x optional leaf.
- Fourth Sandbox run showed `ssh -V` prints to stderr, which the runner surfaced
  as an error message. Changed the zsh probe to `ssh -V 2>&1`.
- Fifth Sandbox run showed `openssh` cannot be removed after Git is installed
  because MSYS Git depends on OpenSSH. Decision: test OpenSSH add/repair/remove
  before installing the manual Git fixture, and model this as a future MSI
  feature dependency.

Result:

- No-Windows-Terminal Sandbox matrix passed with OpenSSH add/repair/remove,
  manual MSYS Git package preservation across repair, and restore cleanup.
- With-Windows-Terminal Sandbox matrix also passed with the same Common Unix
  Tools flow.

## 2026-05-22 - Commit Current Optional Tools Work

Goal:

- Commit the completed Common Unix Tools feature-tree backend, documentation,
  and Sandbox regression updates.

Observation:

- The working tree contains source and documentation edits only:
  installer script, Sandbox runner, README files, PLAN, and EXPERIMENTS.
- Generated `out`, Sandbox logs, and payload copies remain ignored or
  untracked outside the commit set.

Action:

- Prepare a single commit for the 0.1.9 optional tools work and the immediately
  related Sandbox regression hardening.

## 2026-05-22 - MSI Builder Implementation

Goal:

- Generate a first MSI package that drives the existing PowerShell installer
  backend instead of duplicating install logic.

Toolchain probe:

- No local `wix.exe`, `candle.exe`, `light.exe`, or WiX install was found.
- `dotnet.exe` exists, but no .NET SDK is installed, so a WiX SDK-style build
  is not available.
- Windows Installer COM can open MSI databases, which is enough for static MSI
  table inspection after build.

Trial notes:

- First build attempt tried to download official WiX 3.11.2 binaries and failed
  under the default restricted network context.
- Retrying with approved network access downloaded WiX into ignored
  `outside\tools\wix-3.11.2`.
- First `light.exe` link failed with duplicate `Property:ALLUSERS`. The WXS
  explicitly declared `ALLUSERS`, but `InstallScope="perMachine"` already emits
  it. Removed the explicit property.
- Second `light.exe` link failed during ICE validation because the local
  Windows Installer ICE actions could not access Windows Installer service.
  Added default `light.exe -sval` and a `-RunIceValidation` switch for stricter
  release machines.
- While reviewing the MSI sequence, noticed that MajorUpgrade uninstalls the old
  product with `REMOVE=ALL`. Running `clean` there would delete the MSYS2 root
  during an upgrade. Changed the clean condition to exclude
  `UPGRADINGPRODUCTCODE`, and mapped detected upgrades to the repair path.
- A static Windows Installer COM inspection briefly left the MSI file locked by
  a no-window `msiexec` COM server process. Waiting for the COM server to exit
  released the handle; later static checks explicitly release COM objects.

Result:

- `packaging\Build-Msi.ps1` generated
  `out\WindowsZshInstaller-0.1.9.msi`.
- Static MSI inspection confirmed product name/version, optional features, and
  scheduled `WZI_*` custom actions for install, repair, modify, restore, and
  clean.
- The MSI is currently unsigned.

## 2026-05-22 - Windows Terminal Visual Profile Test

Goal:

- Close the remaining Windows Terminal Sandbox debt: prove that the optional
  profile fragment is visible in the WT dropdown, launches interactively, and
  disappears from WT after the installer removes the fragment.

Trial notes:

- First UI assertion only launched `wt.exe -p Zsh Prompt` through
  `Start-Process -ArgumentList @('-p', 'Zsh Prompt')`. In Windows PowerShell
  that can lose the quoting around the profile name. Sandbox opened WT, but UIA
  saw only the `Default` profile twice, so the test failed.
- Retried with a warm-up launch, but the failure stayed the same. This ruled
  out the first-run Windows Terminal info bar as the main problem.
- Changed the runner to test two separate behaviors:
  open WT normally, use the WT new-tab dropdown shortcut, and scan UIA names
  for `Zsh Prompt`; then launch the profile with an explicitly quoted
  argument string: `-p "Zsh Prompt"`.
- Also changed the removal check to open the WT dropdown after
  `modify -RemoveWindowsTerminalProfile`, instead of only scanning the default
  window surface.

Result:

- With-Windows-Terminal Sandbox passed.
- The dropdown log contained `Zsh Prompt` after
  `modify -AddWindowsTerminalProfile`.
- Launching `wt.exe -p "Zsh Prompt"` exposed `Zsh Prompt` in the WT UI.
- After `modify -RemoveWindowsTerminalProfile`, the dropdown log no longer
  contained `Zsh Prompt`.
- Sandbox cleanup used the normal window close path and confirmed the Windows
  Sandbox close dialog; no Sandbox process kill was used.
