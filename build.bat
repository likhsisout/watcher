@echo off
REM ============================================================
REM Watcher - APK Builder Root Forwarder
REM Delegates execution to scripts\build.bat
REM ============================================================
call "%~dp0scripts\build.bat" %*
exit /b %ERRORLEVEL%