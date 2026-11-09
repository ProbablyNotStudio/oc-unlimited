@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0opencode-unlimited-lite.ps1"
exit /b %errorlevel%
