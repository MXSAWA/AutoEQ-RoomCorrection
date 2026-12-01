$ErrorActionPreference = 'Stop'
$stage = (Resolve-Path -LiteralPath $PSScriptRoot).Path
if ([IO.Path]::GetFileName($stage) -notmatch '^\.autoeq-update-[a-z0-9_]+$') {
    throw 'Invalid update staging directory.'
}
$plan = Get-Content -Raw -LiteralPath (Join-Path $stage 'plan.json') | ConvertFrom-Json
$root = (Resolve-Path -LiteralPath $plan.root).Path
$exe = Join-Path $root 'AutoEQ.exe'
$marker = 'autoeq-distribution.json'
$items = @('AutoEQ.exe', '_internal', 'licenses', 'THIRD_PARTY_NOTICES.md', $marker)
$rollback = Join-Path $stage 'rollback'
$payload = Join-Path $stage 'payload'
$result = 'failed'
$safeToRestart = $false
$safeToClean = $false
$locked = $false

function Write-UpdateLog([string]$message) {
    Add-Content -LiteralPath $plan.log -Encoding UTF8 -Value "[$([DateTime]::Now.ToString('s'))] $message"
}

function Assert-PlainTree([string]$path) {
    $item = Get-Item -LiteralPath $path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Application files include a junction or symbolic link: $path"
    }
    if ($item.PSIsContainer) {
        foreach ($child in Get-ChildItem -LiteralPath $path -Force) {
            Assert-PlainTree $child.FullName
        }
    }
}

if ($plan.kind -notin @('portable', 'setup') -or $plan.version -notmatch '^\d+\.\d+\.\d+$') {
    throw 'Invalid update plan.'
}
if ($plan.kind -eq 'portable' -and (Split-Path -Parent $stage) -ne $root) {
    throw 'Portable update must be staged below the application folder.'
}
$mutexHash = [Security.Cryptography.SHA256]::Create()
$mutexKey = [BitConverter]::ToString($mutexHash.ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant())))
$mutexHash.Dispose()
$mutex = [Threading.Mutex]::new($false, "Local\AutoEQ-Update-$mutexKey")

try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Another update is already running for this folder.' }
    Write-UpdateLog "Updating AutoEQ from $($plan.from_version) to $($plan.version) ($($plan.kind))."
    $oldApp = Get-Process -Id ([int]$plan.pid) -ErrorAction SilentlyContinue
    if ($null -ne $oldApp -and $oldApp.Path -eq $exe -and
        -not $oldApp.HasExited -and -not $oldApp.WaitForExit(60000)) {
        throw 'AutoEQ did not close within 60 seconds. No files were changed.'
    }
    $safeToClean = $true
    if (Get-Process -Name 'AutoEQ' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }) {
        throw 'Another instance of AutoEQ is still using this installation. No files were changed.'
    }
    $safeToRestart = Test-Path -LiteralPath $exe -PathType Leaf
    $current = Get-Content -Raw -LiteralPath (Join-Path $root $marker) | ConvertFrom-Json
    if ($current.kind -ne $plan.kind -or $current.version -ne $plan.from_version) {
        throw 'The application folder changed after this update was prepared.'
    }

    if ($plan.kind -eq 'setup') {
        $package = "AutoEQ-v$($plan.version)-Windows-x64-Setup.exe"
        if ($plan.package -ne $package) { throw 'The installer name does not match the update version.' }
        $installer = Join-Path $stage $package
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $plan.sha256) {
            throw 'The staged installer no longer matches the downloaded checksum.'
        }
        $nativeLog = "$($plan.log).installer"
        $installerArgs = @('/SILENT', '/SP-', '/NORESTART', '/RESTARTEXITCODE=3010',
                           '/NOCLOSEAPPLICATIONS', '/NORESTARTAPPLICATIONS', "/DIR=`"$root`"", "/LOG=`"$nativeLog`"")
        $process = Start-Process -FilePath $installer -ArgumentList $installerArgs -Wait -PassThru
        Write-UpdateLog "Installer exit code: $($process.ExitCode). Installer log: $nativeLog"
        if ($process.ExitCode -eq 3010) {
            $result = 'restart'
        } elseif ($process.ExitCode -ne 0) {
            throw "Installer exited with code $($process.ExitCode)."
        } else {
            $installed = Get-Content -Raw -LiteralPath (Join-Path $root $marker) | ConvertFrom-Json
            if ($installed.kind -ne 'setup' -or $installed.version -ne $plan.version) {
                throw 'Installer completed but the expected installed version was not found.'
            }
            $result = 'success'
        }
    } else {
        if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'The portable application folder is a junction or symbolic link.'
        }
        foreach ($name in $items) {
            Assert-PlainTree (Join-Path $payload $name)
            $existing = Join-Path $root $name
            if (Test-Path -LiteralPath $existing) { Assert-PlainTree $existing }
        }
        New-Item -ItemType Directory -Path $rollback | Out-Null
        $safeToClean = $false
        $safeToRestart = $false
        $saved = [Collections.Generic.List[string]]::new()
        $replaced = [Collections.Generic.List[string]]::new()
        try {
            foreach ($name in $items) {
                $old = Join-Path $root $name
                if (Test-Path -LiteralPath $old) {
                    Move-Item -LiteralPath $old -Destination (Join-Path $rollback $name)
                    $saved.Add($name)
                }
                Move-Item -LiteralPath (Join-Path $payload $name) -Destination $old
                $replaced.Add($name)
            }
            $priorTemp, $priorTmp = $env:TEMP, $env:TMP
            try {
                $env:TEMP = $env:TMP = $stage
                $probe = Start-Process -FilePath $exe -WorkingDirectory $root -ArgumentList '--selftest' -WindowStyle Hidden -PassThru
                if (-not $probe.WaitForExit(45000)) {
                    $probe.Kill()
                    $probe.WaitForExit()
                    throw 'The new version did not finish its startup test.'
                }
                if ($probe.ExitCode -ne 0 -or
                    (Get-Content -Raw -LiteralPath (Join-Path $stage 'roomeq_selftest.txt')) -notmatch '^OK;') {
                    throw 'The new version failed its startup test.'
                }
            } finally {
                $env:TEMP, $env:TMP = $priorTemp, $priorTmp
            }
            $result = 'success'
        } catch {
            Write-UpdateLog "$($_.Exception.Message) Restoring the previous files."
            foreach ($name in $replaced) {
                Move-Item -LiteralPath (Join-Path $root $name) -Destination (Join-Path $payload $name)
            }
            foreach ($name in $saved) {
                Move-Item -LiteralPath (Join-Path $rollback $name) -Destination (Join-Path $root $name)
            }
            throw
        } finally {
            # A nonempty rollback directory after error means restoration was incomplete.
            $safeToClean = $result -eq 'success' -or -not (Get-ChildItem -LiteralPath $rollback -Force | Select-Object -First 1)
            $safeToRestart = $safeToClean -and (Test-Path -LiteralPath $exe -PathType Leaf)
        }
    }
} catch {
    Write-UpdateLog $_.Exception.Message
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

Write-UpdateLog "Result: $result"
if ($safeToClean) {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
}
if ($safeToRestart -and $result -ne 'restart') {
    $restartArgs = @("--ota-result=$result", "`"--ota-log=$($plan.log)`"")
    Start-Process -FilePath $exe -WorkingDirectory $root -ArgumentList $restartArgs
} elseif ($locked) {
    $message = if ($result -eq 'restart') {
        'AutoEQ was updated. Restart Windows before opening the new version.'
    } else {
        "AutoEQ could not complete the update. Log: $($plan.log)`nStaging folder: $stage"
    }
    Add-Type -AssemblyName System.Windows.Forms
    [void][Windows.Forms.MessageBox]::Show($message, 'AutoEQ')
}
