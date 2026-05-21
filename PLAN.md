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
- clean, restore, repair, modify, and status operations

Windows Zsh Installer does not own:

- per-user zsh files such as `~/.zshrc`, `~/.zsh`, or `~/.zsh_history`
- packages users later install with `pacman`
- Git, Node, Python, build tools, or Unix utilities as first-class Windows apps
- long-running background services

## Done

- Install MSYS2 base archive instead of MSYS2 GUI installer.
- Install MSYS2 under `C:\Program Files\MSYS2`.
- Create hidden/system `C:\opt` compatibility layout.
- Configure `db_home: windows` so MSYS2 home maps to each Windows user profile.
- Install `zsh` with `pacman`.
- Create All Users `Zsh Prompt.lnk`.
- Keep Windows Terminal optional; launcher works through normal console hosting.
- Avoid adding full MSYS2 directories to the machine PATH.
- Add optional `zsh.cmd` shim through `-AddCommandShim`.
- Add `install`, `clean`, `restore`, `repair`, and `status`.
- Add `modify` for explicit optional feature changes.
- Add `Repair.cmd`.
- Define destructive `restore` separately from non-destructive `repair`.
- Define `modify` separately from `repair`; repair must not change optional
  feature selections.
- Verify in Windows Sandbox that `repair` preserves a pacman-installed package
  and `restore` removes it. Git is used only as the test fixture.
- Commit initial 0.1.3 version to Git.

## Current MVP 0.1.x

The 0.1.x line should stay focused on the script-based installer and manual
entry points.

- Keep `Install.cmd`, `Clean.cmd`, `Restore.cmd`, and `Repair.cmd`.
- Keep `restore` as an explicit reset-to-initial-state operation.
- Keep `repair` non-destructive.
- Add an installed-version marker so `status` can distinguish script version
  from installed machine state.
- Re-run manual Sandbox testing after each behavioral change.
- Package release zip under `out/`, with `out/` ignored by Git.
- Commit the 0.1.5 repair/modify work after review.

## MSI 0.2

The MSI should call the same PowerShell logic instead of duplicating behavior.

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
- optional Windows Explorer integration, if implemented
- optional `.sh` file association, if implemented

MSI requirements:

- hide the PowerShell window
- write detailed MSI logs
- consume JSONL progress if using a custom helper or bootstrapper
- never map MSI Repair to `restore`
- never use MSI Repair to change optional feature selections
- preserve user HOME files
- leave `C:\opt` in place on uninstall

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
- HOME resolves to the Windows user profile

Future checks:

- MSI install, repair, uninstall, reset
- non-admin launch triggers UAC when needed
- ARM64 path strategy
- Explorer context menu behavior
- `.sh` association behavior
