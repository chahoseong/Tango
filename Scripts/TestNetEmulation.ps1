<#
.SYNOPSIS
    Verifies that client-side network emulation profiles are applied, by measuring RTT, jitter and loss.

.DESCRIPTION
    For each profile: start server + client (StartServer/StartClient), wait for the connection,
    check the profile was applied, skip a warm-up, then average the once-per-second
    `LogTangoNet: NetStats ...` lines written by UTangoNetStatsSubsystem and compare them to the
    expectations below.

    RTT on one PC is not 0 even without emulation (tick/ack timing), so expectations are
    "baseline + added RTT". The baseline is the mean RTT of the Off run, which always runs first.

    Jitter is the engine's UNetConnection::GetAverageJitterInMS(): an EMA (1/16) of
    |delay(n) - delay(n-1)| over packets the CLIENT receives, so only PktIncomingLag* affects it.
    Each incoming packet gets an independent uniform delay in [Min, Max] (width W), which adds
    E|U1 - U2| = W/3. Combined with the Off run's jitter J (independent, symmetric noise), the mean
    lies in [max(W/3, J), W/3 + J] (Jensen / triangle inequality); JitterMargin widens both ends
    because J itself varies between runs. This holds while the server's packet interval (~34 ms)
    exceeds W, so the FIFO reinjection of delayed packets does not hold packets back.

    Connection problems are not diagnosed here: if the connection fails, run TestConnection.ps1.

.EXAMPLE
    ./Scripts/TestNetEmulation.ps1
    ./Scripts/TestNetEmulation.ps1 -NetEmulation Bad -MeasureSec 120
#>
param(
    [ValidateSet('Off', 'Good', 'Average', 'Bad')]
    [string[]]$NetEmulation = @('Off', 'Good', 'Average', 'Bad'),
    [int]$Port = 7777,
    [int]$WarmupSec = 5,
    # ~20 packets/s under Bad -> 60 s gives ~1200 samples, so 5% loss measures within about +-0.6 %p (1 sigma).
    [int]$MeasureSec = 60,
    [int]$ConnectTimeoutSec = 120
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'TangoTestCommon.psm1') -Force

# Expected values per profile. Keep in sync with [PacketSimulationProfile.*] in Config/DefaultEngine.ini.
#   Emu       : configured values as printed by the overlay (proves the profile really is in effect)
#   AddedRtt  : RTT the profile adds on top of the Off baseline (ms), with tolerance RttTol
#   Loss*     : allowed range for the mean loss in EACH direction (percent).
#               Precision depends on packets/s (drops from ~29 to ~20 as the profile gets worse);
#               see the pkt/s column before tightening these ranges or shortening MeasureSec.
#   InLagW    : PktIncomingLagMax - PktIncomingLagMin (ms), the width that produces jitter (see DESCRIPTION)
$Expected = @{
    Off     = @{ Emu = 'Out=0-0 In=0-0 Loss=0/0';         AddedRtt = 0;   RttTol = $null; LossMin = 0; LossMax = 0.5; InLagW = 0 }
    Good    = @{ Emu = 'Out=15-15 In=15-15 Loss=0/0';     AddedRtt = 30;  RttTol = 10;    LossMin = 0; LossMax = 0.5; InLagW = 0 }
    Average = @{ Emu = 'Out=45-55 In=45-55 Loss=1/1';     AddedRtt = 100; RttTol = 10;    LossMin = 0; LossMax = 3;   InLagW = 10 }
    Bad     = @{ Emu = 'Out=88-112 In=88-112 Loss=5/5';   AddedRtt = 200; RttTol = 15;    LossMin = 3; LossMax = 7;   InLagW = 24 }
}
# Off-run jitter ranged 1.6-2.5 ms over three runs on 2026-12-06; the margin covers that run-to-run spread.
$JitterMargin = 1.0

$StatsPattern = 'NetStats Emu=\[(?<emu>[^\]]*)\] RttMs=(?<rtt>[\d.]+) JitterMs=(?<jit>[\d.]+) InLoss=(?<in>[\d.]+) OutLoss=(?<out>[\d.]+) InPps=(?<inpps>\d+) OutPps=(?<outpps>\d+)'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

function Get-NetStatsSamples {
    param([string]$ClientLog)
    foreach ($m in [regex]::Matches($ClientLog, $StatsPattern)) {
        [pscustomobject]@{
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

function Measure-Profile {
    <# Runs one profile and returns the averaged measurement, or a failure reason. #>
    param([string]$ProfileName)

    $serverLog = Get-TangoLogPath -Folder 'EmulationTest' -FileName "Server-$ProfileName.log"
    $clientLog = Get-TangoLogPath -Folder 'EmulationTest' -FileName "Client-$ProfileName.log"
    $markers = Get-TangoConnectionMarkers -Port $Port

    $server = & (Join-Path $PSScriptRoot 'StartServer.ps1') -Port $Port -LogPath $serverLog
    $client = & (Join-Path $PSScriptRoot 'StartClient.ps1') -Address "127.0.0.1:$Port" -NetEmulation $ProfileName -LogPath $clientLog
    try {
        $conn = Wait-TangoJudgment -TimeoutSec $ConnectTimeoutSec -Judge {
            Test-TangoConnection -ServerLog (Read-TangoLog $serverLog) -ClientLog (Read-TangoLog $clientLog) -Markers $markers
        }
        if ($conn.Status -ne 'Pass') {
            return [pscustomobject]@{ Error = "connection failed at $($conn.Stage) - run TestConnection.ps1 for details" }
        }

        $clientText = Read-TangoLog $clientLog
        if (-not $clientText.Contains("Applying EmulationProfile $ProfileName")) {
            return [pscustomobject]@{ Error = "client log has no 'Applying EmulationProfile $ProfileName'" }
        }
        if ($clientText.Contains("EmulationProfile [PacketSimulationProfile.$ProfileName] was not found")) {
            return [pscustomobject]@{ Error = "profile section [PacketSimulationProfile.$ProfileName] not found in the staged config" }
        }

        $needed = $WarmupSec + $MeasureSec
        $wait = Wait-TangoJudgment -TimeoutSec ($needed + 30) -Judge {
            $n = @(Get-NetStatsSamples (Read-TangoLog $clientLog)).Count
            if ($n -ge $needed) { [pscustomobject]@{ Status = 'Pass'; Stage = 'Sampled'; Reason = '' } }
            else { [pscustomobject]@{ Status = 'Pending'; Stage = "Sampling ($n/$needed)"; Reason = '' } }
        }
        if ($wait.Status -ne 'Pass') {
            return [pscustomobject]@{ Error = "$($wait.Reason) - is UTangoNetStatsSubsystem in this build?" }
        }

        $samples = @(Get-NetStatsSamples (Read-TangoLog $clientLog)) | Select-Object -Skip $WarmupSec -First $MeasureSec
        $avg = { param($prop) ($samples | Measure-Object -Property $prop -Average).Average }
        [pscustomobject]@{
            Error   = $null
            Emu     = ($samples | Select-Object -Last 1).Emu
            Rtt     = & $avg 'Rtt'
            Jitter  = & $avg 'Jitter'
            InLoss  = & $avg 'InLoss'
            OutLoss = & $avg 'OutLoss'
            InPps   = & $avg 'InPps'
            OutPps  = & $avg 'OutPps'
        }
    }
    finally {
        Stop-TangoProcess $client, $server
        Start-Sleep -Seconds 2   # let the port close before the next run
    }
}

function Get-JitterRange {
    <# Allowed mean jitter (ms) for a profile, given the Off run's jitter. See DESCRIPTION. #>
    param([string]$ProfileName, [double]$BaselineJitter)
    $added = $Expected[$ProfileName].InLagW / 3.0
    [pscustomobject]@{
        Min = [math]::Max(0, [math]::Max($added, $BaselineJitter) - $JitterMargin)
        Max = $added + $BaselineJitter + $JitterMargin
    }
}

function Test-Measurement {
    <# Compares one measurement to its expectation. Returns a list of failure reasons (empty = pass). #>
    param([string]$ProfileName, $M, [double]$Baseline, [double]$BaselineJitter)

    $e = $Expected[$ProfileName]
    $fails = @()
    if ($ProfileName -ne 'Off') {
        $j = Get-JitterRange -ProfileName $ProfileName -BaselineJitter $BaselineJitter
        if ($M.Jitter -lt $j.Min -or $M.Jitter -gt $j.Max) {
            $fails += ('Jitter {0:N2} not within {1:N2}-{2:N2}' -f $M.Jitter, $j.Min, $j.Max)
        }
    }
    if ($M.Emu -ne $e.Emu) { $fails += "configured '$($M.Emu)' != expected '$($e.Emu)'" }
    if ($null -ne $e.RttTol) {
        $target = $Baseline + $e.AddedRtt
        if ([math]::Abs($M.Rtt - $target) -gt $e.RttTol) {
            $fails += ('RTT {0:N1} not within {1:N1} +- {2}' -f $M.Rtt, $target, $e.RttTol)
        }
    }
    foreach ($dir in 'InLoss', 'OutLoss') {
        $v = $M.$dir
        if ($v -lt $e.LossMin -or $v -gt $e.LossMax) {
            $fails += ('{0} {1:N2}% not within {2}-{3}%' -f $dir, $v, $e.LossMin, $e.LossMax)
        }
    }
    $fails
}

# --- Run -------------------------------------------------------------------------------------

# The baseline comes from the Off run, so Off always runs first.
$profiles = @('Off') + @($NetEmulation | Where-Object { $_ -ne 'Off' })

$baseline = $null
$baselineJitter = $null
$rows = @()
$allPassed = $true

foreach ($p in $profiles) {
    Write-Host "`n=== $p ===" -ForegroundColor Cyan
    $m = Measure-Profile -ProfileName $p
    if ($m.Error) {
        Write-TangoResult ([pscustomobject]@{ Status = 'Fail'; Stage = $p; Reason = $m.Error })
        $allPassed = $false
        if ($p -eq 'Off') { break }   # no baseline -> nothing else can be judged
        continue
    }
    if ($p -eq 'Off') { $baseline = $m.Rtt; $baselineJitter = $m.Jitter }

    $fails = @(Test-Measurement -ProfileName $p -M $m -Baseline $baseline -BaselineJitter $baselineJitter)
    $status = if ($fails.Count -eq 0) { 'Pass' } else { 'Fail' }
    if ($status -eq 'Fail') { $allPassed = $false }
    Write-TangoResult ([pscustomobject]@{ Status = $status; Stage = $p; Reason = ($fails -join '; ') })

    $rows += [pscustomobject]@{
        Profile   = $p
        Result    = $status.ToUpper()
        'RTT ms'  = '{0:N1}' -f $m.Rtt
        'Target'  = if ($p -eq 'Off') { 'baseline' } else { '{0:N1}' -f ($baseline + $Expected[$p].AddedRtt) }
        'Jitter'  = '{0:N2}' -f $m.Jitter
        'Jitter target' = if ($p -eq 'Off') { 'baseline' } else {
            $j = Get-JitterRange -ProfileName $p -BaselineJitter $baselineJitter; '{0:N2}-{1:N2}' -f $j.Min, $j.Max }
        'In loss' = '{0:N2}%' -f $m.InLoss
        'Out loss'= '{0:N2}%' -f $m.OutLoss
        'pkt/s in/out' = '{0:N0}/{1:N0}' -f $m.InPps, $m.OutPps
        Configured = $m.Emu
    }
}

Write-Host ''
$rows | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
Write-Host "Logs: $(Split-Path (Get-TangoLogPath -Folder 'EmulationTest' -FileName 'x'))"
exit ([int](-not $allPassed))
