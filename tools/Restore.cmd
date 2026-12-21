@echo off
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0Patch.ps1" Restore %*
if errorlevel 1 (
  pause
  exit /b 1
)
pause
