@echo off
setlocal
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0oc2api.ps1" %*
