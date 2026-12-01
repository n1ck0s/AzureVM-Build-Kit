@echo off
setlocal
set "ASB_HOST=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "ASB_HOST=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
for %%P in (pwsh.exe) do if not "%%~$PATH:P"=="" set "ASB_HOST=%%~$PATH:P"
"%ASB_HOST%" -NoLogo -NoProfile -File "%~dp0Start-BuilderBootstrap.ps1" %*
set "ASB_EXIT=%ERRORLEVEL%"
if not "%ASB_EXIT%"=="0" if "%~1"=="" pause
exit /b %ASB_EXIT%
