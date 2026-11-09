@echo off
setlocal
cd /d "%~dp0"
title oc-unlimited state snapshots
set "PS=powershell -NoProfile -ExecutionPolicy Bypass -File ""%~dp0oc-snapshot.ps1"""
set "SNAPDIR=%LOCALAPPDATA%\oc-unlimited\state-snapshots"

:menu
cls
echo.
echo   oc-unlimited state snapshots
echo   -----------------------------
echo   Storage: %LOCALAPPDATA%\oc-unlimited\state-snapshots
echo   1. Backup current state now
echo   2. List snapshots
echo   3. Verify latest snapshot
echo   4. Compare latest snapshot to live state (diff expected while running)
echo   5. Restore latest snapshot
echo   6. Restore a chosen snapshot
echo   7. Open snapshots folder
echo   Q. Quit
echo.
set "c="
set /p "c=Choose: "
if /i "%c%"=="1" goto backup
if /i "%c%"=="2" goto list
if /i "%c%"=="3" goto verify
if /i "%c%"=="4" goto verifylive
if /i "%c%"=="5" goto restorelatest
if /i "%c%"=="6" goto restorechosen
if /i "%c%"=="7" goto openfolder
if /i "%c%"=="q" goto quit
goto menu

:backup
echo.
echo Creating a new snapshot of the current project state...
echo.
%PS% -Mode backup
echo.
pause
goto menu

:list
echo.
%PS% -Mode list
echo.
pause
goto menu

:verify
echo.
%PS% -Mode verify -Snapshot latest
echo.
pause
goto menu

:verifylive
echo.
%PS% -Mode verify -Snapshot latest -Live
echo.
pause
goto menu

:restorelatest
echo.
echo Restoring the LATEST snapshot over the live project.
echo A safety snapshot of the current files is taken first.
echo External file restored too: %USERPROFILE%\.config\opencode\opencode.jsonc
echo.
echo IMPORTANT: stop the oc-unlimited panel/gateway first, or a running
echo process may overwrite the restored files immediately.
echo.
set "ok="
set /p "ok=Type RESTORE to continue: "
if /i not "%ok%"=="RESTORE" goto menu
echo.
%PS% -Mode restore -Snapshot latest
echo.
pause
goto menu

:restorechosen
echo.
%PS% -Mode list
echo.
set "snap="
set /p "snap=Snapshot name to restore (blank to cancel): "
if "%snap%"=="" goto menu
echo.
echo About to restore snapshot: %snap%
echo A safety snapshot of the current files is taken first.
echo.
echo IMPORTANT: stop the oc-unlimited panel/gateway first, or a running
echo process may overwrite the restored files immediately.
echo.
set "ok="
set /p "ok=Type RESTORE to continue: "
if /i not "%ok%"=="RESTORE" goto menu
echo.
%PS% -Mode restore -Snapshot "%snap%"
echo.
pause
goto menu

:openfolder
if not exist "%SNAPDIR%" mkdir "%SNAPDIR%"
start "" "%SNAPDIR%"
goto menu

:quit
endlocal
exit /b 0
