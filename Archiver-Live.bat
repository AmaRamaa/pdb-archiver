@echo off
rem Live state console (PdbArchiver-Live.exe does the same): is the background program running, what is it doing.
title PDB Archiver - live state
cd /d "%~dp0"
if not exist "%~dp0Archiver-Live.ps1" (
  echo Archiver-Live.ps1 was not found next to this file:
  echo %~dp0
  echo.
  echo Extract the WHOLE zip first ^(right-click the zip, Extract All^), then start this again from the extracted folder.
  pause
  exit /b 1
)
mode con: cols=120 lines=42 >nul 2>&1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Archiver-Live.ps1"
if errorlevel 1 (
  echo.
  echo The live console stopped with an error. The text above says why.
  pause
)
