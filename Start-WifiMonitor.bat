@echo off
title WiFi Monitor
cd /d "%~dp0"
rem Removes the "downloaded from the internet" mark so PowerShell runs the script, then starts it.
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -Path '%~dp0' | Unblock-File" >nul 2>&1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0WifiMonitor.ps1" %*
if errorlevel 1 (
  echo.
  echo WiFi Monitor stopped with an error. See the message above.
  pause
)
