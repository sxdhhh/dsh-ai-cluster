@echo off
setlocal EnableExtensions
chcp 65001 >nul
title DSH AI Cluster - One Click Deploy

rem Auto elevate to Administrator. No arguments opens the interactive menu.
fltmc >nul 2>&1
if errorlevel 1 (
  echo Requesting Administrator privileges...
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)

set "ROOT=%~dp0"
set "PS1=%ROOT%scripts\cluster.ps1"
if not exist "%PS1%" (
  echo [ERROR] Missing "%PS1%"
  pause
  exit /b 1
)

if "%~1"=="" (
  powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%" -Action menu
) else (
  powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
)
set "RC=%ERRORLEVEL%"
if "%~1"=="" pause
exit /b %RC%
