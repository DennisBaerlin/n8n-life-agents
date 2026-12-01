@echo off
rem setup.cmd -- Einstieg auf einem frischen Windows-Entwickler-Rechner, ohne PowerShell: holt PowerShell 7 (pwsh) per winget,
rem   wenn es fehlt oder aelter als die Mindest-Version ist, und startet darin scripts\setup_dev_env.ps1.
rem Aufruf:  setup.cmd            (fehlendes installieren)
rem          setup.cmd -Verify    (Argumente gehen unveraendert an setup_dev_env.ps1)
rem Version und Mindest-Version = pwsh_install und pwsh_min in scripts\lib\devenv.ps1 (doc_lint Check 11 haelt beide gleich).
rem MSI statt MSIX: fester Pfad unter Programme; fragt einmal per UAC, darum ohne --silent.
rem Exit-Code = der von setup_dev_env.ps1; 1, wenn winget oder danach PowerShell 7 fehlt.
setlocal
set "PWSH=%ProgramFiles%\PowerShell\7\pwsh.exe"
set "NEED="
if not exist "%PWSH%" set "NEED=1"
if not defined NEED "%PWSH%" -NoProfile -NonInteractive -Command "exit [int]($PSVersionTable.PSVersion -lt [version]'7.6')" || set "NEED=1"
if not defined NEED goto run
where winget >nul 2>nul || (echo winget fehlt: "App Installer" aus dem Microsoft Store installieren, dann setup.cmd erneut starten. & exit /b 1)
winget install --id Microsoft.PowerShell -e --version 7.6.10.0 --installer-type wix --source winget --accept-source-agreements --accept-package-agreements
if not exist "%PWSH%" (echo PowerShell 7 fehlt nach winget: %PWSH% & exit /b 1)
:run
"%PWSH%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\setup_dev_env.ps1" %*
exit /b %ERRORLEVEL%
