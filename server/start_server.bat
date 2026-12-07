@echo off
cd /d "%~dp0"
if "%PROCTOR_PORT%"=="" set "PROCTOR_PORT=8000"
if "%PROCTOR_ADMIN_TOKEN%"=="" set "PROCTOR_ADMIN_TOKEN=admin-dev"
echo Starting Trainocate Proctoring Server on port %PROCTOR_PORT% ...
echo Dashboard: http://localhost:%PROCTOR_PORT%/dashboard
".venv\Scripts\python.exe" main.py
