param(
    [string]$Msys2Root = (Join-Path $env:ProgramFiles 'MSYS2'),
    [string]$WorkRoot = (Join-Path (Get-Location) '.wzi-cmd-shim-quote-test')
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$bash = Join-Path $Msys2Root 'usr\bin\bash.exe'
$zsh = Join-Path $Msys2Root 'usr\bin\zsh.exe'
foreach ($path in @($bash, $zsh)) {
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Missing MSYS2 shell for quote testing: $path"
    }
}

$testRoot = Join-Path $WorkRoot 'root with spaces'
$shimDir = Join-Path $testRoot 'shims'
if (Test-Path -LiteralPath $WorkRoot) {
    Remove-Item -LiteralPath $WorkRoot -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $shimDir | Out-Null

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$cmdShimPath = Join-Path $shimDir 'cmd.exe'
$printerPath = Join-Path $testRoot 'print-argv.ps1'
$driverPath = Join-Path $testRoot 'driver.sh'

$cmdShim = @'
#!/bin/sh
# Managed by Windows Zsh Installer.
# MSYS2-only shim for launching the real Windows cmd.exe.

_wzi_to_posix_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -u "$1" 2>/dev/null && return 0
  fi
  printf '%s\n' "$1"
}

_wzi_cmd_exe_path() {
  if [ -n "${COMSPEC:-}" ]; then
    _wzi_to_posix_path "$COMSPEC"
    return 0
  fi

  _wzi_windows_root="${WINDIR:-${SystemRoot:-C:\Windows}}"
  _wzi_to_posix_path "${_wzi_windows_root}\\System32\\cmd.exe"
}

_wzi_reg_exe_path() {
  if command -v reg.exe >/dev/null 2>&1; then
    command -v reg.exe
    return 0
  fi

  _wzi_windows_root="${WINDIR:-${SystemRoot:-C:\Windows}}"
  _wzi_to_posix_path "${_wzi_windows_root}\\System32\\reg.exe"
}

_wzi_read_reg_prompt() {
  _wzi_reg_exe="$(_wzi_reg_exe_path)"
  _wzi_reg_output="$("$_wzi_reg_exe" query "$1" /v PROMPT 2>/dev/null)" || return 1
  printf '%s\n' "$_wzi_reg_output" | tr -d '\r' | sed -n 's/^[[:space:]]*PROMPT[[:space:]][[:space:]]*REG_[^[:space:]][^[:space:]]*[[:space:]][[:space:]]*//p' | tail -n 1
}

_wzi_restore_cmd_prompt() {
  if [ "${WZI_CMD_PROMPT_PASSTHROUGH:-0}" = "1" ]; then
    return 0
  fi

  if [ "${WZI_CMD_PROMPT+x}" = "x" ]; then
    PROMPT=$WZI_CMD_PROMPT
    export PROMPT
    return 0
  fi

  if _wzi_prompt="$(_wzi_read_reg_prompt 'HKCU\Environment')" && [ -n "$_wzi_prompt" ]; then
    PROMPT=$_wzi_prompt
    export PROMPT
    return 0
  fi

  if _wzi_prompt="$(_wzi_read_reg_prompt 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment')" && [ -n "$_wzi_prompt" ]; then
    PROMPT=$_wzi_prompt
    export PROMPT
    return 0
  fi

  unset PROMPT
}

_wzi_cmd() {
  _wzi_cmd_exe="$(_wzi_cmd_exe_path)"
  export MSYS2_ARG_CONV_EXCL="*"
  _wzi_restore_cmd_prompt

  exec "$_wzi_cmd_exe" "$@"
}

_wzi_cmd "$@"
'@

$printer = @'
$ErrorActionPreference = 'Stop'
for ($i = 0; $i -lt $args.Count; $i++) {
    '{0}=<{1}>' -f $i, $args[$i]
}
'@

$driver = @'
#!/bin/sh
set -u

if [ -n "${ZSH_VERSION:-}" ]; then
  emulate -L sh
fi

PATH="/usr/bin:/bin:$PATH"
export PATH

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
shim_dir="$script_dir/shims"
printer_win=$(cygpath -w "$script_dir/print-argv.ps1")
real_cmd_win="${COMSPEC:-C:\\Windows\\System32\\cmd.exe}"
real_cmd=$(cygpath -u "$real_cmd_win" 2>/dev/null || printf '%s\n' "$real_cmd_win")
orig_path=$PATH
case_no=0
failures=0

read_windows_prompt() {
  reg_output="$(MSYS2_ARG_CONV_EXCL="*" reg.exe query "$1" /v PROMPT 2>/dev/null)" || return 1
  printf '%s\n' "$reg_output" | tr -d '\r' | sed -n 's/^[[:space:]]*PROMPT[[:space:]][[:space:]]*REG_[^[:space:]][^[:space:]]*[[:space:]][[:space:]]*//p' | tail -n 1
}

set_expected_windows_prompt() {
  if [ "${WZI_CMD_PROMPT+x}" = "x" ]; then
    PROMPT=$WZI_CMD_PROMPT
    export PROMPT
    return 0
  fi

  if win_prompt="$(read_windows_prompt 'HKCU\Environment')" && [ -n "$win_prompt" ]; then
    PROMPT=$win_prompt
    export PROMPT
    return 0
  fi

  if win_prompt="$(read_windows_prompt 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment')" && [ -n "$win_prompt" ]; then
    PROMPT=$win_prompt
    export PROMPT
    return 0
  fi

  unset PROMPT
}

run_case() {
  name=$1
  shim_name=$2
  shift 2

  case_no=$((case_no + 1))
  direct_file="$script_dir/direct-$case_no.txt"
  shim_file="$script_dir/shim-$case_no.txt"

  MSYS2_ARG_CONV_EXCL="*" "$real_cmd" "$@" >"$direct_file" 2>&1
  direct_status=$?

  PATH="$shim_dir:$orig_path"
  export PATH
  unset MSYS2_ARG_CONV_EXCL
  "$shim_name" "$@" >"$shim_file" 2>&1
  shim_status=$?
  PATH="$orig_path"
  export PATH

  direct_text=$(cat "$direct_file")
  shim_text=$(cat "$shim_file")

  if [ "$direct_status" -ne "$shim_status" ] || [ "$direct_text" != "$shim_text" ]; then
    echo "FAIL $name"
    echo "direct status: $direct_status"
    sed 's/^/direct: /' "$direct_file"
    echo "shim status: $shim_status"
    sed 's/^/shim: /' "$shim_file"
    failures=$((failures + 1))
  else
    echo "PASS $name"
  fi
}

run_prompt_restore_case() {
  name=$1
  shim_name=$2
  case_no=$((case_no + 1))
  direct_file="$script_dir/direct-$case_no.txt"
  shim_file="$script_dir/shim-$case_no.txt"

  PATH="$shim_dir:$orig_path"
  export PATH
  PROMPT='BAD_ZSH_PROMPT_%F{red}'
  export PROMPT
  unset WZI_CMD_PROMPT
  unset WZI_CMD_PROMPT_PASSTHROUGH
  "$shim_name" /d /c 'set PROMPT' >"$shim_file" 2>&1
  shim_status=$?
  PATH="$orig_path"
  export PATH

  PROMPT='BAD_ZSH_PROMPT_%F{red}'
  export PROMPT
  set_expected_windows_prompt
  MSYS2_ARG_CONV_EXCL="*" "$real_cmd" /d /c 'set PROMPT' >"$direct_file" 2>&1
  direct_status=$?

  direct_text=$(cat "$direct_file")
  shim_text=$(cat "$shim_file")

  if [ "$direct_status" -ne "$shim_status" ] || [ "$direct_text" != "$shim_text" ]; then
    echo "FAIL $name"
    echo "direct status: $direct_status"
    sed 's/^/direct: /' "$direct_file"
    echo "shim status: $shim_status"
    sed 's/^/shim: /' "$shim_file"
    failures=$((failures + 1))
  else
    echo "PASS $name"
  fi
}

run_prompt_override_case() {
  name=$1
  shim_name=$2
  case_no=$((case_no + 1))
  direct_file="$script_dir/direct-$case_no.txt"
  shim_file="$script_dir/shim-$case_no.txt"

  PATH="$shim_dir:$orig_path"
  export PATH
  PROMPT='BAD_ZSH_PROMPT_%F{red}'
  WZI_CMD_PROMPT='OVERRIDE $P$G'
  export PROMPT WZI_CMD_PROMPT
  unset WZI_CMD_PROMPT_PASSTHROUGH
  "$shim_name" /d /c 'set PROMPT' >"$shim_file" 2>&1
  shim_status=$?
  PATH="$orig_path"
  export PATH

  PROMPT=$WZI_CMD_PROMPT
  export PROMPT
  MSYS2_ARG_CONV_EXCL="*" "$real_cmd" /d /c 'set PROMPT' >"$direct_file" 2>&1
  direct_status=$?

  unset WZI_CMD_PROMPT

  direct_text=$(cat "$direct_file")
  shim_text=$(cat "$shim_file")

  if [ "$direct_status" -ne "$shim_status" ] || [ "$direct_text" != "$shim_text" ]; then
    echo "FAIL $name"
    echo "direct status: $direct_status"
    sed 's/^/direct: /' "$direct_file"
    echo "shim status: $shim_status"
    sed 's/^/shim: /' "$shim_file"
    failures=$((failures + 1))
  else
    echo "PASS $name"
  fi
}

run_prompt_passthrough_case() {
  name=$1
  shim_name=$2
  case_no=$((case_no + 1))
  direct_file="$script_dir/direct-$case_no.txt"
  shim_file="$script_dir/shim-$case_no.txt"

  PATH="$shim_dir:$orig_path"
  export PATH
  PROMPT='PASSTHROUGH $P$G'
  WZI_CMD_PROMPT_PASSTHROUGH=1
  export PROMPT WZI_CMD_PROMPT_PASSTHROUGH
  unset WZI_CMD_PROMPT
  "$shim_name" /d /c 'set PROMPT' >"$shim_file" 2>&1
  shim_status=$?
  PATH="$orig_path"
  export PATH

  PROMPT='PASSTHROUGH $P$G'
  export PROMPT
  MSYS2_ARG_CONV_EXCL="*" "$real_cmd" /d /c 'set PROMPT' >"$direct_file" 2>&1
  direct_status=$?

  unset WZI_CMD_PROMPT_PASSTHROUGH

  direct_text=$(cat "$direct_file")
  shim_text=$(cat "$shim_file")

  if [ "$direct_status" -ne "$shim_status" ] || [ "$direct_text" != "$shim_text" ]; then
    echo "FAIL $name"
    echo "direct status: $direct_status"
    sed 's/^/direct: /' "$direct_file"
    echo "shim status: $shim_status"
    sed 's/^/shim: /' "$shim_file"
    failures=$((failures + 1))
  else
    echo "PASS $name"
  fi
}

run_case 'cmd basic /c' cmd /d /c 'echo basic-ok'
run_case 'cmd.exe basic /c' cmd.exe /d /c 'echo basic-exe-ok'
run_case 'cmd quoted text' cmd /d /s /c 'echo "quoted text with spaces"'
run_case 'cmd escaped metacharacters' cmd /d /s /c 'echo A^&B ^| C ^(D^)'
run_case 'powershell -File spaced path and args' cmd /d /s /c "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"$printer_win\" \"alpha beta\" plain"
run_case 'powershell -File cmd metachar args' cmd /d /s /c "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"$printer_win\" \"symbols ^& ^| ^( ^)\" \"percent %COMSPEC%\""
run_case 'powershell -File embedded doubled quote' cmd /d /s /c "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"$printer_win\" \"quote \"\" inner\""
run_case 'nested powershell -Command quoting' cmd /d /s /c "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \"Write-Output 'ps command ok'; Write-Output ('dq:' + [char]34 + 'inner' + [char]34)\""
run_prompt_restore_case 'PROMPT restored from Windows persistent environment' cmd
run_prompt_restore_case 'PROMPT restored through cmd.exe name' cmd.exe
run_prompt_override_case 'WZI_CMD_PROMPT override' cmd
run_prompt_passthrough_case 'WZI_CMD_PROMPT_PASSTHROUGH keeps inherited PROMPT' cmd

if [ "$failures" -ne 0 ]; then
  echo "$failures quoting test(s) failed"
  exit 1
fi

echo "all quoting tests passed"
'@

[System.IO.File]::WriteAllText($cmdShimPath, $cmdShim, $utf8NoBom)
[System.IO.File]::WriteAllText($printerPath, $printer, $utf8NoBom)
[System.IO.File]::WriteAllText($driverPath, $driver, $utf8NoBom)

foreach ($shell in @(
        [pscustomobject]@{ Name = 'bash'; Path = $bash; Arguments = @('--noprofile', '--norc', $driverPath) },
        [pscustomobject]@{ Name = 'zsh'; Path = $zsh; Arguments = @('-f', $driverPath) }
    )) {
    Write-Host "== $($shell.Name) =="
    $output = & $shell.Path @($shell.Arguments) 2>&1
    $exitCode = $LASTEXITCODE
    $output | ForEach-Object { Write-Host $_ }
    if ($exitCode -ne 0) {
        throw "$($shell.Name) quote tests failed with exit code $exitCode."
    }
}

Write-Host "Cmd shim quoting tests passed in bash and zsh."
