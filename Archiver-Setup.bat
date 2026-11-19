@echo off
rem Opens the PDB Archiver settings window (PdbArchiver-Setup.exe does the same).
rem A console window stays open behind it so that any error is visible instead of vanishing.
cd /d "%~dp0"
if not exist "%~dp0Archiver-Setup.ps1" (
  echo Archiver-Setup.ps1 was not found next to this file:
  echo %~dp0
  echo.
  echo Extract the WHOLE zip first ^(right-click the zip, Extract All^), then start this again from the extracted folder.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Archiver-Setup.ps1"
if errorlevel 1 (
  echo.
  echo The settings window stopped with an error. The text above says why.
  pause
)
