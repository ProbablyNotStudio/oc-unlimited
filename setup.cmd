@echo off
setlocal EnableExtensions
cd /d "%~dp0"
title oc-unlimited setup
set "SETUP=%~dp0setup.ps1"

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting Administrator elevation...
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File','%SETUP%')"
  exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -NoExit -File "%SETUP%" %*
exit /b %errorlevel%
