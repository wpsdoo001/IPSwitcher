@echo off
setlocal
cd /d "%~dp0"
set "PS=C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
start "" "%PS%" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0IPSwitcher.ps1"
exit /b 0
