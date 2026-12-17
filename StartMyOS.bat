@echo off
cd /d "%~dp0"
echo Starting MyOS in VirtualBox...
"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0run.ps1"
if errorlevel 1 (
  echo.
  echo Failed. Read the message above, or run build.ps1 first.
  pause
)
