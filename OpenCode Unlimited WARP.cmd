@echo off
setlocal
rem Bring the model router up first so :8083 answers before the panel opens.
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0oc2api.ps1" router on >nul 2>&1
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0oc-unlimited-warp.ps1"
exit /b %errorlevel%
