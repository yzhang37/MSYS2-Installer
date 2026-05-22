# Agent Notes

This repository builds a small Windows installer wrapper for a machine-wide
MSYS2 + zsh prompt. Keep the product narrow.

## Core Constraints

- MSYS2 program files belong under `C:\Program Files\MSYS2`.
- `C:\opt` is only a compatibility facade:
  `C:\opt\x86_64 -> Program Files` and `C:\opt\i386 -> Program Files (x86)`.
- Do not move the real application root out of `Program Files` to work around
  Unix path assumptions.
- Separate mutable runtime state from immutable program files. `$HOME`, `/tmp`,
  `/var/tmp`, `/dev/shm`, and `/dev/mqueue` must be user-writable without
  granting ordinary users write access to application payload directories.
- Do not add full MSYS2 directories to the machine PATH.
- The only current product-owned command shim is optional `zsh.cmd`.
- Do not install Git, Node, Python, build tools, or other package-manager
  payloads by default.

## Action Semantics

- `install`: initial machine-wide setup.
- `clean`: remove installer-owned machine state.
- `restore`: clean and reinstall; destructive for pacman-installed packages.
- `repair`: refresh installer-owned integration without deleting packages and
  without changing optional feature selections.
- `modify`: change explicit optional feature selections.
- `status`: inspect current state.
- `user-repair`: run current-user migration only. It must not require admin and
  must not modify machine-level optional feature selections.

Do not map MSI Repair to `restore`.

## Windows Terminal Policy

Windows Terminal support is optional. The installer must still work on machines
without Windows Terminal.

Implemented integration:

- machine-wide profile fragment:
  `C:\ProgramData\Microsoft\Windows Terminal\Fragments\WindowsZshInstaller\zsh-prompt.json`
- command line:
  `C:\opt\x86_64\MSYS2\msys2_shell.cmd -defterm -here -no-start -use-full-path -ucrt64 -shell zsh`
- stable GUID generated with Windows Terminal's documented UUIDv5 fragment
  namespace rule, using app name `WindowsZshInstaller` and profile name
  `Zsh Prompt`

Avoid rewriting user `settings.json` as the primary installation method.
`user-repair` may repair a clearly recognized old `Zsh Prompt` profile, but it
must skip unrelated profiles and must tolerate missing Windows Terminal.

MSI should expose Windows Terminal support as an optional component, similar to
the optional command shim.

## Windows Sandbox Policy

Default Windows Sandbox images do not include Windows Terminal. Keep no-WT and
with-WT Sandbox tests separate. Use
`sandbox\Start-SandboxTest.ps1 -WithWindowsTerminal` for the with-WT path; it
uses local AppX packages from `outside\` when available, then falls back to
`winget`, then to the official `microsoft/terminal` GitHub release. When
sideloading WT, install `Microsoft.UI.Xaml.2.8.<arch>.appx` before the WT
msixbundle.

When a Windows Sandbox run needs to stop, close the Windows Sandbox window and
confirm the close dialog. Do not use `Stop-Process`, `taskkill`, `vmwp`,
`vmmemWindowsSandbox`, or similar process-kill paths for normal Sandbox cleanup.
Those processes are owned by the virtualization stack and killing them is the
wrong control surface.

Concrete shutdown procedure:

- Locate the visible `WindowsSandboxRemoteSession` window.
- If the Sandbox window or close confirmation dialog is minimized or hidden,
  restore it first and bring it forward. Confirmation automation must not assume
  a minimized dialog is clickable.
- Send the normal host-window close request to that window, currently
  `CloseMainWindow()`. Do not send `Alt+F4`; it can be redirected into the
  guest session.
- Confirm only the Windows Sandbox warning dialog. Scope UI Automation to that
  dialog and verify its title/content before invoking the localized
  confirmation button.
- Do not trust `MainWindowHandle` or a single process-id scoped UI Automation
  query as proof that the close dialog is gone. If the visible dialog is titled
  `Windows Sandbox`, restore it and confirm it even when the owning process
  relationship is not reported the way the harness expected.
- Wait for `WindowsSandboxRemoteSession`, `WindowsSandboxServer`,
  `vmmemWindowsSandbox`, and related `vmwp` processes to exit naturally.
- If the remote session window is gone but backend `vmmem`/`vmwp` processes
  remain, stop automation, record the state, and notify the user. Do not kill
  the virtualization backend.
- Do not relaunch Sandbox merely to regain a close window unless the user
  explicitly approves; that can create or attach to another Sandbox instance.

Host-side polling must also watch Sandbox liveness. If the Sandbox window and
backend processes are gone, stop waiting for result files immediately. Long
blind waits against `sandbox-result.json` are not acceptable.

## Documentation Discipline

Keep trial-and-error notes in `EXPERIMENTS.md`. Failed attempts matter because
many project decisions are about Windows/MSYS2 boundary behavior rather than
pure code structure.

For every assistant turn on this project, silently update `EXPERIMENTS.md`
before the final response with the trial/error record for that turn. If no
experiment failed and no code path was tested, record the action or decision and
state that there was no failed attempt. Do this as background discipline rather
than asking the user whether to write the log.
