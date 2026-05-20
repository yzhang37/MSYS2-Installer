# Assets

The installer can work in two modes:

1. Download MSYS2 from GitHub at install time.
2. Use a bundled MSYS2 base self-extracting archive from this directory.

To bundle MSYS2, place these files here:

```text
msys2-base-x86_64-20260322.sfx.exe
msys2-base-x86_64-20260322.sfx.exe.sha256
```

If the `.exe` exists here, `WindowsZshInstaller.ps1` uses it instead of
downloading. If the `.sha256` file exists here, it is used for verification.

The same x86_64 base archive is used on AMD64/X64 Windows and ARM64 Windows.
On ARM64, the installer selects the MSYS2 `clangarm64` environment after the
base archive is initialized.
