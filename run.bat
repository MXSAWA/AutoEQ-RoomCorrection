@echo off
setlocal DisableDelayedExpansion
cd /d "%~dp0" || goto :failed
if not exist "app.py" goto :failed
if not exist "requirements.txt" goto :failed

set "AUTOEQ_PYTHON_HOME=work\py312"
if exist "%AUTOEQ_PYTHON_HOME%\python.exe" if exist "%AUTOEQ_PYTHON_HOME%\pythonw.exe" goto :launch

set "AUTOEQ_RUNTIME_VERSION=3.13.17"
set "AUTOEQ_RUNTIME_SHA256=DCE409744B088F94C6E37BA41F8100C384C27E029E843237364C602D30D475E5"
set "AUTOEQ_PYTHON_HOME=.runtime\python-%AUTOEQ_RUNTIME_VERSION%\tools"
if exist "%AUTOEQ_PYTHON_HOME%\autoeq-python-installed.txt" if exist "%AUTOEQ_PYTHON_HOME%\python.exe" if exist "%AUTOEQ_PYTHON_HOME%\pythonw.exe" (
    fc /b requirements.txt "%AUTOEQ_PYTHON_HOME%\autoeq-requirements.txt" >nul 2>&1
    if not errorlevel 1 goto :launch
)

call :prepare
if errorlevel 1 goto :failed

:launch
if not "%~1"=="" (
    "%AUTOEQ_PYTHON_HOME%\python.exe" -E -s app.py %*
    exit /b
)
start "" "%AUTOEQ_PYTHON_HOME%\pythonw.exe" -E -s app.py
if errorlevel 1 goto :failed
exit /b 0

:prepare
setlocal
rem Use the Windows PowerShell modules even when launched from PowerShell 7.
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -Command ^
  "$ErrorActionPreference = 'Stop';" ^
  "$homePath = [IO.Path]::GetFullPath($env:AUTOEQ_PYTHON_HOME);" ^
  "$sha = [Security.Cryptography.SHA256]::Create();" ^
  "$key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($homePath.ToUpperInvariant()))).Replace('-', '');" ^
  "$mutex = [Threading.Mutex]::new($false, 'AutoEQ.Setup.' + $key);" ^
  "$locked = $false;" ^
  "try {" ^
  "    try { $locked = $mutex.WaitOne([TimeSpan]::FromMinutes(10)) } catch [Threading.AbandonedMutexException] { $locked = $true }" ^
  "    if (!$locked) { throw 'Another AutoEQ setup is still running.' }" ^
  "    $python = Join-Path $homePath 'python.exe';" ^
  "    $pythonw = Join-Path $homePath 'pythonw.exe';" ^
  "    $runtimeStamp = Join-Path $homePath 'autoeq-python-installed.txt';" ^
  "    $stamp = Join-Path $homePath 'autoeq-requirements.txt';" ^
  "    $needsPython = !(Test-Path -LiteralPath $runtimeStamp) -or !(Test-Path -LiteralPath $python) -or !(Test-Path -LiteralPath $pythonw);" ^
  "    if ($needsPython) {" ^
  "        $version = $env:AUTOEQ_RUNTIME_VERSION;" ^
  "        $archive = '.runtime\python-' + $version + '.zip';" ^
  "        $url = 'https://api.nuget.org/v3-flatcontainer/python/' + $version + '/python.' + $version + '.nupkg';" ^
  "        Write-Host ('Preparing local Python ' + $version + ' for AutoEQ...');" ^
  "        New-Item -ItemType Directory -Force -Path '.runtime' | Out-Null;" ^
  "        $curl = Join-Path $env:SystemRoot 'System32\curl.exe';" ^
  "        & $curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 --max-time 120 --output $archive $url;" ^
  "        if ($LASTEXITCODE -ne 0) { throw 'Could not download Python from NuGet.' }" ^
  "        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $env:AUTOEQ_RUNTIME_SHA256) { throw 'Python package SHA-256 did not match.' }" ^
  "        Expand-Archive -LiteralPath $archive -DestinationPath (Split-Path $homePath) -Force;" ^
  "        if (!(Test-Path -LiteralPath $python) -or !(Test-Path -LiteralPath $pythonw)) { throw 'Python package did not contain the expected executables.' }" ^
  "        Remove-Item -LiteralPath $archive;" ^
  "        New-Item -ItemType File -Path $runtimeStamp -Force | Out-Null;" ^
  "    }" ^
  "    if ($needsPython -or !(Test-Path -LiteralPath $stamp) -or (Get-FileHash -LiteralPath $stamp).Hash -ne (Get-FileHash -LiteralPath 'requirements.txt').Hash) {" ^
  "        Write-Host 'Installing AutoEQ dependencies into the local runtime...';" ^
  "        & $python -E -s -m pip install --disable-pip-version-check --no-input --no-warn-script-location --only-binary=:all: -r requirements.txt;" ^
  "        if ($LASTEXITCODE -ne 0) { throw 'Could not install AutoEQ dependencies.' }" ^
  "        Copy-Item -LiteralPath 'requirements.txt' -Destination $stamp -Force;" ^
  "    }" ^
  "} finally { if ($locked) { $mutex.ReleaseMutex() }; $mutex.Dispose() }"
endlocal & exit /b %errorlevel%

:failed
echo AutoEQ could not start. Extract the full ZIP to a writable folder and check the internet connection.
if "%~1"=="" pause
exit /b 1
