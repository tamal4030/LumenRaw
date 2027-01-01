# Dot-sourced by usb_test.ps1 after selecting full_matrix. No device access on import.
function Read-LumenScenario {
    param([string]$Path)
    # Capture the pipeline result first. Windows PowerShell 5.1 emits an entire
    # JSON array as one pipeline object, whereas PowerShell 7 enumerates it.
    $json = Get-Content -LiteralPath $Path -Encoding UTF8 -Raw
    if (!$json -or $json -notmatch '^\s*\[\s*\{') { throw 'Expected a scenario array.' }
    $decoded = $json | ConvertFrom-Json -ErrorAction Stop
    $steps = @($decoded)
    if (!$steps.Count) { throw 'Empty scenario.' }
    $keys = @{
        state=''; status=''; meterDark=''; calibrate=''; ettr=''; probe='step'; scope='count'; recover='saveToPhotos'
        set='mode lens resolution ratio format edr look kelvin tint iso shutter ev focus timer style tripod seconds persistence smooth dark physicalND meteors zebras scope'
        capture='count expectedFPS saveToPhotos stopAfter interrupt stress30 bracketCap expectBlocked requireHDR kill'
    }
    $pendingRecovery = $false
    $metered = $false
    foreach ($step in $steps) {
        if ($step -isnot [pscustomobject] -or $step -is [array]) { throw 'Invalid scenario entry.' }
        $names = @($step.PSObject.Properties.Name)
        if ($step.visual -and $names.Count -eq 1 -and $step.visual -is [string]) { $step; continue }
        if ($step.action -and $names.Count -eq 1 -and $step.action -is [string]) { $step; continue }
        if ($step.op -cnotin $keys.Keys -or ($pendingRecovery -and $step.op -cne 'recover')) { throw "Unexpected operation $($step.op)" }
        $allowed = @('op') + $keys[$step.op].Split(' ')
        foreach ($key in $names) {
            $v = $step.$key
            if ($key -cnotin $allowed -or $v -isnot [string] -or !$v -or $v.Length -gt 64) { throw "Invalid field $key" }
            if ($key -in ('edr tripod dark physicalND meteors zebras saveToPhotos interrupt stress30 expectBlocked requireHDR kill'.Split(' ')) -and
                $v -cnotin @('true','false')) { throw "Invalid flag $key" }
        }
        if ($names -contains 'expectedFPS' -and $step.expectedFPS -notin @('1','2','5','10','15','30')) { throw 'Invalid expected FPS.' }
        if ($names -contains 'count' -and $step.count -notmatch '^([1-9]|[1-5][0-9]|60)$') { throw 'Invalid repeat count.' }
        if ($step.op -eq 'calibrate' -and !$metered) { throw 'Run meterDark immediately before calibrate.' }
        $metered = $step.op -eq 'meterDark'
        if ($step.op -eq 'probe' -and $step.step -notmatch '^[0-6]$') { throw 'Invalid probe.' }
        if ($step.interrupt -eq 'true' -and !$step.stopAfter) { throw 'Interrupt requires stopAfter.' }
        $pendingRecovery = $step.kill -eq 'true' -or $step.interrupt -eq 'true'
        $step
    }
    if ($pendingRecovery) { throw 'Missing recovery step.' }
}

function Wait-LumenResult {
    param([string]$Remote,[string]$Path)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            Receive-LumenFile -Remote $Remote -Local $Path
            $json = Get-Content -LiteralPath $Path -Encoding UTF8 -Raw
            if ($Remote.EndsWith('.done') -and $json -match '^\s*\[\s*\[') { throw 'Nested result manifest.' }
            $value = $json | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $value) { throw 'Incomplete JSON.' }
            return $value
        } catch {
            if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw "Timed out waiting for $Remote. $_" }
            Start-Sleep -Milliseconds 700
        }
    } while ($true)
}

function Send-LumenRequest {
    param([string]$Name,[hashtable]$Fields)
    $path = Join-Path $script:sessionDir $Name
    [IO.File]::WriteAllText($path,($Fields | ConvertTo-Json -Compress),$utf8)
    $null = Invoke-MobileCommand -Arguments @('apps','push',$BundleId,$path,"/$script:mailbox/$Name",'--documents')
}

function Invoke-LumenLaunch {
    $script:afcOnly = $true
    $script:sessionID = [guid]::NewGuid().ToString().ToUpperInvariant()
    $script:seq = 0
    $script:mailbox = "Documents/LRUSB-$script:sessionID"
    $script:sessionDir = Join-Path $destination $script:sessionID
    $null = New-Item -ItemType Directory -Path $script:sessionDir
    $null = Invoke-MobileCommand -Arguments @('developer','core-device','launch-application',
        '--kill-existing',$BundleId,'--','--usb-remote',$script:sessionID)
    $ready = Wait-LumenResult "$script:mailbox/ready.json" (Join-Path $script:sessionDir 'ready.json')
    if ($ready.id -cne $script:sessionID -or [int]$ready.build -ne 18) { throw 'Wrong session or build.' }
}

function Receive-LumenStep {
    param([string]$Operation)
    $n = $script:seq
    $decoded = Wait-LumenResult "$script:mailbox/$n.done" (Join-Path $script:sessionDir "$n.done")
    $manifest = @($decoded)
    $seen = @{}
    foreach ($entry in $manifest) {
        if ($entry -is [array]) { throw 'Nested result manifest.' }
        $name = $entry.name
        if ($name -cnotmatch "^$n(\.json|-[0-9]+\.(heic|dng|tiff))$" -or $seen[$name] -or
            $entry.sha256 -notmatch '^[0-9a-f]{64}$' -or [long]$entry.bytes -le 0) { throw 'Invalid manifest.' }
        $seen[$name] = $true
        $path = Join-Path $script:sessionDir $name
        Receive-LumenFile -Remote "$script:mailbox/$name" -Local $path -Expected ([long]$entry.bytes)
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $entry.sha256) { throw "SHA-256 mismatch for $name" }
    }
    if (!$seen["$n.json"]) { throw 'Missing telemetry.' }
    $r = Get-Content -LiteralPath (Join-Path $script:sessionDir "$n.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($r.id -cne $script:sessionID -or $r.sequence -ne $n -or $r.op -cne $Operation -or
        $r.status -cnotin @('pass','fail','blocked','checkpoint') -or !$r.state.bytes -or $r.images.Count -ne $seen.Count-1) {
        throw 'Mismatched report, media or session.'
    }
    foreach ($image in $r.images) {
        if (!$seen[$image.file]) { throw 'Missing media.' }
        if ($image.saveToPhotos -eq 'true') {
            $hash = (Get-FileHash -LiteralPath (Join-Path $script:sessionDir $image.file) -Algorithm SHA256).Hash
            if ($hash -ne $image.preImportSHA256) { throw 'Photos original differs from pre-import bytes.' }
        }
    }
    return $r
}

function Get-LumenInterruptedFrameCount {
    param($Step,$Report)
    if ($Report.captures.Count -ne 1 -or $Report.state.checkpoint -ne 'true') { throw 'Missing interrupted checkpoint.' }
    $trace = $Report.captures[0]
    $fps = [int]$trace.fps
    $seconds = [int]$Step.stopAfter
    if ($seconds -lt 1 -or $seconds -gt 600 -or $fps -notin @(1,2,5,10,15,30) -or
        [int]$trace.currentFPS -ne $fps -or $trace.dropped -or $trace.outOfBuffers -or $trace.spilledFrames) {
        throw 'Invalid interrupted capture cadence.'
    }
    $expected = $seconds * $fps
    if ([int]$Report.state.savedFrames -ne $expected -or [int]$trace.measuredFrames -ne $expected) {
        throw "Expected $expected integrated and checkpointed frames."
    }
    return $expected
}

function Test-LumenStress {
    param($Trace)
    $times = $Trace.fullBatchMS
    if ($times.Count -ne 300 -or $Trace.batchThermal.Count -ne 300 -or
        $Trace.deliveredFrames -ne 1800 -or $Trace.format -ne '420f' -or $Trace.fps -ne 30 -or
        $Trace.currentFPS -ne 30 -or $Trace.startThermal -ne 0 -or $Trace.dropped -or $Trace.spilledFrames -or $Trace.outOfBuffers) { return $false }
    if (($Trace.checkpointFrames -join ',') -ne '150,1050' -or $Trace.checkpointBytes.Count -ne 2) { return $false }
    foreach ($bytes in $Trace.checkpointBytes) {
        if ($bytes -le 128 -or $bytes -ge 195084288) { return $false }
    }
    $means = @(0.0,0.0,0.0,0.0,0.0,0.0)
    for ($i=0; $i -lt 300; $i++) {
        $ms = [double]$times[$i]
        if (!($ms -gt 0 -and $ms -lt 180)) { return $false }
        $means[[int][Math]::Floor($i/50)] += $ms
    }
    $increasing = $true
    $late = $false
    for ($i=1; $i -lt 6; $i++) {
        if ($means[$i] -le $means[$i-1]) { $increasing = $false }
        $over = $means[$i]/50 -gt ($means[0]/50 + 5)
        if ($over -and $late) { return $false }
        $late = $over
    }
    return !$increasing
}

function Invoke-LumenMatrix {
    param([object[]]$Steps)
    Invoke-LumenLaunch
    $failed = 0
    $checkpoint = 0
    foreach ($step in ($Steps + [pscustomobject]@{op='finish'})) {
        if ($step.visual) {
            $answer = Read-Host "[VISIBLE MOTION] $($step.visual) Type YES only if the target moved continuously"
            $observation = [ordered]@{utc=[DateTime]::UtcNow.ToString('o');session=$script:sessionID;sequence=$script:seq;
                check=$step.visual;passed=($answer -eq 'YES')}
            $observation | ConvertTo-Json -Compress | Add-Content -LiteralPath (Join-Path $script:sessionDir 'visual.jsonl') -Encoding UTF8
            if (!$observation.passed) { throw 'Visible motion unconfirmed.' }
            continue
        }
        if ($step.action) {
            $null = Read-Host "[ACTION REQUIRED] $($step.action) Press Enter when ready"
            continue
        }
        $script:seq++
        $fields = @{id=$script:sessionID;sequence=[string]$script:seq}
        foreach ($prop in $step.PSObject.Properties) { $fields[$prop.Name] = $prop.Value }
        if ($step.op -eq 'calibrate') {
            $null = Read-Host '[ACTION REQUIRED] Cover lenses now. Press Enter when ready'
            $fields.covered = 'true'
        }
        Write-Information -InformationAction Continue -MessageData "[$script:seq] $($step | ConvertTo-Json -Compress)"
        Send-LumenRequest "$script:seq.in" $fields
        $r = Receive-LumenStep $step.op
        Write-Information -InformationAction Continue -MessageData "$($r.status)  $($r.elapsed) s  $($r.state.thermal)  $($r.images.Count) originals"
        if ($r.op -in 'status','state') { Write-Information -InformationAction Continue -MessageData ($r.state | ConvertTo-Json -Compress) }
        if ($r.status -eq 'pass' -and $r.op -in 'capture','recover' -and $step.interrupt -ne 'true') {
            $expected = if ($fields.ContainsKey('count')) { [int]$fields.count } else { 1 }
            if ($r.images.Count -ne $expected) { throw 'Unexpected original count.' }
            foreach ($image in $r.images) {
                if (($image.saveToPhotos -eq 'true') -ne ($step.saveToPhotos -eq 'true')) { throw 'Photos target mismatch.' }
            }
            if ($step.stress30 -eq 'true') {
                $trace = $r.captures[0]
                if (!(Test-LumenStress $trace)) { throw 'Stress telemetry failed.' }
            }
        }
        if ($r.status -eq 'pass' -and $r.op -eq 'capture' -and $step.interrupt -eq 'true') {
            $checkpoint = Get-LumenInterruptedFrameCount $step $r
            continue
        }
        if ($r.status -eq 'pass' -and $r.op -eq 'capture' -and $r.state.format -eq 'DNG') {
            foreach ($image in $r.images) {
                if (!$image.dngISO -or ([string]$r.state.iso -ne 'auto' -and [double]$r.state.iso -eq 125 -and [double]$image.dngISO -gt 125) -or ([string]$r.state.iso -ne 'auto' -and [double]$r.state.iso -ge 2000 -and [double]$image.dngISO -lt 2000)) {
                    throw 'Missing or insufficient recorded DNG sensitivity.'
                }
            }
        }
        if ($r.status -eq 'fail') {
            $failed++
            Write-Warning ($r.errors -join ', ')
            if ($r.op -in 'state','status','scope','set','meterDark','calibrate') { throw 'Unsafe to proceed with stale settings.' }
        } elseif ($r.status -eq 'checkpoint') {
            if ($step.kill -ne 'true' -or $r.state.checkpoint -ne 'true') { throw 'Unexpected kill marker.' }
            $checkpoint = [int]$r.state.savedFrames
            if ($checkpoint -ne 150) { throw 'Expected the first 150-frame checkpoint.' }
            $old = $script:mailbox
            Invoke-LumenLaunch
            $null = Invoke-MobileCommand -Arguments @('apps','rm',$BundleId,"/$old",'--documents')
        } elseif ($checkpoint -gt 0) {
            if ($r.op -ne 'recover' -or [int]$r.images[0].frames -ne $checkpoint) { throw 'Wrong recovered prefix.' }
            $checkpoint = 0
        } elseif ($step.expectBlocked -eq 'true' -and $r.status -ne 'blocked') { throw 'Missing daylight block.' }
        if ($r.op -eq 'finish') { Send-LumenRequest 'ack.in' @{id=$script:sessionID} }
    }
    if ($failed -or $checkpoint) { throw "$failed failed steps. Inspect the per-step JSON." }
}
