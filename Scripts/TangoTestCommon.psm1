<#
    Shared helpers for the Tango launch/test scripts.
    Imported by StartServer.ps1, StartClient.ps1 and the Test*.ps1 scripts.
#>

$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$StagedRoot  = Join-Path $ProjectRoot 'Saved\StagedBuilds'

# Real binaries, not the bootstrap launchers at the staging root: a launcher only spawns the real exe
# as a child, so stopping the launcher would leave the server/client running.
$ServerExe = Join-Path $StagedRoot 'WindowsServer\Tango\Binaries\Win64\TangoServer.exe'
$ClientExe = Join-Path $StagedRoot 'Windows\Tango\Binaries\Win64\Tango.exe'

function Get-TangoExe {
    param([ValidateSet('Server', 'Client')][string]$Role)
    $exe = if ($Role -eq 'Server') { $ServerExe } else { $ClientExe }
    if (-not (Test-Path $exe)) { throw "Missing staged $Role executable: $exe (run BuildCookRun first)" }
    $exe
}

function Get-TangoLogPath {
    <# Absolute log path under Saved\Logs\<Folder>; creates the folder. #>
    param([string]$Folder, [string]$FileName)
    $dir = Join-Path $ProjectRoot "Saved\Logs\$Folder"
    New-Item -ItemType Directory -Force $dir | Out-Null
    Join-Path $dir $FileName
}

function Get-TangoConnectionMarkers {
    <# Log markers in the order the connection progresses. Forbidden markers fail a run if they appear. #>
    param([int]$Port = 7777)
    @{
        ServerListening = "IpNetDriver listening on port $Port"
        ClientWelcomed  = 'Welcomed by server (Level: /Game/Maps/L_Entry'
        ServerJoined    = 'Join succeeded:'
        Forbidden       = @('Failed to spawn Pawn', 'Couldn''t spawn player')
    }
}

function Test-TangoConnection {
    <#
    Judge the connection from the two log texts.
    Returns [pscustomobject]@{ Status = 'Pass' | 'Fail' | 'Pending'; Stage; Reason }.
    #>
    param([string]$ServerLog, [string]$ClientLog, [hashtable]$Markers)

    # A forbidden marker fails the run right away: nothing later can fix a failed pawn spawn.
    foreach ($bad in $Markers.Forbidden) {
        if ($ServerLog.Contains($bad)) {
            return [pscustomobject]@{ Status = 'Fail'; Stage = 'Spawn'; Reason = "Server logged '$bad'" }
        }
    }

    # Walk the stages in connection order; the first missing marker is where we are waiting.
    # .Contains() is a literal match (-match would treat '(' in the markers as regex).
    $stages = @(
        @{ Name = 'ServerListening'; Log = $ServerLog; Marker = $Markers.ServerListening }
        @{ Name = 'ClientWelcomed';  Log = $ClientLog; Marker = $Markers.ClientWelcomed }
        @{ Name = 'ServerJoined';    Log = $ServerLog; Marker = $Markers.ServerJoined }
    )
    foreach ($s in $stages) {
        if (-not $s.Log.Contains($s.Marker)) {
            return [pscustomobject]@{ Status = 'Pending'; Stage = $s.Name; Reason = "missing '$($s.Marker)'" }
        }
    }
    [pscustomobject]@{ Status = 'Pass'; Stage = 'Done'; Reason = 'listening, welcomed and joined markers all present' }
}

function Read-TangoLog {
    param([string]$Path)
    if (Test-Path $Path) { Get-Content $Path -Raw } else { '' }
}

function Wait-TangoJudgment {
    <#
    Polls $Judge (a scriptblock returning a Status/Stage/Reason object) every 500 ms until it is not
    'Pending' or $TimeoutSec elapses. On timeout returns Fail with the stage it was still waiting on.
    #>
    param([scriptblock]$Judge, [int]$TimeoutSec)

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $last = $null
    while ((Get-Date) -lt $deadline) {
        $last = & $Judge
        if ($last.Status -ne 'Pending') { return $last }
        Start-Sleep -Milliseconds 500
    }
    [pscustomobject]@{ Status = 'Fail'; Stage = $last.Stage; Reason = "Timed out after $TimeoutSec s while waiting: $($last.Stage)" }
}

function Stop-TangoProcess {
    param([System.Diagnostics.Process[]]$Process)
    foreach ($p in $Process) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force } }
}

function Write-TangoResult {
    param($Result)
    $color = if ($Result.Status -eq 'Pass') { 'Green' } else { 'Red' }
    Write-Host ("[{0}] stage={1} {2}" -f $Result.Status.ToUpper(), $Result.Stage, $Result.Reason) -ForegroundColor $color
}

# --- Eval results (Evals/<Suite>/<yyyyMMdd-HHmm>_<commit>.json) ------------------------------
# Every saved file has the same top level:
#   schemaVersion  bump when a field is renamed or its meaning changes
#   suite, label   what was measured and why (label groups repeats and marks baselines, e.g. stage2-baseline)
#   metadata       identifies the result: commit, dirty tree, engine version, time, script
#   conditions     variables that change the numbers: machine, scenario, network profiles, engine settings
#   results        the metrics, per profile

$EvalSchemaVersion = 1

function Get-TangoConditionsLine {
    <# Parses the first "<Prefix> Conditions Key=Value ..." line of a log into an ordered hashtable (values as strings). #>
    param([string]$LogText, [string]$Prefix)
    $m = [regex]::Match($LogText, "$Prefix Conditions (?<kv>[^\r\n]+)")
    if (-not $m.Success) { return $null }
    $table = [ordered]@{}
    foreach ($pair in [regex]::Matches($m.Groups['kv'].Value, '(?<k>\w+)=(?<v>\S+)')) { $table[$pair.Groups['k'].Value] = $pair.Groups['v'].Value }
    $table
}

function Get-TangoNetProfileSettings {
    <# The [PacketSimulationProfile.<Name>] keys from Config/DefaultEngine.ini; Off has none. #>
    param([string]$ProfileName)
    $settings = [ordered]@{}
    if ($ProfileName -eq 'Off') { return $settings }
    $inSection = $false
    foreach ($line in Get-Content (Join-Path $ProjectRoot 'Config\DefaultEngine.ini')) {
        if ($line -match '^\[(?<s>[^\]]+)\]') { $inSection = ($Matches.s -eq "PacketSimulationProfile.$ProfileName"); continue }
        if ($inSection -and $line -match '^(?<k>\w+)=(?<v>.+)$') { $settings[$Matches.k] = $Matches.v.Trim() }
    }
    $settings
}

function Get-TangoEvalMetadata {
    <# Identification of a run. EngineVersion comes from the game's own Conditions line. #>
    param([string]$Script, [string]$EngineVersion)
    $commit = (& git -C $ProjectRoot rev-parse --short HEAD 2>$null)
    # Evals/ is left out: results saved earlier in the same session are not code changes.
    $dirty = [bool](& git -C $ProjectRoot status --porcelain -- . ':(exclude)Evals' 2>$null)
    [ordered]@{
        timestamp     = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        commit        = $commit
        dirty         = $dirty
        engineVersion = $EngineVersion
        buildConfig   = 'Development'   # the staged Tango.exe/TangoServer.exe; Shipping would have a -Shipping suffix
        script        = $Script
    }
}

function Get-TangoMachineConditions {
    <# The machine the run used: frame rate (and therefore stutter and update intervals) depends on it. #>
    $cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()
    $memGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
    [ordered]@{
        cpu      = $cpu
        memoryGB = $memGB
        os       = [System.Environment]::OSVersion.VersionString
        topology = 'server + 2 clients on one PC (127.0.0.1)'
    }
}

function Save-TangoEvalResult {
    <# Writes Evals/<Suite>/<yyyyMMdd-HHmm>_<commit>.json and returns the path. Warns when the tree is dirty. #>
    param([string]$Suite, [string]$Label, [System.Collections.IDictionary]$Metadata,
          [System.Collections.IDictionary]$Conditions, $Results)
    if ($Metadata.dirty) {
        Write-Host 'WARNING: uncommitted changes - the commit hash in this result does not fully describe the code.' -ForegroundColor Yellow
    }
    $dir = Join-Path $ProjectRoot "Evals\$Suite"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $path = Join-Path $dir ('{0}_{1}.json' -f (Get-Date).ToString('yyyyMMdd-HHmm'), $Metadata.commit)
    $doc = [ordered]@{
        schemaVersion = $EvalSchemaVersion
        suite         = $Suite
        label         = if ($Label) { $Label } else { 'adhoc' }
        metadata      = $Metadata
        conditions    = $Conditions
        results       = $Results
    }
    $doc | ConvertTo-Json -Depth 10 | Set-Content -Encoding utf8 $path
    $path
}

Export-ModuleMember -Function Get-TangoExe, Get-TangoLogPath, Get-TangoConnectionMarkers, Test-TangoConnection,
    Read-TangoLog, Wait-TangoJudgment, Stop-TangoProcess, Write-TangoResult,
    Get-TangoConditionsLine, Get-TangoNetProfileSettings, Get-TangoEvalMetadata, Get-TangoMachineConditions, Save-TangoEvalResult
