# Run from Windows PowerShell 5.1 or PowerShell 7 with pymobiledevice3 on PATH.
[CmdletBinding()]
param(
    [ValidateSet('probes','smoke','suite','full_matrix')][string]$Mode = 'suite',
    [string]$Scenario,
    [ValidateRange(1,7200)][int]$TimeoutSeconds = 1500,
    [ValidatePattern('^com\.lumenraw\.[A-Za-z0-9.-]+$')][string]$BundleId,
    [string]$OutputRoot
)
$ErrorActionPreference = 'Stop'
$Mode = $Mode.ToLowerInvariant()
if ($Scenario -and $Mode -ne 'full_matrix') { throw 'Use -Scenario with -Mode full_matrix.' }
if ($Mode -eq 'full_matrix') {
    . (Join-Path $PSScriptRoot 'usb_matrix.ps1')
    if (!$Scenario) { $Scenario = Join-Path $PSScriptRoot 'Build17.json' }
    $steps = @(Read-LumenScenario $Scenario)
}
$cli = (Get-Command pymobiledevice3 -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
if (!$OutputRoot) { $OutputRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'TestResults' }
$destination = Join-Path $OutputRoot (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
$null = New-Item -ItemType Directory -Path $destination
$consoleFile = Join-Path $destination 'console.log'
$ansi = [char]27 + '\[[0-?]*[ -/]*[@-~]'
$utf8 = [System.Text.UTF8Encoding]::new($false)

function Invoke-MobileCommand {
    param([string[]]$Arguments, [int]$Seconds = 120, [switch]$Console)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $cli
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $start.EnvironmentVariables['NO_COLOR'] = '1'
    $start.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    # Arguments are fixed switches, validated identifiers or literal Windows paths.
    $start.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '["\r\n]') { throw 'Invalid command argument.' }
        '"' + $_ + '"'
    }) -join ' '
    $process = [Diagnostics.Process]::Start($start)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $output = [Text.StringBuilder]::new()
    $writer = $null
    $lastOutput = 0.0
    try {
        if ($Console) {
            $writer = [IO.StreamWriter]::new($consoleFile, $false, $utf8)
            $writer.AutoFlush = $true
        }
        $readers = @($process.StandardOutput, $process.StandardError)
        $pending = @($readers[0].ReadLineAsync(), $readers[1].ReadLineAsync())
        while ($null -ne $pending[0] -or $null -ne $pending[1]) {
            if ($clock.Elapsed.TotalSeconds -gt $Seconds) { throw "Timeout after $Seconds seconds running $($Arguments[0])." }
            $progress = $false
            for ($i = 0; $i -lt 2; $i++) {
                if ($null -eq $pending[$i] -or !$pending[$i].IsCompleted) { continue }
                $progress = $true
                $line = $pending[$i].GetAwaiter().GetResult()
                if ($null -eq $line) { $pending[$i] = $null; continue }
                $pending[$i] = $readers[$i].ReadLineAsync()
                $line = $line -replace $ansi, ''
                if ($Console) {
                    $lastOutput = $clock.Elapsed.TotalSeconds
                    $writer.WriteLine($line)
                    Write-Information -InformationAction Continue -MessageData $line
                    if ($line -match '\[USB_TEST_START\] run_id=([0-9a-f-]{36})\s') {
                        $script:startedRun = $Matches[1]
                    }
                    if ($line -match '\[USB_TEST_DONE\] run_id=([0-9a-f-]{36}) status=(pass|fail)\b') {
                        if ($Matches[1] -ne $script:startedRun) { throw 'USB run ID changed during capture.' }
                        return $Matches[2]
                    }
                } else { $null = $output.AppendLine($line) }
            }
            if ($Console -and $script:startedRun -and ($clock.Elapsed.TotalSeconds - $lastOutput) -gt 45) {
                throw 'No console progress for 45 seconds. Checking the on-device manifest.'
            }
            if (!$progress) { Start-Sleep -Milliseconds 25 }
        }
        if (!$process.WaitForExit(3000)) { throw 'The USB client stopped responding.' }
        if ($process.ExitCode -ne 0) { throw "pymobiledevice3 failed ($($process.ExitCode)) $output" }
        if ($Console) { throw 'Console closed before the completion marker.' }
        return $output.ToString()
    } finally {
        if ($writer) { $writer.Dispose() }
        # Disconnect only the local console reader. Leave the iOS app interactive.
        if (!$process.HasExited) {
            if ($PSVersionTable.PSVersion.Major -ge 7) { $process.Kill($true) }
            else { $process.Kill() }
        }
        $process.Dispose()
    }
}

function Receive-LumenFile {
    param([string]$Remote, [string]$Local, [long]$Expected = -1)
    if (!$script:afcOnly) {
        try {
            $null = Invoke-MobileCommand -Arguments @('developer','core-device','read-file','appDataContainer',
                $Remote,'--identifier',$BundleId,'--output',$Local) -Seconds 180
            if (!(Test-Path -LiteralPath $Local -PathType Leaf) -or
                ($Expected -ge 0 -and (Get-Item -LiteralPath $Local).Length -ne $Expected)) { throw 'Incomplete file.' }
            return
        } catch {
            Write-Warning "CoreDevice transfer unavailable. Switching to House Arrest over AFC. $_"
            $script:afcOnly = $true
        }
    }
    # apps pull uses HouseArrestService.create(..., documents_only=True).
    $null = Invoke-MobileCommand -Arguments @('apps','pull',$BundleId,('/' + $Remote),$Local,'--documents') -Seconds 180
    if ($Expected -ge 0 -and (Get-Item -LiteralPath $Local).Length -ne $Expected) { throw "Incomplete file $Remote" }
}

function Wait-LumenManifest {
    param([string]$Latest, [string]$Finished, [Diagnostics.Stopwatch]$RunClock)
    # The app publishes report and file lengths before atomically replacing
    # latest.json. Never snapshot a running manifest or import a previous run.
    $probe = Join-Path $destination 'manifest.pending'
    try {
        do {
            $manifest = $null
            try {
                Receive-LumenFile -Remote 'Documents/USBDiagnostics/latest.json' -Local $probe
                $manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath $probe | ConvertFrom-Json
            } catch { Write-Warning "Retrying manifest transfer. $_" }
            if ($manifest) {
                if ($manifest.runID -ne $script:startedRun -or $manifest.runID -notmatch '^[0-9a-f-]{36}$') {
                    throw 'Refusing to import stale USB results.'
                }
                if ($manifest.status -in @('pass','fail')) {
                    if ($finished -and $finished -ne $manifest.status) { throw 'Console and manifest disagree.' }
                    $finished = $manifest.status
                    Move-Item -LiteralPath $probe -Destination $latest
                    break
                }
                if ($manifest.status -ne 'running') { throw 'Invalid diagnostic status.' }
            }
            if ($runClock.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw 'No terminal manifest before timeout.' }
            if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe }
            Start-Sleep -Seconds 3
        } while ($true)
    } finally {
        if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe }
    }
    return $manifest
}

$script:afcOnly = $false
$script:startedRun = $null
$installed = Invoke-MobileCommand -Arguments @('apps','list','--type','User')
$ids = @([regex]::Matches($installed, '(?i)"(com\.lumenraw\.[A-Za-z0-9.-]+)"\s*:') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
if (!$BundleId) {
    if ($ids.Count -ne 1) { throw "Expected one LumenRaw installation. Found $($ids -join ', '). Specify -BundleId if needed." }
    $BundleId = $ids[0]
} elseif ($ids -notcontains $BundleId) { throw "App $BundleId was not found." }

Write-Information -InformationAction Continue -MessageData "LumenRaw $Mode on $BundleId"
Write-Information -InformationAction Continue -MessageData "Local results in $destination"
$null = Invoke-MobileCommand -Arguments @('mounter','auto-mount') -Seconds 300
$finished = $null
$runClock = [Diagnostics.Stopwatch]::StartNew()
try {
    if ($Mode -eq 'full_matrix') {
        Invoke-LumenMatrix $steps
        return
    }
    try {
        $finished = Invoke-MobileCommand -Arguments @('developer','core-device','launch-application',
            '--kill-existing',$BundleId,'--console','--',"--usb-$Mode") -Console -Seconds $TimeoutSeconds
    } catch {
        if (!$script:startedRun) { throw }
        Write-Warning "$_ Waiting for the final on-device manifest."
    }
    $latest = Join-Path $destination 'latest.json'
    $manifest = Wait-LumenManifest -Latest $latest -Finished $finished -RunClock $runClock
    $finished = $manifest.status
    $null = New-Item -ItemType Directory -Path (Join-Path $destination 'images')
    $failed = @()
    foreach ($entry in ($manifest.files.PSObject.Properties | Sort-Object { $_.Value })) {
        $path = $entry.Name
        if ($path -notmatch '^(report\.json|probes\.json|session\.log|images/[a-z0-9_-]+\.(json|png|jpg|heic|tiff|dng))$') {
            throw "Unexpected diagnostics path $path"
        }
        $expected = [long]$entry.Value
        try {
            Receive-LumenFile -Remote "Documents/USBDiagnostics/$script:startedRun/$path" -Local (Join-Path $destination $path) -Expected $expected
        } catch { $failed += $path; Write-Warning "$_" }
    }
    $report = Get-Content -LiteralPath (Join-Path $destination 'report.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($report.runID -ne $script:startedRun -or $report.status -ne $finished) { throw 'Report does not match this launch.' }
    $report.steps | Select-Object name,status,@{n='Sec';e={[math]::Round($_.seconds,2)}},frames,
        @{n='Drops';e={$_.capture.dropped}},@{n='Buffers';e={$_.capture.outOfBuffers}},
        @{n='GPU p95 ms';e={
            if ($_.capture.fullBatchMS) {
                $times = @($_.capture.fullBatchMS | Sort-Object)
                [math]::Round($times[[int][math]::Ceiling($times.Count*0.95)-1],2)
            }
        }},
        @{n='Peak P3';e={if ($_.linearP3) { [math]::Round(($_.linearP3.maximum | Measure-Object -Maximum).Maximum,4) }}},
        @{n='Peak MiB';e={[math]::Round($_.peakFootprintMB/1.048576,1)}} | Format-Table -AutoSize
    foreach ($path in @('probes.json','report.json','session.log','images')) { Write-Information -InformationAction Continue -MessageData (Join-Path $destination $path) }
    foreach ($step in $report.steps) {
        foreach ($warning in $step.warnings) { Write-Warning "$($step.name) | $warning" }
    }
    foreach ($issue in $report.errors) { Write-Warning $issue }
    if ($failed.Count) { throw "Incomplete transfers $($failed -join ', ')" }
    if ($finished -ne 'pass' -or $report.status -ne 'pass') { throw 'Diagnostics incomplete or failed. Review the local report.' }
} finally {
    try {
        $crashes = Join-Path $destination 'crashes'
        $null = New-Item -ItemType Directory -Path $crashes -Force
        $null = Invoke-MobileCommand -Arguments @('crash','pull',$crashes,'--match','(?i)^LumenRaw.*')
    } catch { Write-Warning "Crash log retrieval failed. $_" }
}
