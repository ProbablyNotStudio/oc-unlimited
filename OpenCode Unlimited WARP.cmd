@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0oc-unlimited-warp.ps1"
exit /b %errorlevel%
