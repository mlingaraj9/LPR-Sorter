<#
.SYNOPSIS
  One-shot installer for the LPR image sorter.

  Clones-and-goes: run this from the cloned repo folder and it will:
    1. Copy sort_lpr_images.py  ->  C:\Temp\sort_images.py
    2. Locate a real python.exe (skips the fake WindowsApps store stub)
    3. Create a Task Scheduler task "LPR Sorter":
         - runs at system startup, as SYSTEM, hidden, no console
         - command: python C:\Temp\sort_images.py --watch [--interval N --min-age N]
    4. Remove the hidden 72-hour execution time limit
    5. Remove battery restrictions (trailer/UPS safe)
    6. Start the task immediately and verify python.exe is alive

.USAGE
  Right-click PowerShell -> Run as Administrator, cd into the repo, then:

    .\install_lpr_sorter.ps1                          # defaults: 60s sweep, 30s min-age
    .\install_lpr_sorter.ps1 -Interval 10 -MinAge 10  # faster sorting (~20s worst case)
    .\install_lpr_sorter.ps1 -Uninstall               # stop + remove the task (files untouched)

  If script execution is blocked:
    powershell -ExecutionPolicy Bypass -File .\install_lpr_sorter.ps1

.NOTES
  - The sorter never deletes or renames files; collisions/bad names stay in the
    folder root untouched.
  - Watched folder defaults to C:\Temp\LPR24DV, manifest to C:\Temp\LPR\dates.txt
    (change with -WatchRoot / -DatesFile; these are passed through to the script).
  - Re-running the installer is safe: it replaces the script and task in place.
#>

[CmdletBinding()]
param(
    [string]$WatchRoot = "C:\Temp\LPR24DV",
    [string]$DatesFile = "C:\Temp\LPR\dates.txt",
    [int]$Interval = 60,
    [int]$MinAge = 30,
    [string]$InstallPath = "C:\Temp\sort_images.py",
    [string]$TaskName = "LPR Sorter",
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"

function Fail($msg) { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }
function Ok($msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }
function Step($msg) { Write-Host "`n== $msg" -ForegroundColor Cyan }

# ---------------------------------------------------------------- admin check
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Fail "Run this from an elevated (Administrator) PowerShell. Right-click -> Run as Administrator."
}

# ---------------------------------------------------------------- uninstall
if ($Uninstall) {
    Step "Uninstalling '$TaskName'"
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    Get-Process python* -ErrorAction SilentlyContinue |
        Where-Object { try { $_.CommandLine -match [regex]::Escape($InstallPath) } catch { $false } } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Ok "Task removed. Script at $InstallPath and all sorted files were left in place."
    exit 0
}

# ---------------------------------------------------------------- 1. copy script
Step "Deploying sorter script"
$src = Join-Path $PSScriptRoot "sort_lpr_images.py"
if (-not (Test-Path $src)) {
    # allow either filename in the repo
    $src = Join-Path $PSScriptRoot "sort_images.py"
}
if (-not (Test-Path $src)) {
    Fail "sort_lpr_images.py not found next to this installer. Run from the cloned repo folder."
}
New-Item -ItemType Directory -Path (Split-Path $InstallPath) -Force | Out-Null
Copy-Item $src $InstallPath -Force
Ok "Copied $(Split-Path $src -Leaf) -> $InstallPath"

# ---------------------------------------------------------------- 2. find python
Step "Locating Python"
$python = $null

# Prefer the py launcher's list of real installs
try {
    $pyList = & py -0p 2>$null
    if ($pyList) {
        $python = ($pyList | Select-String '([A-Z]:\\.*python\.exe)').Matches |
                  ForEach-Object { $_.Groups[1].Value } | Select-Object -First 1
    }
} catch { }

# Fall back to PATH, skipping the WindowsApps store stub
if (-not $python) {
    $candidates = (Get-Command python -All -ErrorAction SilentlyContinue).Source
    $python = $candidates | Where-Object { $_ -notmatch 'WindowsApps' } | Select-Object -First 1
}

if (-not $python -or -not (Test-Path $python)) {
    Fail "No usable python.exe found. Install Python 3.6+ (python.org, check 'Add to PATH') and re-run."
}
$ver = & $python --version 2>&1
Ok "Using $python  ($ver)"

# Sanity: the script must accept --watch (i.e. it's the current version)
$helpOut = (& $python $InstallPath --help 2>&1) -join "`n"
if ($helpOut -notmatch '--watch') {
    Fail "The deployed script does not support --watch. The repo copy is outdated."
}
Ok "Script supports --watch"

# ---------------------------------------------------------------- 3. create task
Step "Creating scheduled task '$TaskName'"
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Ok "Removed existing task"
}

$cmdArgs = "`"$InstallPath`" --watch --root `"$WatchRoot`" --dates-file `"$DatesFile`" --interval $Interval --min-age $MinAge"

$action    = New-ScheduledTaskAction -Execute $python -Argument $cmdArgs
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet `
                -ExecutionTimeLimit ([TimeSpan]::Zero) `
                -AllowStartIfOnBatteries `
                -DontStopIfGoingOnBatteries `
                -DontStopOnIdleEnd `
                -StartWhenAvailable `
                -Hidden

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null
Ok "Task registered: SYSTEM, at startup, no time limit, battery-safe"

# ---------------------------------------------------------------- 4. start + verify
Step "Starting and verifying"
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 4

$proc = Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
        Where-Object { $_.CommandLine -match [regex]::Escape($InstallPath) }

if ($proc) {
    Ok ("Sorter is running (PID {0}, {1:N0} KB)" -f $proc.ProcessId, ($proc.WorkingSetSize/1KB))
} else {
    Write-Host "  [WARN] Task started but python not detected yet." -ForegroundColor Yellow
    Write-Host "         Diagnose with:" -ForegroundColor Yellow
    Write-Host "         schtasks /query /tn `"$TaskName`" /v /fo list | findstr /i Result" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host " Install complete." -ForegroundColor Cyan
Write-Host "   Watching : $WatchRoot  (every ${Interval}s, files older than ${MinAge}s)"
Write-Host "   Sorts to : $WatchRoot\YYYY\MM\DD\  (names unchanged, nothing deleted)"
Write-Host "   Manifest : $DatesFile"
Write-Host ""
Write-Host " Test it:"
Write-Host "   New-Item `"$WatchRoot\20260101120000_test.jpg`" -ItemType File"
Write-Host "   # wait ~$($Interval + $MinAge)s, then:"
Write-Host "   Test-Path `"$WatchRoot\2026\01\01\20260101120000_test.jpg`"   # -> True"
Write-Host ""
Write-Host " Uninstall:  .\install_lpr_sorter.ps1 -Uninstall"
Write-Host "================================================================" -ForegroundColor Cyan
