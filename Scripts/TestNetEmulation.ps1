<#
.SYNOPSIS
    Verifies that client-side network emulation profiles are applied, by measuring RTT, jitter and loss.

.DESCRIPTION
    One server and one client run the whole test in a single connection. The client switches the
    emulation profile on a timetable (tango.Net.EmulationSchedule, UTangoNetStatsSubsystem):

        Off, Good, Off, Average, Off, Bad, Off, Good, ...   (Rounds times, SegmentSec each)

    so every profile segment sits between two Off segments measured moments before and after it,
    under the same server and client state. What a profile adds is judged against those neighbours;
    slow changes in performance (server tick rate, client frame rate) affect both alike and cancel.
    The first SettleSec of every segment is dropped: packets queued before a switch still carry the
    old delay, and the engine's stats lag behind (loss is a 3 s average, RTT a 1 s average).
    Samples are the once-per-second `LogTangoNet: NetStats ... Seg=<n>` lines.

    RTT: expected = mean RTT of the neighbouring Off segments + configured added RTT + frame wait.
    Frame wait: the engine holds delayed packets and releases them only once per client frame
    (outgoing in UNetConnection::UpdateDelayedPackets from Tick, incoming in ReinjectDelayedPackets
    from PostTickDispatch). A packet enters the delay queue on a frame, so with delay D and frame
    time F it leaves ceil(D/F) frames later, i.e. ceil(D/F)*F - D ms late, in each direction.
    The expected RTT adds E[ceil(D/F)*F - D] for both directions, D uniform over the profile's
    range and F the client's mean frame time in that segment (from the log lines' frame counter).
    Checked on 2026-12-06: Good/Average at ~150 fps and Good at 60 fps (t.MaxFPS) match within
    0.7 ms. Bad measures consistently above the model (+1.4 to +3.4 ms over six runs); the cause is
    unknown (possibly loss inflating the ack-based RTT samples, as the gap grows with loss) and it
    is left inside RttTol.

    Jitter is the engine's UNetConnection::GetAverageJitterInMS(): an EMA (1/16) of
    |delay(n) - delay(n-1)| over packets the CLIENT receives, so only PktIncomingLag* affects it.
    Each incoming packet gets an independent uniform delay in [Min, Max] (width W), which adds
    E|U1 - U2| = W/3. Combined with the neighbouring Off segments' jitter J (independent, symmetric
    noise), the mean lies in [max(W/3, J), W/3 + J] (Jensen / triangle inequality); JitterMargin
    widens both ends. This holds while the server's packet interval (~34 ms) exceeds W, so the FIFO
    reinjection of delayed packets does not hold packets back.

    Loss is judged on all of a profile's segments together.

    Tolerances are set from measurement noise (see $Expected). Avoid heavy work on the PC and do not
    use it while the test runs. On a failure, look at Off drift and the server's pkt/s first: a
    large drift or a server below ~29 pkt/s points at the machine, not the emulation.

    Connection problems are not diagnosed here: if the connection fails, run TestConnection.ps1.

.EXAMPLE
    ./Scripts/TestNetEmulation.ps1
    ./Scripts/TestNetEmulation.ps1 -NetEmulation Bad -Rounds 6
#>
param(
    [ValidateSet('Good', 'Average', 'Bad')]
    [string[]]$NetEmulation = @('Good', 'Average', 'Bad'),
    # Segments per profile. 4 x (15 - 4) s = 44 s of samples per profile: ~1270 packets per direction
    # under Bad, so 5% loss measures within about +-0.6 %p (1 sigma).
    [int]$Rounds = 4,
    [int]$SegmentSec = 15,
    [int]$SettleSec = 4,
    [int]$Port = 7777,
    [int]$ConnectTimeoutSec = 120
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'TangoTestCommon.psm1') -Force

# Expected values per profile. Keep in sync with [PacketSimulationProfile.*] in Config/DefaultEngine.ini.
#   Emu       : configured values as printed by the overlay (proves the profile really is in effect)
#   AddedRtt  : RTT the profile adds on top of the neighbouring Off segments (ms), with tolerance RttTol
#   Loss*     : allowed range for the mean loss in EACH direction (percent)
#   OutLag/InLag : [Min, Max] delay per direction (ms) = PktLagMin/Max and PktIncomingLagMin/Max;
#               used for the frame wait (RTT) and, for InLag, the width that produces jitter
#
# How the tolerances were set (2026-12-10, six runs of this script: 2026-12-06 and five on 2026-12-10,
# all with the server at 29 pkt/s, Off drift <= 0.8 ms, client frame 6.4-6.7 ms):
#   RttTol  : |mean deviation| + 3 x run-to-run standard deviation, rounded up to 0.5 ms, at least 2 ms.
#             Measured: Good -0.23 +- 0.14, Average +0.12 +- 0.42, Bad +2.52 +- 0.82 ms.
#             Computed: Good 0.6, Average 1.4, Bad 5.0 ms. The 2 ms floor is a judgement, not a
#             statistic: six runs are few, and at another frame rate the frame wait model was off by
#             up to 0.7 ms (Good at 60 fps).
#   Loss*   : configured loss +- 3 binomial standard errors over 44 s of incoming packets (29 pkt/s,
#             ~1276 packets; the outgoing direction has more packets, so it is covered too):
#             1% -> 0.16-1.84, 5% -> 3.17-6.83. Good/Off allow up to 0.5% for none configured.
#             This excludes 0% for Average, so loss that is not applied fails.
$Expected = @{
    Off     = @{ Emu = 'Out=0-0 In=0-0 Loss=0/0';       AddedRtt = 0;   RttTol = $null; LossMin = 0;   LossMax = 0.5; OutLag = 0, 0;    InLag = 0, 0 }
    Good    = @{ Emu = 'Out=15-15 In=15-15 Loss=0/0';   AddedRtt = 30;  RttTol = 2;     LossMin = 0;   LossMax = 0.5; OutLag = 15, 15;  InLag = 15, 15 }
    Average = @{ Emu = 'Out=45-55 In=45-55 Loss=1/1';   AddedRtt = 100; RttTol = 2;     LossMin = 0.2; LossMax = 1.8; OutLag = 45, 55;  InLag = 45, 55 }
    Bad     = @{ Emu = 'Out=88-112 In=88-112 Loss=5/5'; AddedRtt = 200; RttTol = 5;     LossMin = 3.2; LossMax = 6.8; OutLag = 88, 112; InLag = 88, 112 }
}
# Off jitter ranged 1.6-2.5 ms over separate runs on 2026-12-06; the margin covers that spread.
$JitterMargin = 1.0

# Log line prefix "[yyyy.MM.dd-HH.mm.ss:fff][frame % 1000]" gives time and the client's frame counter.
$Prefix = '\[(?<ts>[\d.:-]+)\]\[ *(?<frame>\d+)\]LogTangoNet: '
$StatsPattern = $Prefix + 'NetStats Emu=\[(?<emu>[^\]]*)\] RttMs=(?<rtt>[\d.]+) JitterMs=(?<jit>[\d.]+) InLoss=(?<in>[\d.]+) OutLoss=(?<out>[\d.]+) InPps=(?<inpps>\d+) OutPps=(?<outpps>\d+) Seg=(?<seg>-?\d+)'
$SegmentPattern = $Prefix + 'NetEmuSchedule Seg=(?<seg>\d+) Profile=(?<profile>\w+)'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

function ConvertTo-LogTime([string]$Text) { [datetime]::ParseExact($Text, 'yyyy.MM.dd-HH.mm.ss:fff', $Inv) }

function Get-NetStatsSamples {
    param([string]$ClientLog)
    foreach ($m in [regex]::Matches($ClientLog, $StatsPattern)) {
        [pscustomobject]@{
            Time    = ConvertTo-LogTime $m.Groups['ts'].Value
            Frame   = [int]$m.Groups['frame'].Value
            Seg     = [int]$m.Groups['seg'].Value
            Emu     = $m.Groups['emu'].Value
            Rtt     = [double]::Parse($m.Groups['rtt'].Value, $Inv)
            Jitter  = [double]::Parse($m.Groups['jit'].Value, $Inv)
            InLoss  = [double]::Parse($m.Groups['in'].Value, $Inv)
            OutLoss = [double]::Parse($m.Groups['out'].Value, $Inv)
            InPps   = [int]$m.Groups['inpps'].Value
            OutPps  = [int]$m.Groups['outpps'].Value
        }
    }
}

function Get-FrameWait {
    <# Mean of ceil(D/F)*F - D (ms) for D uniform in [Min, Max] and frame time F. See DESCRIPTION. #>
    param([double[]]$Lag, [double]$FrameMs)
    $lo = $Lag[0]; $hi = $Lag[1]
    if ($hi -le 0) { return 0.0 }
    $n = if ($hi -gt $lo) { 1000 } else { 1 }
    $sum = 0.0
    for ($i = 0; $i -lt $n; $i++) {
        $d = $lo + ($hi - $lo) * ($i + 0.5) / $n
        $sum += [math]::Ceiling($d / $FrameMs) * $FrameMs - $d
    }
    $sum / $n
}

function Get-JitterRange {
    <# Allowed mean jitter (ms) for a profile, given the neighbouring Off jitter. See DESCRIPTION. #>
    param([string]$ProfileName, [double]$BaselineJitter)
    $inLag = $Expected[$ProfileName].InLag
    $added = ($inLag[1] - $inLag[0]) / 3.0
    [pscustomobject]@{
        # 0.0, not 0: with an int literal PowerShell picks Math.Max(int, int) and rounds the bound.
        Min = [math]::Max(0.0, [math]::Max($added, $BaselineJitter) - $JitterMargin)
        Max = $added + $BaselineJitter + $JitterMargin
    }
}

function Measure-Segments {
    <# Averages the settled samples of every segment. Returns one object per segment, in order. #>
    param([string]$ClientLog, [string[]]$Schedule)

    $starts = @{}
    foreach ($m in [regex]::Matches($ClientLog, $SegmentPattern)) {
        $starts[[int]$m.Groups['seg'].Value] = [pscustomobject]@{
            Time = ConvertTo-LogTime $m.Groups['ts'].Value; Profile = $m.Groups['profile'].Value }
    }
    $all = @(Get-NetStatsSamples $ClientLog)

    for ($s = 0; $s -lt $Schedule.Count; $s++) {
        if (-not $starts.ContainsKey($s)) { throw "no 'NetEmuSchedule Seg=$s' line in the client log" }
        if ($starts[$s].Profile -ne $Schedule[$s]) { throw "segment $s ran '$($starts[$s].Profile)', expected '$($Schedule[$s])'" }
        $from = $starts[$s].Time.AddSeconds($SettleSec)
        $samples = @($all | Where-Object { $_.Seg -eq $s -and $_.Time -ge $from })
        if ($samples.Count -lt ($SegmentSec - $SettleSec - 2)) {
            throw "segment $s ($($Schedule[$s])) has only $($samples.Count) settled samples"
        }
        $frames = 0
        for ($i = 1; $i -lt $samples.Count; $i++) { $frames += ($samples[$i].Frame - $samples[$i - 1].Frame + 1000) % 1000 }
        $avg = { param($prop) ($samples | Measure-Object -Property $prop -Average).Average }
        [pscustomobject]@{
            Index   = $s
            Profile = $Schedule[$s]
            Samples = $samples
            Emus    = @($samples.Emu | Sort-Object -Unique)
            FrameMs = ($samples[-1].Time - $samples[0].Time).TotalMilliseconds / $frames
            Rtt     = & $avg 'Rtt'
            Jitter  = & $avg 'Jitter'
            InPps   = & $avg 'InPps'
            OutPps  = & $avg 'OutPps'
        }
    }
}

function Test-Profile {
    <# Judges one profile from its segments and their Off neighbours. Returns the row for the table. #>
    param([string]$ProfileName, [object[]]$Segments)

    $e = $Expected[$ProfileName]
    $mine = @($Segments | Where-Object { $_.Profile -eq $ProfileName })
    $fails = @()

    foreach ($seg in $mine) {
        if ($seg.Emus.Count -ne 1 -or $seg.Emus[0] -ne $e.Emu) {
            $fails += "segment $($seg.Index) configured '$($seg.Emus -join '|')' != expected '$($e.Emu)'"
        }
    }

    $samples = @($mine | ForEach-Object { $_.Samples })
    $inLoss = ($samples | Measure-Object InLoss -Average).Average
    $outLoss = ($samples | Measure-Object OutLoss -Average).Average
    foreach ($pair in @(@('InLoss', $inLoss), @('OutLoss', $outLoss))) {
        if ($pair[1] -lt $e.LossMin -or $pair[1] -gt $e.LossMax) {
            $fails += ('{0} {1:N2}% not within {2}-{3}%' -f $pair[0], $pair[1], $e.LossMin, $e.LossMax)
        }
    }

    $row = [ordered]@{ Profile = $ProfileName; Result = '' }
    if ($ProfileName -eq 'Off') {
        $row['RTT ms'] = '{0:N1}' -f ($mine | Measure-Object Rtt -Average).Average
        $row['Target'] = 'neighbour'; $row['Dev ms'] = ''; $row['Per round'] = ''
        $row['Off drift'] = ''
        $row['Frame ms'] = '{0:N2}' -f ($mine | Measure-Object FrameMs -Average).Average
        $row['Jitter'] = '{0:N2}' -f ($mine | Measure-Object Jitter -Average).Average
        $row['Jitter target'] = 'neighbour'
    }
    else {
        $devs = @(); $targets = @(); $jit = @(); $baseJit = @(); $drift = 0.0
        foreach ($seg in $mine) {
            $before = $Segments[$seg.Index - 1]; $after = $Segments[$seg.Index + 1]
            $base = ($before.Rtt + $after.Rtt) / 2
            $target = $base + $e.AddedRtt + (Get-FrameWait $e.OutLag $seg.FrameMs) + (Get-FrameWait $e.InLag $seg.FrameMs)
            $targets += $target; $devs += $seg.Rtt - $target
            $jit += $seg.Jitter; $baseJit += ($before.Jitter + $after.Jitter) / 2
            $drift = [math]::Max($drift, [math]::Abs($after.Rtt - $before.Rtt))
        }
        $dev = ($devs | Measure-Object -Average).Average
        if ([math]::Abs($dev) -gt $e.RttTol) {
            $fails += ('RTT deviation {0:N1} ms not within +-{1}' -f $dev, $e.RttTol)
        }
        $jm = ($jit | Measure-Object -Average).Average
        $jr = Get-JitterRange -ProfileName $ProfileName -BaselineJitter ($baseJit | Measure-Object -Average).Average
        if ($jm -lt $jr.Min -or $jm -gt $jr.Max) {
            $fails += ('Jitter {0:N2} not within {1:N2}-{2:N2}' -f $jm, $jr.Min, $jr.Max)
        }
        $row['RTT ms'] = '{0:N1}' -f ($mine | Measure-Object Rtt -Average).Average
        $row['Target'] = '{0:N1}' -f ($targets | Measure-Object -Average).Average
        $row['Dev ms'] = '{0:+0.0;-0.0}' -f $dev
        $row['Per round'] = ($devs | ForEach-Object { '{0:+0.0;-0.0}' -f $_ }) -join ' '
        $row['Off drift'] = '{0:N1}' -f $drift
        $row['Frame ms'] = '{0:N2}' -f ($mine | Measure-Object FrameMs -Average).Average
        $row['Jitter'] = '{0:N2}' -f $jm
        $row['Jitter target'] = '{0:N2}-{1:N2}' -f $jr.Min, $jr.Max
    }
    $row['In loss'] = '{0:N2}%' -f $inLoss
    $row['Out loss'] = '{0:N2}%' -f $outLoss
    $row['pkt/s in/out'] = '{0:N0}/{1:N0}' -f ($mine | Measure-Object InPps -Average).Average, ($mine | Measure-Object OutPps -Average).Average

    $status = if ($fails.Count -eq 0) { 'Pass' } else { 'Fail' }
    $row['Result'] = $status.ToUpper()
    [pscustomobject]@{ Status = $status; Reason = ($fails -join '; '); Row = [pscustomobject]$row }
}

# --- Run -------------------------------------------------------------------------------------

$schedule = @('Off')
for ($r = 0; $r -lt $Rounds; $r++) { foreach ($p in $NetEmulation) { $schedule += $p, 'Off' } }
$totalSec = $schedule.Count * $SegmentSec
Write-Host ("Schedule: {0} segments x {1} s = {2:N1} min ({3})" -f $schedule.Count, $SegmentSec, ($totalSec / 60), ($schedule -join ' '))

$serverLog = Get-TangoLogPath -Folder 'EmulationTest' -FileName 'Server.log'
$clientLog = Get-TangoLogPath -Folder 'EmulationTest' -FileName 'Client.log'
$markers = Get-TangoConnectionMarkers -Port $Port

$server = & (Join-Path $PSScriptRoot 'StartServer.ps1') -Port $Port -LogPath $serverLog
$client = & (Join-Path $PSScriptRoot 'StartClient.ps1') -Address "127.0.0.1:$Port" -LogPath $clientLog `
    -ExecCmds @("tango.Net.EmulationSchedule $SegmentSec $($schedule -join ' ')")
try {
    $conn = Wait-TangoJudgment -TimeoutSec $ConnectTimeoutSec -Judge {
        Test-TangoConnection -ServerLog (Read-TangoLog $serverLog) -ClientLog (Read-TangoLog $clientLog) -Markers $markers
    }
    if ($conn.Status -ne 'Pass') {
        Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = $conn.Stage; Reason = "connection failed - run TestConnection.ps1 for details" })
        exit 1
    }
    if (-not (Read-TangoLog $clientLog).Contains('NetEmuSchedule Start')) {
        Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = 'Schedule'; Reason = "no 'NetEmuSchedule Start' - is tango.Net.EmulationSchedule in this build?" })
        exit 1
    }
    $done = Wait-TangoJudgment -TimeoutSec ($totalSec + 60) -Judge {
        $text = Read-TangoLog $clientLog
        if ($text.Contains('NetEmuSchedule Done')) { return [pscustomobject]@{ Status = 'Pass'; Stage = 'Done'; Reason = '' } }
        $seg = [regex]::Matches($text, $SegmentPattern).Count
        [pscustomobject]@{ Status = 'Pending'; Stage = "Segment $seg/$($schedule.Count)"; Reason = '' }
    }
    if ($done.Status -ne 'Pass') {
        Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = 'Schedule'; Reason = $done.Reason })
        exit 1
    }
}
finally {
    Stop-TangoProcess $client, $server
}

try {
    $segments = @(Measure-Segments -ClientLog (Read-TangoLog $clientLog) -Schedule $schedule)
}
catch {
    Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = 'Samples'; Reason = $_.Exception.Message })
    exit 1
}

$allPassed = $true
$rows = @()
foreach ($p in @('Off') + $NetEmulation) {
    $result = Test-Profile -ProfileName $p -Segments $segments
    if ($result.Status -ne 'Pass') { $allPassed = $false }
    Write-TangoResult ([pscustomobject]@{ Status = $result.Status; Stage = $p; Reason = $result.Reason })
    $rows += $result.Row
}

Write-Host ''
# -Property *: without it Format-Table shows only the first 10 columns.
$rows | Format-Table -Property * -AutoSize | Out-String -Width 260 | Write-Host
Write-Host "Dev ms: measured - target, averaged over rounds (Per round lists each). Off drift: largest RTT change between the two Off neighbours of a segment."
Write-Host "Logs: $serverLog"
Write-Host "      $clientLog"
exit ([int](-not $allPassed))
