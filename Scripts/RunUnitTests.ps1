<#
.SYNOPSIS
    Runs the Tango CQTest unit tests headless in the editor and prints a pass/fail summary.

.DESCRIPTION
    Starts UnrealEditor-Cmd without rendering, runs every automation test under -Filter (default "Tango"),
    exits when the queue is empty, then reads the JSON report the automation controller writes.
    Builds TangoEditor first unless -SkipBuild is given.

    Tests live in Source/TangoTests (an editor-only module, never packaged).

.EXAMPLE
    ./Scripts/RunUnitTests.ps1
    ./Scripts/RunUnitTests.ps1 -Filter Tango.Character.Math.NormalizeAimPitch -SkipBuild
#>
param(
    [string]$Filter = 'Tango',
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'TangoTestCommon.psm1') -Force

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$uproject    = Join-Path $projectRoot 'Tango.uproject'
$engineRoot  = 'C:\Users\chahoseong\UnrealEngine'
$editorCmd   = Join-Path $engineRoot 'Engine\Binaries\Win64\UnrealEditor-Cmd.exe'
$reportDir   = Join-Path $projectRoot 'Saved\Automation\UnitTests'
$logPath     = Get-TangoLogPath -Folder 'UnitTests' -FileName 'UnitTests.log'

if (-not $SkipBuild) {
    Write-Host 'Building TangoEditor...' -ForegroundColor Cyan
    & (Join-Path $engineRoot 'Engine\Build\BatchFiles\Build.bat') TangoEditor Win64 Development "-Project=$uproject" -WaitMutex | Out-Host
    if ($LASTEXITCODE -ne 0) { Write-Host 'Build failed.' -ForegroundColor Red; exit 1 }
}

# Stale results must not be mistaken for this run's.
if (Test-Path $reportDir) { Remove-Item -Recurse -Force $reportDir }

Write-Host "Running automation tests: $Filter" -ForegroundColor Cyan
& $editorCmd $uproject `
    "-ExecCmds=Automation RunTests $Filter" `
    '-TestExit=Automation Test Queue Empty' `
    "-ReportExportPath=$reportDir" `
    -unattended -nullrhi -nosplash -nosound -stdout "-abslog=$logPath" | Out-Null

$report = Join-Path $reportDir 'index.json'
if (-not (Test-Path $report)) {
    Write-Host "No report at $report - the editor may have failed to start. See $logPath" -ForegroundColor Red
    exit 1
}

# The report is UTF-8 with a BOM on some versions; Get-Content handles both.
$json = Get-Content $report -Raw | ConvertFrom-Json
$rows = foreach ($t in $json.tests) {
    [pscustomobject]@{
        Result = $t.state
        Test   = $t.fullTestPath
        Errors = (@($t.entries | Where-Object { $_.event.type -eq 'Error' } | ForEach-Object { $_.event.message }) -join ' | ')
    }
}
$rows | Sort-Object Test | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host

$failed = @($rows | Where-Object { $_.Result -ne 'Success' })
if ($rows.Count -eq 0) {
    Write-Host "No tests matched '$Filter'." -ForegroundColor Red
    exit 1
}
if ($failed.Count -gt 0) {
    Write-Host "FAIL: $($failed.Count) of $($rows.Count) tests failed. Log: $logPath" -ForegroundColor Red
    exit 1
}
Write-Host "PASS: all $($rows.Count) tests succeeded." -ForegroundColor Green
exit 0
