@echo off
rem Updates the PDB Archiver to the newest version from GitHub (PdbArchiver-Update.exe does the same).
title PDB Archiver - update
cd /d "%~dp0"
if not exist "%~dp0Update-Archiver.ps1" (
  echo Update-Archiver.ps1 was not found next to this file:
  echo %~dp0
  echo.
  echo Extract the WHOLE zip first ^(right-click the zip, Extract All^), then start this again from the extracted folder.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-Archiver.ps1" %*
echo.
pause
