<#
.SYNOPSIS
    Measures how a remote player's movement looks on another client under each network emulation profile.
    A baseline for regression and improvement checks in later stages: it records numbers and judges nothing.

.DESCRIPTION
    For every profile: start a server and two clients with the same -NetEmulation.
      Client A  plays the scripted movement pattern (tango.Debug.MovePattern) and logs its own character:
                the position its player sees, the pattern segment, and the server corrections received.
      Client B  logs A's character as a simulated proxy every frame: the smoothed mesh transform (what is on
                screen) and the raw replicated actor position.
    Both use FPlatformTime::Seconds(), which is the same clock for every process on one PC.

    Metrics:
      Lag ms        time shift that best aligns B's displayed position with A's position (end-to-end delay + smoothing)
      PosErr p95    distance between B's displayed A and A's own position at the same moment, while moving (cm)
      Stutter p95   |displayed speed - MaxWalkSpeed| during steady full-speed runs (cm/s)
      YawLag ms     as Lag, for the body yaw
      YawStutter    |displayed turn rate - pattern turn rate| during steady turns (deg/s)
      Corr/min      server corrections A received per minute, with mean/max distance (cm)
      Recv ms       mean interval between replicated position updates arriving at B while A moves
      Stop@0.5      position error 0.5 s after each Stop segment starts (max): how quickly the remote view catches up
      Settled       position error just before each Stop segment ends (max): where the remote view comes to rest.
                    The engine leaves up to sqrt(MaxPositionErrorSquared) (~1.7 cm) uncorrected, so small values are expected
      Teleports     one-frame jumps of the displayed position over NoSmoothUpdateDistance (384 cm)

    The segment roles (Move, Turn, Stop) come from the game's Conditions line (Protocol=1, Pattern=role,right,forward,yaw,sec|...).
    The run fails only when it cannot measure: no connection, missing log lines, or another log protocol.
    -SaveResult writes Evals/MoveSync/<time>_<commit>.json when every profile was measured.
    Connection problems are not diagnosed here: run TestConnection.ps1.

.EXAMPLE
    ./Scripts/TestMoveSync.ps1
    ./Scripts/TestMoveSync.ps1 -NetEmulation Off, Bad
    ./Scripts/TestMoveSync.ps1 -SaveResult -Label stage2-baseline
    ./Scripts/TestMoveSync.ps1 -ReuseLogs
#>
param(
    [ValidateSet('Off', 'Good', 'Average', 'Bad')]
    [string[]]$NetEmulation = @('Off', 'Good', 'Average', 'Bad'),
    [int]$Port = 7777,
    [int]$WarmupSec = 5,
    # Two cycles of the 21.5 s pattern, so every segment is measured twice.
    [int]$MeasureSec = 43,
    [int]$ConnectTimeoutSec = 120,
    [switch]$SaveResult,
    [string]$Label,
    # Analyse the logs of the previous run again instead of starting new processes (after changing the analysis).
    [switch]$ReuseLogs
)

$ErrorActionPreference = 'Stop'
# Must match UTangoMoveDebugSubsystem::LogProtocol.
$LogProtocol = 1
Import-Module (Join-Path $PSScriptRoot 'TangoTestCommon.psm1') -Force
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

# The per-frame analysis runs over ~5000 samples and ~100 candidate shifts; C# keeps it to a second.
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Linq;

public static class TangoMoveSyncAnalysis
{
    // Segment kinds, from the pattern in the Conditions line.
    public const int Stop = 0, Move = 1, Turn = 2;

    static int Floor(double[] t, double x)
    {
        int i = Array.BinarySearch(t, x);
        return i >= 0 ? i : ~i - 1;
    }

    // Linear interpolation of v at time x; NaN outside the series.
    public static double Interp(double[] t, double[] v, double x)
    {
        int i = Floor(t, x);
        if (i < 0 || i + 1 >= t.Length) return double.NaN;
        double f = (x - t[i]) / (t[i + 1] - t[i]);
        return v[i] + f * (v[i + 1] - v[i]);
    }

    // Removes the 360-degree wraps so yaw can be interpolated and compared.
    public static double[] Unwrap(double[] yaw)
    {
        var r = new double[yaw.Length];
        if (yaw.Length == 0) return r;
        r[0] = yaw[0];
        for (int i = 1; i < yaw.Length; i++)
        {
            double d = yaw[i] - yaw[i - 1];
            d -= 360.0 * Math.Round(d / 360.0);
            r[i] = r[i - 1] + d;
        }
        return r;
    }

    public static double P95(List<double> values)
    {
        if (values.Count == 0) return double.NaN;
        var s = values.OrderBy(x => x).ToList();
        return s[Math.Min(s.Count - 1, (int)Math.Floor(0.95 * s.Count))];
    }

    // Mean distance between B's displayed series at t and A's series at t - shift, over B samples in [t0, t1).
    static double AlignError(double[] at, double[][] av, double[] bt, double[][] bv, double t0, double t1, double shift, bool angle)
    {
        double sum = 0; int n = 0;
        for (int i = 0; i < bt.Length; i++)
        {
            if (bt[i] < t0 || bt[i] >= t1) continue;
            double d2 = 0; bool ok = true;
            for (int k = 0; k < av.Length; k++)
            {
                double a = Interp(at, av[k], bt[i] - shift);
                if (double.IsNaN(a)) { ok = false; break; }
                double d = bv[k][i] - a;
                d2 += d * d;
            }
            if (!ok) continue;
            sum += Math.Sqrt(d2); n++;
        }
        return n == 0 ? double.PositiveInfinity : sum / n;
    }

    // Coarse search in 10 ms steps up to 1 s, then 1 ms around the best.
    public static double FindLag(double[] at, double[][] av, double[] bt, double[][] bv, double t0, double t1, bool angle)
    {
        double best = 0, bestErr = double.PositiveInfinity;
        for (double s = 0; s <= 1.0; s += 0.01)
        {
            double e = AlignError(at, av, bt, bv, t0, t1, s, angle);
            if (e < bestErr) { bestErr = e; best = s; }
        }
        double from = Math.Max(0.0, best - 0.01), to = best + 0.01;
        for (double s = from; s <= to; s += 0.001)
        {
            double e = AlignError(at, av, bt, bv, t0, t1, s, angle);
            if (e < bestErr) { bestErr = e; best = s; }
        }
        return best;
    }

    public static Dictionary<string, double> Analyze(
        double[] aT, double[] aX, double[] aY, double[] aYaw, int[] aSeg, int[] aCorr, double[] aCorrDist,
        double[] bT, double[] bDt, double[] bX, double[] bY, double[] bYaw, int[] bUpd,
        int[] segKind, double[] segSeconds, double t0, double t1,
        double moveSpeed, double turnRate, double maxSmoothDist, double noSmoothDist, double stopProbe, double steadySkip)
    {
        var r = new Dictionary<string, double>();
        double[] aYawU = Unwrap(aYaw), bYawU = Unwrap(bYaw);

        // Segment starts on A, from the logged segment index.
        var starts = new List<double>(); var startSeg = new List<int>();
        for (int i = 0; i < aT.Length; i++)
        {
            if (aSeg[i] < 0) continue;
            if (i == 0 || aSeg[i] != aSeg[i - 1]) { starts.Add(aT[i]); startSeg.Add(aSeg[i]); }
        }
        Func<double, int> segAt = x => { int i = Floor(aT, x); return i < 0 ? -1 : aSeg[i]; };
        Func<double, double> segStartAt = x => { double s = double.NaN; for (int k = 0; k < starts.Count && starts[k] <= x; k++) s = starts[k]; return s; };

        // 1. Display lag (position) and 4a. yaw lag.
        double lag = FindLag(aT, new[] { aX, aY }, bT, new[] { bX, bY }, t0, t1, false);
        double yawLag = FindLag(aT, new[] { aYawU }, bT, new[] { bYawU }, t0, t1, true);
        r["LagMs"] = lag * 1000; r["YawLagMs"] = yawLag * 1000;

        // 2. Position error at the same moment, while A is in a move segment.
        var posErr = new List<double>();
        for (int i = 0; i < bT.Length; i++)
        {
            if (bT[i] < t0 || bT[i] >= t1) continue;
            int s = segAt(bT[i]);
            if (s < 0 || segKind[s] != Move) continue;
            double ax = Interp(aT, aX, bT[i]), ay = Interp(aT, aY, bT[i]);
            if (double.IsNaN(ax)) continue;
            posErr.Add(Math.Sqrt((bX[i] - ax) * (bX[i] - ax) + (bY[i] - ay) * (bY[i] - ay)));
        }
        r["PosErrP95"] = P95(posErr);
        r["PosErrMax"] = posErr.Count > 0 ? posErr.Max() : double.NaN;

        // 3. and 4b. Stutter during the steady part of a move / turn, as B shows it (A's time = B's time - lag).
        var speedDev = new List<double>(); var turnDev = new List<double>();
        for (int i = 1; i < bT.Length; i++)
        {
            if (bT[i - 1] < t0 || bT[i] >= t1) continue;
            // The world's own tick length: log timestamps jitter with the frame and would show as fake stutter.
            double dt = bDt[i];
            if (dt <= 0) continue;
            foreach (var pair in new[] { Tuple.Create(Move, lag), Tuple.Create(Turn, yawLag) })
            {
                double ta0 = bT[i - 1] - pair.Item2, ta1 = bT[i] - pair.Item2;
                int s0 = segAt(ta0), s1 = segAt(ta1);
                if (s0 < 0 || s0 != s1 || segKind[s0] != pair.Item1) continue;
                double start = segStartAt(ta0);
                if (double.IsNaN(start) || ta0 - start < steadySkip || ta1 > start + segSeconds[s0]) continue;
                if (pair.Item1 == Move)
                {
                    double v = Math.Sqrt((bX[i] - bX[i - 1]) * (bX[i] - bX[i - 1]) + (bY[i] - bY[i - 1]) * (bY[i] - bY[i - 1])) / dt;
                    speedDev.Add(Math.Abs(v - moveSpeed));
                }
                else
                {
                    turnDev.Add(Math.Abs(Math.Abs(bYawU[i] - bYawU[i - 1]) / dt - turnRate));
                }
            }
        }
        r["StutterP95"] = P95(speedDev); r["YawStutterP95"] = P95(turnDev);

        // One-frame jumps of the displayed position.
        int teleports = 0, bigJumps = 0;
        for (int i = 1; i < bT.Length; i++)
        {
            if (bT[i] < t0 || bT[i] >= t1) continue;
            double d = Math.Sqrt((bX[i] - bX[i - 1]) * (bX[i] - bX[i - 1]) + (bY[i] - bY[i - 1]) * (bY[i] - bY[i - 1]));
            if (d > noSmoothDist) teleports++; else if (d > maxSmoothDist) bigJumps++;
        }
        r["Teleports"] = teleports; r["JumpsOverMaxSmooth"] = bigJumps;

        // Error after each Stop starts: at stopProbe s (catch-up speed), and just before it ends (where it came to rest).
        var probeErr = new List<double>(); var settledErr = new List<double>(); var settledYawErr = new List<double>();
        for (int k = 0; k < starts.Count; k++)
        {
            int s = startSeg[k];
            if (segKind[s] != Stop) continue;
            double ts = starts[k], end = ts + segSeconds[s] - 0.05;
            if (ts < t0 || end >= t1) continue;
            foreach (var probe in new[] { ts + stopProbe, end })
            {
                double ax = Interp(aT, aX, probe), ay = Interp(aT, aY, probe);
                double bx = Interp(bT, bX, probe), by = Interp(bT, bY, probe);
                if (double.IsNaN(ax) || double.IsNaN(bx)) continue;
                double e = Math.Sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
                if (probe == end)
                {
                    settledErr.Add(e);
                    settledYawErr.Add(Math.Abs(Interp(bT, bYawU, probe) - Interp(aT, aYawU, probe)));
                }
                else probeErr.Add(e);
            }
        }
        r["Stops"] = probeErr.Count;
        r["StopErrMax"] = probeErr.Count > 0 ? probeErr.Max() : double.NaN;
        r["StopErrMean"] = probeErr.Count > 0 ? probeErr.Average() : double.NaN;
        r["SettledErrMax"] = settledErr.Count > 0 ? settledErr.Max() : double.NaN;
        r["SettledYawErrMax"] = settledYawErr.Count > 0 ? settledYawErr.Max() : double.NaN;

        // 5. Server corrections A received inside the window.
        int first = -1, last = -1;
        for (int i = 0; i < aT.Length; i++) { if (aT[i] >= t0 && aT[i] < t1) { if (first < 0) first = i; last = i; } }
        var corrDist = new List<double>();
        for (int i = Math.Max(first, 1); first >= 0 && i <= last; i++) if (aCorr[i] > aCorr[i - 1]) corrDist.Add(aCorrDist[i]);
        r["Corrections"] = first >= 0 ? aCorr[last] - aCorr[first] : double.NaN;
        r["CorrPerMin"] = first >= 0 ? r["Corrections"] / ((aT[last] - aT[first]) / 60.0) : double.NaN;
        r["CorrDistMean"] = corrDist.Count > 0 ? corrDist.Average() : 0;
        r["CorrDistMax"] = corrDist.Count > 0 ? corrDist.Max() : 0;

        // 6. Update interval: frames where B received a new replicated position (Upd counter went up).
        // Gaps over 0.5 s are A standing still (nothing to replicate) and are left out.
        var changes = new List<double>();
        for (int i = 1; i < bT.Length; i++)
        {
            if (bT[i] < t0 || bT[i] >= t1) continue;
            if (bUpd[i] > bUpd[i - 1]) changes.Add(bT[i]);
        }
        var intervals = new List<double>();
        for (int i = 1; i < changes.Count; i++) { double d = changes[i] - changes[i - 1]; if (d < 0.5) intervals.Add(d); }
        r["RecvMs"] = intervals.Count > 0 ? intervals.Average() * 1000 : double.NaN;

        int bn = 0; double bFirst = 0, bLast = 0;
        for (int i = 0; i < bT.Length; i++) { if (bT[i] < t0 || bT[i] >= t1) continue; if (bn == 0) bFirst = bT[i]; bLast = bT[i]; bn++; }
        r["FrameMs"] = bn > 1 ? (bLast - bFirst) / (bn - 1) * 1000 : double.NaN;
        return r;
    }
}
'@

function Get-MoveSeries {
    <# Parses "MoveSync Local|Proxy T=.. X=.. ..." lines into a hashtable of arrays. #>
    param([string]$Text, [ValidateSet('Local', 'Proxy')][string]$Kind)
    $fields = if ($Kind -eq 'Local') { 'T', 'Dt', 'X', 'Y', 'Z', 'Yaw', 'Seg', 'Corr', 'CorrDist' } else { 'T', 'Dt', 'X', 'Y', 'Z', 'Yaw', 'RawX', 'RawY', 'RawZ', 'Upd' }
    $lists = @{}; foreach ($f in $fields) { $lists[$f] = [System.Collections.Generic.List[double]]::new() }
    $pattern = "MoveSync $Kind " + (($fields | ForEach-Object { "$_=(?<$_>-?[\d.]+)" }) -join ' ')
    foreach ($m in [regex]::Matches($Text, $pattern)) {
        foreach ($f in $fields) { $lists[$f].Add([double]::Parse($m.Groups[$f].Value, $Inv)) }
    }
    $series = @{}; foreach ($f in $fields) { $series[$f] = $lists[$f].ToArray() }
    $series
}

function Measure-Profile {
    param([string]$ProfileName)

    $serverLog = Get-TangoLogPath -Folder 'MoveSyncTest' -FileName "Server-$ProfileName.log"
    $logA = Get-TangoLogPath -Folder 'MoveSyncTest' -FileName "ClientA-$ProfileName.log"
    $logB = Get-TangoLogPath -Folder 'MoveSyncTest' -FileName "ClientB-$ProfileName.log"
    $markers = Get-TangoConnectionMarkers -Port $Port

    if (-not $ReuseLogs) {
        $server = & (Join-Path $PSScriptRoot 'StartServer.ps1') -Port $Port -LogPath $serverLog
        $clientA = & (Join-Path $PSScriptRoot 'StartClient.ps1') -Name A -Address "127.0.0.1:$Port" -NetEmulation $ProfileName `
            -LogPath $logA -ResX 640 -ResY 360 -ExecCmds @('tango.Debug.MovePattern 1', 'tango.Debug.MoveLog 1')
        $clientB = & (Join-Path $PSScriptRoot 'StartClient.ps1') -Name B -Address "127.0.0.1:$Port" -NetEmulation $ProfileName `
            -LogPath $logB -ResX 640 -ResY 360 -ExecCmds @('tango.Debug.MoveLog 1')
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
            if ($conn.Status -ne 'Pass') { return @{ Error = "connection: $($conn.Reason) - run TestConnection.ps1" } }

            $needed = $WarmupSec + $MeasureSec
            $wait = Wait-TangoJudgment -TimeoutSec ($needed + 60) -Judge {
                $p = Get-MoveSeries (Read-TangoLog $logB) 'Proxy'
                $span = if ($p.T.Length -gt 1) { $p.T[-1] - $p.T[0] } else { 0 }
                if ($span -ge $needed + 1) { [pscustomobject]@{ Status = 'Pass'; Stage = 'Sampled'; Reason = '' } }
                else { [pscustomobject]@{ Status = 'Pending'; Stage = ('Sampling {0:N0}/{1} s' -f $span, $needed); Reason = '' } }
            }
            if ($wait.Status -ne 'Pass') { return @{ Error = "$($wait.Reason) - no 'MoveSync Proxy' lines from client B?" } }
        }
        finally {
            Stop-TangoProcess $clientA, $clientB, $server
            Start-Sleep -Seconds 2   # let the port close before the next run
        }
    }

    $textA = Read-TangoLog $logA; $textB = Read-TangoLog $logB
    $cond = Get-TangoConditionsLine $textB 'MoveSync'
    if (-not $cond) { return @{ Error = "no 'MoveSync Conditions' line from client B" } }
    if ($cond.Protocol -ne "$LogProtocol") { return @{ Error = "log protocol '$($cond.Protocol)', this script reads $LogProtocol - update one of them" } }
    $a = Get-MoveSeries $textA 'Local'
    $b = Get-MoveSeries $textB 'Proxy'
    $driven = @(0..($a.T.Length - 1) | Where-Object { $a.Seg[$_] -ge 0 })
    if ($driven.Count -lt 2) { return @{ Error = "client A never drove the pattern (no 'Seg>=0' lines)" } }

    # Pattern segments from the game: "role,right,forward,yawRate,seconds|..."
    $roles = @{ Stop = 0; Move = 1; Turn = 2 }
    $segs = @($cond.Pattern -split '\|' | ForEach-Object { , ($_ -split ',') })
    $unknown = @($segs | Where-Object { -not $roles.ContainsKey($_[0]) } | ForEach-Object { $_[0] })
    if ($unknown) { return @{ Error = "unknown segment role(s): $($unknown -join ', ')" } }
    [int[]]$kind = $segs | ForEach-Object { $roles[$_[0]] }
    [double[]]$seconds = $segs | ForEach-Object { [double]::Parse($_[4], $Inv) }
    $turnRate = ($segs | ForEach-Object { [math]::Abs([double]::Parse($_[3], $Inv)) } | Measure-Object -Maximum).Maximum

    # Window: after the warm-up, counted from when both the pattern and B's view of A exist.
    $t0 = [math]::Max($a.T[$driven[0]], $b.T[0]) + $WarmupSec
    $t1 = $t0 + $MeasureSec
    $num = { param($k) [double]::Parse($cond[$k], $Inv) }
    $r = [TangoMoveSyncAnalysis]::Analyze(
        $a.T, $a.X, $a.Y, $a.Yaw, [int[]]$a.Seg, [int[]]$a.Corr, $a.CorrDist,
        $b.T, $b.Dt, $b.X, $b.Y, $b.Yaw, [int[]]$b.Upd,
        $kind, $seconds, $t0, $t1,
        (& $num 'MaxWalkSpeed'), $turnRate, (& $num 'MaxSmoothUpdateDistance'), (& $num 'NoSmoothUpdateDistance'), 0.5, 0.5)
    @{ Error = $null; Metrics = $r; Conditions = $cond }
}

# --- Run -------------------------------------------------------------------------------------

$rows = @()
$results = [ordered]@{}
$engineConditions = $null
$allMeasured = $true
foreach ($p in $NetEmulation) {
    Write-Host "`n=== $p ===" -ForegroundColor Cyan
    $m = Measure-Profile -ProfileName $p
    if ($m.Error) {
        Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = $p; Reason = $m.Error })
        $allMeasured = $false
        continue
    }
    $r = $m.Metrics
    if (-not $engineConditions) { $engineConditions = $m.Conditions }
    $results[$p] = [ordered]@{
        lagMs = [math]::Round($r['LagMs'], 1); posErrP95Cm = [math]::Round($r['PosErrP95'], 2); posErrMaxCm = [math]::Round($r['PosErrMax'], 2)
        stutterP95CmPerSec = [math]::Round($r['StutterP95'], 2)
        yawLagMs = [math]::Round($r['YawLagMs'], 1); yawStutterP95DegPerSec = [math]::Round($r['YawStutterP95'], 2)
        corrections = $r['Corrections']; correctionsPerMin = [math]::Round($r['CorrPerMin'], 2)
        correctionDistMeanCm = [math]::Round($r['CorrDistMean'], 2); correctionDistMaxCm = [math]::Round($r['CorrDistMax'], 2)
        recvIntervalMs = [math]::Round($r['RecvMs'], 1); frameMs = [math]::Round($r['FrameMs'], 2)
        stops = $r['Stops']; stopErrAt05MaxCm = [math]::Round($r['StopErrMax'], 3); stopErrAt05MeanCm = [math]::Round($r['StopErrMean'], 3)
        settledErrMaxCm = [math]::Round($r['SettledErrMax'], 3); settledYawErrMaxDeg = [math]::Round($r['SettledYawErrMax'], 3)
        teleports = $r['Teleports']; jumpsOverMaxSmooth = $r['JumpsOverMaxSmooth']
    }

    Write-Host ('Measured: {0} stops, {1} corrections, {2} teleports' -f $r['Stops'], $r['Corrections'], $r['Teleports'])

    $rows += [pscustomobject]@{
        Profile       = $p
        'Recv ms'     = '{0:N1}' -f $r['RecvMs']
        'Frame ms'    = '{0:N1}' -f $r['FrameMs']
        'Lag ms'      = '{0:N0}' -f $r['LagMs']
        'PosErr p95'  = '{0:N1}' -f $r['PosErrP95']
        'Stutter p95' = '{0:N1}' -f $r['StutterP95']
        'YawLag ms'   = '{0:N0}' -f $r['YawLagMs']
        'YawStut p95' = '{0:N1}' -f $r['YawStutterP95']
        'Corr/min'    = '{0:N1}' -f $r['CorrPerMin']
        'Corr max cm' = '{0:N1}' -f $r['CorrDistMax']
        'Stop@0.5'    = '{0:N3}' -f $r['StopErrMax']
        'Settled'     = '{0:N3}' -f $r['SettledErrMax']
        'Teleports'   = $r['Teleports']
    }
}

Write-Host ''
$rows | Format-Table -Property * -AutoSize | Out-String -Width 260 | Write-Host
Write-Host "Units: cm, cm/s, deg/s. Logs: $(Split-Path (Get-TangoLogPath -Folder 'MoveSyncTest' -FileName 'x'))"

if ($SaveResult) {
    if (-not $allMeasured) {
        Write-Host 'Not saved: a profile could not be measured, so the result would be incomplete.' -ForegroundColor Red
    }
    else {
        $engine = [ordered]@{}; foreach ($k in $engineConditions.Keys) { if ($k -notin 'EngineVersion', 'Pattern', 'Protocol') { $engine[$k] = $engineConditions[$k] } }
        $profiles = [ordered]@{}; foreach ($p in $NetEmulation) { $profiles[$p] = Get-TangoNetProfileSettings $p }
        $conditions = [ordered]@{
            machine  = Get-TangoMachineConditions
            scenario = [ordered]@{
                logProtocol        = $LogProtocol
                pattern            = $engineConditions.Pattern
                patternFormat      = 'role,right,forward,yawRateDegPerSec,seconds per segment'
                warmupSec          = $WarmupSec
                measureSec         = $MeasureSec
                resolution         = '640x360'
                netEmulationAppliedOn = 'both clients'
            }
            netProfiles = $profiles
            engine   = $engine
        }
        $meta = Get-TangoEvalMetadata -Script 'TestMoveSync.ps1' -EngineVersion $engineConditions.EngineVersion
        $path = Save-TangoEvalResult -Suite 'MoveSync' -Label $Label -Metadata $meta -Conditions $conditions `
            -Results $results
        Write-Host "Saved: $path" -ForegroundColor Green
    }
}
exit ([int](-not $allMeasured))
