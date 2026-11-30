@echo off
cd /d "%~dp0"
setlocal
set "PYTHON=python"
if exist "work\py312\python.exe" set "PYTHON=work\py312\python.exe"
"%PYTHON%" -m PyInstaller --noconfirm AutoEQ.spec
if errorlevel 1 exit /b 1
echo.
echo Build finished: dist\AutoEQ\AutoEQ.exe
