@echo off
setlocal
chcp 65001 >nul
fltmc >nul 2>&1
if errorlevel 1 (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\worker-oneclick.ps1" %*
set RC=%ERRORLEVEL%
echo.
if not "%RC%"=="0" (echo [FAILED] code=%RC%) else (echo [OK] worker deployed)
pause
exit /b %RC%
