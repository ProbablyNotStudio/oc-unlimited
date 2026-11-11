@echo off
title OpenCode Unlimited - back to public IP
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\oc-egress.ps1" -Mode off %*
echo.
pause
