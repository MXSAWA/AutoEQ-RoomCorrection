@echo off
cd /d "%~dp0"
if exist "work\py312\pythonw.exe" (
    start "" "work\py312\pythonw.exe" "app.py"
) else (
    python app.py
)
