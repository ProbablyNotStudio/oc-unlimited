@echo off
title OpenCode Unlimited - reconnect
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\oc-egress.ps1" -Mode on %*
echo.
pause
