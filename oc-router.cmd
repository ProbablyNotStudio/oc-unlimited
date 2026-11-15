@echo off
setlocal
rem Free-model router: point clients at http://127.0.0.1:8083/v1
rem   oc-router.cmd            status
rem   oc-router.cmd start      start detached
rem   oc-router.cmd probe      one-shot health table (spends a little quota)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\model-router.ps1" %*
