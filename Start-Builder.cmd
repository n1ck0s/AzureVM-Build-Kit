@echo off
where pwsh.exe >nul 2>nul
if errorlevel 1 (
  echo PowerShell 7.2 or later is required. Install it, then run this launcher again.
  pause
  exit /b 1
)
pwsh.exe -NoProfile -STA -File "%~dp0Start-AzureServerBuilder.ps1" %*
if errorlevel 1 pause
