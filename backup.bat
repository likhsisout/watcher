@echo off
REM ============================================================
REM Watcher - Backup Root Forwarder
REM Delegates execution to scripts\backup.bat
REM ============================================================
call "%~dp0scripts\backup.bat" %*
exit /b %ERRORLEVEL%
