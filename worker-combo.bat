@echo off
setlocal EnableExtensions
chcp 65001 >nul
title DSH AI Cluster - Combo (LLM + Image) One-Click Deploy

rem Auto elevate to Administrator.
fltmc >nul 2>&1
if errorlevel 1 (
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)

set "ROOT=%~dp0"
set "PS1=%ROOT%scripts\worker-combo.ps1"
if not exist "%PS1%" ( echo [ERROR] Missing "%PS1%" & pause & exit /b 1 )

if "%~1"=="" (
  powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
) else (
  powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
)
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" ( echo [FAILED] exit code %RC% & pause )
if "%~1"=="" pause
exit /b %RC%