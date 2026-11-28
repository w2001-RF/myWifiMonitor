@echo off
title WiFi Monitor (LAN)
cd /d "%~dp0"
rem Serves the dashboard to the whole local network as http://myLocalWifiMonitor.it:8787/
rem Needs administrator rights once, to open the firewall and bind all interfaces.
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator access to open the firewall and bind the network...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -Path '%~dp0' | Unblock-File" >nul 2>&1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0WifiMonitor.ps1" -Lan %*
if errorlevel 1 (
  echo.
  echo WiFi Monitor stopped with an error. See the message above.
  pause
)
