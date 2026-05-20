@echo off
setlocal
chcp 65001 >nul
set "LANG=C.UTF-8"
set "LC_ALL=C.UTF-8"
set "SCRIPT_DIR=%~dp0"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%WindowsZshInstaller.ps1" restore -PauseOnExit
exit /b %ERRORLEVEL%
