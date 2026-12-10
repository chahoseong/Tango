<#
.SYNOPSIS
    Measures how a remote player's aim pitch looks on another client, with proxy smoothing off and on,
    under each network emulation profile.

.DESCRIPTION
    For every (profile, smoothing) pair: start a server and two clients with the same -NetEmulation.
      Client A  sweeps its aim pitch as a triangle wave (tango.Debug.AimSweep) and logs it.
      Client B  logs A's character as a simulated proxy every frame: the pitch it received
                (RemoteViewPitch16) and the pitch it displays (after UTangoAnimInstance smoothing).
    Both use FPlatformTime::Seconds(), which is the same clock for every process on one PC.

    Reported per run (from B, after the warm-up):
      Recv ms   mean interval between changes of the received pitch (= how often updates arrive)
      Step p95  95th percentile of the per-frame change of the DISPLAYED pitch (deg) - the visible stair step
      Step max  largest per-frame change of the displayed pitch (deg)
      Lag ms    time shift that best aligns B's displayed pitch with A's sweep (end-to-end delay + smoothing)
      Err       mean |displayed - A's pitch| at that shift (deg)

    A baseline for regression and improvement checks in later stages: it records numbers and judges nothing.
    The run fails only when it cannot measure (no connection, missing log lines).
    -SaveResult writes Evals/AimSync/<time>_<commit>.json when every run was measured.
    Connection problems are not diagnosed here: run TestConnection.ps1.

.EXAMPLE
    ./Scripts/TestAimSync.ps1
    ./Scripts/TestAimSync.ps1 -NetEmulation Bad -SweepDegPerSec 120
    ./Scripts/TestAimSync.ps1 -SaveResult -Label stage2-baseline
#>
param(
    [ValidateSet('Off', 'Good', 'Average', 'Bad')]
    [string[]]$NetEmulation = @('Off', 'Bad'),
    # A sweep speed close to fast mouse aiming; the theoretical step is SweepDegPerSec * update interval.
    [double]$SweepDegPerSec = 90,
    [int]$Port = 7777,
    [int]$WarmupSec = 5,
    [int]$MeasureSec = 20,
    [int]$ConnectTimeoutSec = 120,
    [switch]$SaveResult,
    [string]$Label
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'TangoTestCommon.psm1') -Force

# tango.Aim.ProxyInterpSpeed: 0 = no smoothing, -1 = the value set in the AnimBP (UTangoAnimInstance default 15).
$Smoothing = [ordered]@{ Off = 0; On = -1 }
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

function Get-Series {
    <# Parses "AimSync <Kind> T=.. <Field>=.." lines into parallel double arrays. #>
    param([string]$Text, [string]$Kind)
    $t = [System.Collections.Generic.List[double]]::new()
    $a = [System.Collections.Generic.List[double]]::new()
    $b = [System.Collections.Generic.List[double]]::new()
    $pattern = if ($Kind -eq 'Sweep') { 'AimSync Sweep T=(?<t>[\d.]+) Pitch=(?<a>-?[\d.]+)' }
               else { 'AimSync Proxy T=(?<t>[\d.]+) Received=(?<a>-?[\d.]+) Displayed=(?<b>-?[\d.]+)' }
    foreach ($m in [regex]::Matches($Text, $pattern)) {
        $t.Add([double]::Parse($m.Groups['t'].Value, $Inv))
        $a.Add([double]::Parse($m.Groups['a'].Value, $Inv))
        if ($Kind -ne 'Sweep') { $b.Add([double]::Parse($m.Groups['b'].Value, $Inv)) }
    }
    [pscustomobject]@{ T = $t.ToArray(); A = $a.ToArray(); B = $b.ToArray() }
}

function Get-AlignmentError {
    <# Mean |Displayed(t) - Sweep(t - Shift)|, with the sweep linearly interpolated. Both series are time-sorted. #>
    param([double[]]$SweepT, [double[]]$SweepP, [double[]]$T, [double[]]$Disp, [double]$Shift)
    $j = 0; $sum = 0.0; $n = 0
    for ($i = 0; $i -lt $T.Length; $i++) {
        $ts = $T[$i] - $Shift
        while ($j + 1 -lt $SweepT.Length -and $SweepT[$j + 1] -lt $ts) { $j++ }
        if ($j + 1 -ge $SweepT.Length -or $SweepT[$j] -gt $ts) { continue }
        $f = ($ts - $SweepT[$j]) / ($SweepT[$j + 1] - $SweepT[$j])
        $p = $SweepP[$j] + $f * ($SweepP[$j + 1] - $SweepP[$j])
        $sum += [math]::Abs($Disp[$i] - $p); $n++
    }
    if ($n -eq 0) { [double]::PositiveInfinity } else { $sum / $n }
}

function Measure-Run {
    param([string]$ProfileName, [string]$SmoothingName)

    $tag = "$ProfileName-Smooth$SmoothingName"
    $serverLog = Get-TangoLogPath -Folder 'AimSyncTest' -FileName "Server-$tag.log"
    $logA = Get-TangoLogPath -Folder 'AimSyncTest' -FileName "ClientA-$tag.log"
    $logB = Get-TangoLogPath -Folder 'AimSyncTest' -FileName "ClientB-$tag.log"
    $markers = Get-TangoConnectionMarkers -Port $Port
    $interp = $Smoothing[$SmoothingName]

    $server = & (Join-Path $PSScriptRoot 'StartServer.ps1') -Port $Port -LogPath $serverLog
    $clientA = & (Join-Path $PSScriptRoot 'StartClient.ps1') -Name A -Address "127.0.0.1:$Port" -NetEmulation $ProfileName `
        -LogPath $logA -ResX 640 -ResY 360 -ExecCmds @("tango.Debug.AimSweep $SweepDegPerSec", 'tango.Debug.AimLog 1')
    $clientB = & (Join-Path $PSScriptRoot 'StartClient.ps1') -Name B -Address "127.0.0.1:$Port" -NetEmulation $ProfileName `
        -LogPath $logB -ResX 640 -ResY 360 -ExecCmds @('tango.Debug.AimLog 1', "tango.Aim.ProxyInterpSpeed $interp")
    try {
        $conn = Wait-TangoJudgment -TimeoutSec $ConnectTimeoutSec -Judge {
            $s = Read-TangoLog $serverLog
            $joined = ([regex]::Matches($s, [regex]::Escape($markers.ServerJoined))).Count
            foreach ($bad in $markers.Forbidden) {
                if ($s.Contains($bad)) { return [pscustomobject]@{ Status = 'Fail'; Stage = 'Spawn'; Reason = "Server logged '$bad'" } }
            }
            if ($joined -ge 2) { [pscustomobject]@{ Status = 'Pass'; Stage = 'Joined'; Reason = '' } }
            else { [pscustomobject]@{ Status = 'Pending'; Stage = "Joined $joined/2"; Reason = '' } }
        }
        if ($conn.Status -ne 'Pass') { return [pscustomobject]@{ Error = "connection: $($conn.Reason) - run TestConnection.ps1" } }

        $needed = $WarmupSec + $MeasureSec
        $wait = Wait-TangoJudgment -TimeoutSec ($needed + 60) -Judge {
            $p = Get-Series (Read-TangoLog $logB) 'Proxy'
            $span = if ($p.T.Length -gt 1) { $p.T[-1] - $p.T[0] } else { 0 }
            if ($span -ge $needed) { [pscustomobject]@{ Status = 'Pass'; Stage = 'Sampled'; Reason = '' } }
            else { [pscustomobject]@{ Status = 'Pending'; Stage = ('Sampling {0:N0}/{1} s' -f $span, $needed); Reason = '' } }
        }
        if ($wait.Status -ne 'Pass') { return [pscustomobject]@{ Error = "$($wait.Reason) - no 'AimSync Proxy' lines from client B?" } }
    }
    finally {
        Stop-TangoProcess $clientA, $clientB, $server
        Start-Sleep -Seconds 2   # let the port close before the next run
    }

    $sweep = Get-Series (Read-TangoLog $logA) 'Sweep'
    $proxy = Get-Series (Read-TangoLog $logB) 'Proxy'
    if ($sweep.T.Length -lt 2) { return [pscustomobject]@{ Error = "no 'AimSync Sweep' lines from client A" } }

    # Measurement window on B: skip the warm-up.
    $t0 = $proxy.T[0] + $WarmupSec
    $idx = @(0..($proxy.T.Length - 1) | Where-Object { $proxy.T[$_] -ge $t0 -and $proxy.T[$_] -lt $t0 + $MeasureSec })
    [double[]]$T = $idx | ForEach-Object { $proxy.T[$_] }
    [double[]]$Recv = $idx | ForEach-Object { $proxy.A[$_] }
    [double[]]$Disp = $idx | ForEach-Object { $proxy.B[$_] }

    # How often a new pitch arrives: intervals between changes of the received value.
    $changes = [System.Collections.Generic.List[double]]::new()
    for ($i = 1; $i -lt $T.Length; $i++) { if ([math]::Abs($Recv[$i] - $Recv[$i - 1]) -gt 1e-3) { $changes.Add($T[$i]) } }
    $recvMs = if ($changes.Count -gt 1) { ($changes[-1] - $changes[0]) / ($changes.Count - 1) * 1000 } else { [double]::NaN }

    # Visible stair step: per-frame change of the displayed pitch.
    [double[]]$steps = for ($i = 1; $i -lt $Disp.Length; $i++) { [math]::Abs($Disp[$i] - $Disp[$i - 1]) }
    $sorted = $steps | Sort-Object
    $p95 = $sorted[[math]::Min($sorted.Count - 1, [int][math]::Floor(0.95 * $sorted.Count))]

    # End-to-end lag: coarse search in 10 ms steps, then 1 ms around the best.
    $best = 0.0; $bestErr = [double]::PositiveInfinity
    for ($s = 0.0; $s -le 0.8; $s += 0.01) {
        $e = Get-AlignmentError $sweep.T $sweep.A $T $Disp $s
        if ($e -lt $bestErr) { $bestErr = $e; $best = $s }
    }
    # 0.0, not 0: with an int literal PowerShell picks Math.Max(int, int) and rounds the start,
    # which skipped this search entirely once the lag passed ~0.5 s. Bounds are fixed before the
    # loop so improving $best inside it does not move the window.
    $fineFrom = [math]::Max(0.0, $best - 0.01); $fineTo = $best + 0.01
    for ($s = $fineFrom; $s -le $fineTo; $s += 0.001) {
        $e = Get-AlignmentError $sweep.T $sweep.A $T $Disp $s
        if ($e -lt $bestErr) { $bestErr = $e; $best = $s }
    }

    $frameMs = ($T[-1] - $T[0]) / ($T.Length - 1) * 1000
    [pscustomobject]@{
        Error   = $null
        Conditions = Get-TangoConditionsLine (Read-TangoLog $logB) 'AimSync'
        RecvMs  = $recvMs
        FrameMs = $frameMs
        StepP95 = $p95
        StepMax = ($sorted | Select-Object -Last 1)
        LagMs   = $best * 1000
        Err     = $bestErr
    }
}

# --- Run -------------------------------------------------------------------------------------

$rows = @()
$results = @{}
$saved = [ordered]@{}
$allMeasured = $true
foreach ($p in $NetEmulation) {
    foreach ($sm in $Smoothing.Keys) {
        Write-Host "`n=== $p / smoothing $sm ===" -ForegroundColor Cyan
        $m = Measure-Run -ProfileName $p -SmoothingName $sm
        if ($m.Error) {
            Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = "$p/$sm"; Reason = $m.Error })
            $allMeasured = $false
            continue
        }
        $results["$p/$sm"] = $m
        $saved["$p/Smooth$sm"] = [ordered]@{
            proxyAimInterpSpeed = if ($m.Conditions) { $m.Conditions.ProxyAimInterpSpeed } else { $null }
            recvIntervalMs = [math]::Round($m.RecvMs, 1); frameMs = [math]::Round($m.FrameMs, 2)
            theoryStepDeg = [math]::Round($SweepDegPerSec * $m.RecvMs / 1000, 3)
            stepP95Deg = [math]::Round($m.StepP95, 3); stepMaxDeg = [math]::Round($m.StepMax, 3)
            lagMs = [math]::Round($m.LagMs, 1); errDeg = [math]::Round($m.Err, 3)
        }
        $rows += [pscustomobject]@{
            Profile     = $p
            Smoothing   = $sm
            'Recv ms'   = '{0:N1}' -f $m.RecvMs
            'Frame ms'  = '{0:N1}' -f $m.FrameMs
            'Theory step' = '{0:N2}' -f ($SweepDegPerSec * $m.RecvMs / 1000)
            'Step p95'  = '{0:N2}' -f $m.StepP95
            'Step max'  = '{0:N2}' -f $m.StepMax
            'Lag ms'    = '{0:N0}' -f $m.LagMs
            'Err deg'   = '{0:N2}' -f $m.Err
        }
    }
    $off = $results["$p/Off"]; $on = $results["$p/On"]
    if ($off -and $on) {
        Write-Host ('{0}: smoothing step p95 {1:N2} -> {2:N2} deg, lag {3:N0} -> {4:N0} ms' -f $p, $off.StepP95, $on.StepP95, $off.LagMs, $on.LagMs)
    }
}

Write-Host ''
$rows | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
Write-Host "Sweep: $SweepDegPerSec deg/s triangle wave between -60 and 60. Logs: $(Split-Path (Get-TangoLogPath -Folder 'AimSyncTest' -FileName 'x'))"

if ($SaveResult) {
    $first = $results.Values | Where-Object { $_.Conditions } | Select-Object -First 1
    if (-not $allMeasured) {
        Write-Host 'Not saved: a run could not be measured, so the result would be incomplete.' -ForegroundColor Red
    }
    elseif (-not $first) {
        Write-Host "Not saved: no 'AimSync Conditions' line in the client logs." -ForegroundColor Red
    }
    else {
        $engine = [ordered]@{}
        foreach ($k in $first.Conditions.Keys) { if ($k -notin 'EngineVersion', 'ProxyAimInterpSpeed') { $engine[$k] = $first.Conditions[$k] } }
        $profiles = [ordered]@{}; foreach ($p in $NetEmulation) { $profiles[$p] = Get-TangoNetProfileSettings $p }
        $conditions = [ordered]@{
            machine  = Get-TangoMachineConditions
            scenario = [ordered]@{
                sweep                 = "triangle wave between -60 and 60 deg at $SweepDegPerSec deg/s"
                smoothing             = 'Off = tango.Aim.ProxyInterpSpeed 0, On = AnimBP value (see results.proxyAimInterpSpeed)'
                warmupSec             = $WarmupSec
                measureSec            = $MeasureSec
                resolution            = '640x360'
                netEmulationAppliedOn = 'both clients'
            }
            netProfiles = $profiles
            engine   = $engine
        }
        $meta = Get-TangoEvalMetadata -Script 'TestAimSync.ps1' -EngineVersion $first.Conditions.EngineVersion
        $path = Save-TangoEvalResult -Suite 'AimSync' -Label $Label -Metadata $meta -Conditions $conditions `
            -Results $saved
        Write-Host "Saved: $path" -ForegroundColor Green
    }
}
exit ([int](-not $allMeasured))
