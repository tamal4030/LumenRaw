# Offline only. Exercise the real parser, stress classifier and mailbox loop.
$ErrorActionPreference = 'Stop'
$cache = Join-Path $env:TEMP 'lr6tools'
if (Test-Path -LiteralPath (Join-Path $cache 'PSScriptAnalyzer')) {
    $env:PSModulePath = "$cache;$env:PSModulePath"
}
$tools = Join-Path $PSScriptRoot '../Tools'
. (Join-Path $tools 'usb_matrix.ps1')
$steps = @(Read-LumenScenario (Join-Path $tools 'Build17.json'))
if ($steps.Count -lt 200 -or @($steps | Where-Object { $_ -is [array] }).Count) { throw 'Nested scenario.' }
if (@($steps | Where-Object visual).Count -lt 13 -or @($steps | Where-Object stress30 -eq 'true').Count -ne 2 -or
    @($steps | Where-Object expectedFPS -eq '5').Count -ne 6 -or
    @($steps | Where-Object { $_.lens -eq 'wide' -and $_.iso -eq '2500' -and $_.format -eq 'DNG' }).Count -ne 1) {
    throw 'Lost Build 17 coverage.'
}
foreach ($fps in @(5,10)) {
    $report = @{state=@{checkpoint='true';savedFrames=12*$fps};captures=@(@{fps=$fps;currentFPS=$fps;measuredFrames=12*$fps})}
    $step = @{stopAfter='12'}
    if ((Get-LumenInterruptedFrameCount $step $report) -ne 12*$fps) { throw 'Recovery count.' }
    foreach ($invalid in @('saved','slowed','short')) {
        $bad = @{state=$report.state.Clone();captures=@($report.captures[0].Clone())}
        switch ($invalid) {
            'saved' { $bad.state.savedFrames++ }
            'slowed' { $bad.captures[0].currentFPS=2 }
            'short' { $bad.captures[0].measuredFrames-- }
        }
        $rejected = $false
        try { $null = Get-LumenInterruptedFrameCount $step $bad } catch { $rejected = $true }
        if (!$rejected) { throw "Invalid prefix accepted ($invalid)." }
    }
}
$script:trace = @{fullBatchMS=@(150.0)*300;batchThermal=@(0)*300;deliveredFrames=1800;format='420f'
    startThermal=0;checkpointFrames=@(150,1050);checkpointBytes=@(120000000,120000001);fps=30;currentFPS=30;dropped=0;spilledFrames=0;outOfBuffers=0}
foreach ($case in 'flat','one','two','threshold','increasing','limit','spill','short','cadence','drop','buffer','missing','plateau','incomplete','exact','warm') {
    $t = $script:trace.Clone()
    $t.fullBatchMS = $script:trace.fullBatchMS.Clone()
    switch ($case) {
        'one' { $t.fullBatchMS = @(150)*100 + @(156)*50 + @(150)*150 }
        'two' { $t.fullBatchMS = @(150)*100 + @(156)*100 + @(150)*100 }
        'threshold' { $t.fullBatchMS = @(150)*50 + @(155)*250 }
        'increasing' { $t.fullBatchMS = @(150)*50 + @(151)*50 + @(152)*50 + @(153)*50 + @(154)*50 + @(155)*50 }
        'missing' { $t.checkpointFrames = @(150) }
        'plateau' { $t.fullBatchMS = @(150)*50 + @(156)*250 }
        'incomplete' { $t.fullBatchMS = @(150)*299 }
        'exact' { $t.fullBatchMS = @(150)*50 + @(156)*50 + @(155)*200 }
        'warm' { $t.startThermal = 1 }
        'limit' { $t.fullBatchMS[299] = 180 }
        'spill' { $t.spilledFrames = 1 }
        'short' { $t.deliveredFrames = 1799 }
        'cadence' { $t.currentFPS = 15 }
        'drop' { $t.dropped = 1 }
        'buffer' { $t.outOfBuffers = 1 }
    }
    if ((Test-LumenStress $t) -ne ($case -in 'flat','one','threshold','exact')) { throw "Stress case $case" }
}
$script:launches = 0
$script:lenses = @()
function Invoke-LumenLaunch {
    $script:launches++
    $script:sessionID = [guid]::NewGuid().ToString()
    $script:seq = 0
}
function Send-LumenRequest {
    param($Name,$Fields)
    if ($Fields.id -ne $script:sessionID -or !$Name) { throw 'Wrong session.' }
    if ($Fields.lens) { $script:lenses += $Fields.lens }
}
function Receive-LumenStep {
    param($Op)
    return @{op=$Op;status='pass';images=@();state=@{renderedFrames=5;drawableFailures=0}}
}
$cycle = @([pscustomobject]@{op='set';lens='wide'}) +
    @($steps | Where-Object { $_.op -eq 'set' -and $_.lens } | Select-Object -First 2)
Invoke-LumenMatrix $cycle 6>$null
if ($script:launches -ne 1 -or $script:seq -ne 4 -or ($script:lenses -join ',') -ne 'wide,uw,wide') { throw 'Mailbox restarted.' }
# Load a disposable copy of the actual entry point. Replace only the external
# transport and human prompt. No real pymobiledevice3 process can be launched.
function Invoke-SimulatedMobile {
    param([string[]]$Arguments,[int]$Seconds,[switch]$Console)
    if ($Seconds -lt 0 -or $Console) { throw 'Unexpected console.' }
    switch ($Arguments[0]) {
        'developer' {
            $script:mockLaunches++
            if ($Arguments[-1] -cne $script:sessionID) { throw 'Launch ID mismatch.' }
        }
        'mounter' { return }
        'crash' { return }
        'apps' {
            switch ($Arguments[1]) {
                'list' { return '{"com.lumenraw.offline":{}}' }
                'rm' { return }
                'push' {
                    $request = Get-Content -LiteralPath $Arguments[3] -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($request.id -cne $script:sessionID) { throw 'Session mismatch.' }
                    if ($Arguments[4].EndsWith('/ack.in')) {
                        if ($script:mockLaunches -ne 2 -or $script:pending -ne 0) { throw 'Unexpected relaunch or recovery.' }
                        Set-Content -LiteralPath (Join-Path $PSScriptRoot 'ack') -Value 'complete'
                        return
                    }
                    if ([int]$request.sequence -ne $script:seq) { throw 'Sequence mismatch.' }
                    $state = @{bytes=1000;format='HEIC';thermal='nominal';renderedFrames=5;drawableFailures=0}
                    $data = @{op=$request.op;id=$script:sessionID;sequence=$script:seq;state=$state;status='pass';images=@();elapsed=1}
                    if ($request.op -eq 'set' -and $request.format) { $script:format = $request.format }
                    if ($request.op -eq 'set' -and $request.iso) { $script:iso = $request.iso }
                    if ($request.op -eq 'capture') { $state.format = $script:format; $state.iso = $script:iso }
                    $script:payloads = @{}
                    if ($request.kill -eq 'true') {
                        $data.status='checkpoint'
                        $state.checkpoint='true'
                        $state.savedFrames='150'
                        $script:pending=150
                    } elseif ($request.interrupt -eq 'true') {
                        $script:pending=60
                        $state.savedFrames='60'
                        $state.checkpoint='true'
                        $data.captures=@(@{fps=5;currentFPS=5;measuredFrames=60})
                    } elseif ($request.expectBlocked -eq 'true') {
                        $data.status='blocked'
                    } elseif ($request.op -in 'capture','recover') {
                        $count = [Math]::Max(1,[int]$request.count)
                        for ($i=0; $i -lt $count; $i++) {
                            $name = "$script:seq-$i.heic"
                            if ($state.format -eq 'DNG') { $name = "$script:seq-$i.dng" }
                            $data.images += @{file=$name;frames=$script:pending;saveToPhotos='false';dngISO=$script:iso}
                            $script:payloads[$name] = [byte[]](1,2,3)
                        }
                        $script:pending = 0
                    }
                    if ($request.stress30 -eq 'true') { $data.captures = @($trace) }
                    $script:payloads["$script:seq.json"] = $utf8.GetBytes(($data | ConvertTo-Json -Depth 8 -Compress))
                    $sha = [Security.Cryptography.SHA256]::Create()
                    try {
                        $manifest = @(foreach ($name in $script:payloads.Keys) {
                            $bytes = $script:payloads[$name]
                            @{name=$name;bytes=$bytes.Length;sha256=([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-','')}
                        })
                    } finally { $sha.Dispose() }
                    $script:payloads["$script:seq.done"] = $utf8.GetBytes((ConvertTo-Json -InputObject $manifest -Compress))
                }
                'pull' {
                    $name = Split-Path $Arguments[3] -Leaf
                    if ($name -eq 'ready.json') {
                        $bytes = $utf8.GetBytes((@{id=$script:sessionID;build='19'} | ConvertTo-Json))
                    } else { $bytes = $script:payloads[$name] }
                    [IO.File]::WriteAllBytes($Arguments[4],$bytes)
                }
                default { throw 'Unexpected mock request.' }
            }
        }
        default { throw 'No device access in offline checks.' }
    }
}
if ($env:LR_OFFLINE_DIR) {
    $mock = Join-Path $env:LR_OFFLINE_DIR 'Tools'
    $null = New-Item -ItemType Directory -Path $mock
    $entry = Get-Content -LiteralPath (Join-Path $tools 'usb_test.ps1') -Raw -Encoding UTF8
    $start = $entry.IndexOf('function Invoke-MobileCommand {')
    $end = $entry.IndexOf('function Receive-LumenFile {')
    if ($start -lt 0 -or $end -lt $start) { throw 'Unrecognized collector.' }
    $body = (Get-Command Invoke-SimulatedMobile).Definition
    $entry = $entry.Substring(0,$start) + "function Invoke-MobileCommand {$body}" + [Environment]::NewLine + $entry.Substring($end)
    $entry = $entry.Replace('Get-Command pymobiledevice3','Get-Command powershell.exe')
    if ($entry.Contains('Process]::Start') -or $entry.Contains('Get-Command pymobiledevice3')) { throw 'Transport still enabled.' }
    $entry = $entry.Replace('$script:afcOnly = $false','$script:afcOnly = $false; $script:mockLaunches=0; $script:pending=0')
    $entry | Set-Content -LiteralPath (Join-Path $mock 'usb_test.ps1') -Encoding UTF8
    $matrix = Get-Content -LiteralPath (Join-Path $tools 'usb_matrix.ps1') -Raw -Encoding UTF8
    $matrix.Replace('Read-Host','Read-SimulatedAnswer') | Set-Content -LiteralPath (Join-Path $mock 'usb_matrix.ps1') -Encoding UTF8
    Copy-Item -LiteralPath (Join-Path $tools 'Build17.json') -Destination $mock
    function Read-SimulatedAnswer { return 'YES' }
    & (Join-Path $mock 'usb_test.ps1') -Mode full_matrix -OutputRoot (Join-Path $mock 'runs') -TimeoutSeconds 2 6>$null
    if (!(Test-Path -LiteralPath (Join-Path $mock 'ack'))) { throw 'No final acknowledgment.' }
    Write-Output 'PASS full_matrix default scenario, scripted prompts, verified transfers, kill/relaunch and final ACK'
}
foreach ($path in @((Join-Path $tools 'usb_test.ps1'),(Join-Path $tools 'usb_matrix.ps1'),$PSCommandPath,
                    (Join-Path $PSScriptRoot 'MatrixChecks.ps1'),(Join-Path $PSScriptRoot 'CollectorChecks.ps1'))) {
    $findings = @(Invoke-ScriptAnalyzer -Path $path)
    if ($findings.Count) { throw ($findings | Out-String) }
}
Write-Output "PASS PowerShell $($PSVersionTable.PSVersion) $($steps.Count) steps, one mailbox, 16 stress cases, PSScriptAnalyzer clean"
