@echo off
setlocal
if not exist "%~dp0app\ChaCha.exe" (
  echo ChaCha is missing. See docs\MODEL_SETUP.md.
  pause
  exit /b 1
)
start "" "%~dp0app\ChaCha.exe" -bundle "%~dp0."
