# Exercise the production scenario parser and receiver without launching a phone.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../Tools/usb_matrix.ps1')
$matrix = @(Read-LumenScenario (Join-Path $PSScriptRoot '../Tools/Build16.json'))
if (@($matrix | Where-Object stress30 -eq 'true').Count -ne 2) { throw 'Missing stress pair.' }
$script:sessionID = [guid]::NewGuid().ToString().ToUpperInvariant()
$script:sessionDir = Join-Path ([IO.Path]::GetTempPath()) "LumenMatrix-$script:sessionID"
$null = New-Item -ItemType Directory -Path $script:sessionDir
$script:mailbox = "Documents/LRUSB-$script:sessionID"
$script:seq = 1
$script:TimeoutSeconds = 1
$path = Join-Path $script:sessionDir 'test.json'
function Receive-LumenFile {
    param($Remote,$Local,$Expected)
    if (!$Remote.StartsWith("$script:mailbox/")) { throw 'Unexpected mailbox' }
    if ($Remote.EndsWith('.done')) {
        $script:manifest | ConvertTo-Json | Set-Content -LiteralPath $Local -Encoding UTF8
    } else {
        if ($Remote.EndsWith('.heic')) {
            [IO.File]::WriteAllBytes($Local,[byte[]](1,2,3))
        } else { Copy-Item -LiteralPath $script:path -Destination $Local -Force }
        if ($Expected -ne (Get-Item -LiteralPath $Local).Length) { throw 'Truncated report' }
    }
}
try {
    '[{"op":"state"}]' | Set-Content -LiteralPath $path -Encoding UTF8
    $one = @(Read-LumenScenario $path)
    if ($one.Count -ne 1 -or $one[0] -is [array] -or $one[0].op -ne 'state') { throw 'Single scenario entry.' }
    foreach ($invalid in @('{"op":"bogus"}','{"op":"set","debug":"1"}','{"op":"capture","count":"0"}',
                           '{"op":"capture","kill":"true"}','{"op":"set","edr":true}','{"op":"calibrate","covered":"true"}','{"op":"calibrate"}','{"op":"capture","saveToPhotos":"1"}')) {
        ('[' + $invalid + ']') | Set-Content -LiteralPath $path -Encoding UTF8
        $rejected = $false
        try { $null = Read-LumenScenario $path } catch { $rejected = $true }
        if (!$rejected) { throw "Accepted $invalid" }
    }
    foreach ($malformed in '[]','{}','[{}','[[{"op":"state"}]]','[{"op":"state"},[{"op":"state"}]]') {
        $malformed | Set-Content -LiteralPath $path -Encoding UTF8
        $rejected = $false
        try { $null = Read-LumenScenario $path } catch { $rejected = $true }
        if (!$rejected) { throw "Accepted $malformed" }
    }
    foreach ($case in 'valid','stale','incomplete','traversal','corrupt','missing','duplicate') {
        $data = @{op='state'; id=$script:sessionID; sequence=1; state=@{bytes=123}; status='pass'; images=@()}
        if ($case -eq 'stale') { $data.sequence = 2 }
        if ($case -eq 'missing') { $data.images = @(@{file='1-0.heic'}) }
        $data | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $path -Encoding UTF8
        $script:manifest = @{name='1.json';bytes=(Get-Item -LiteralPath $path).Length;sha256=(Get-FileHash $path).Hash}
        if ($case -eq 'corrupt') { $script:manifest.sha256 = 'a'*64 }
        if ($case -eq 'duplicate') { $script:manifest = @($script:manifest,$script:manifest) }
        if ($case -eq 'incomplete') { $script:manifest.bytes++ }
        if ($case -eq 'traversal') { $script:manifest.name = '../1.json' }
        $accepted = $false
        try { $null = Receive-LumenStep 'state'; $accepted = $true } catch { if ($case -eq 'valid') { throw } }
        if ($accepted -ne ($case -eq 'valid')) { throw "Unexpected result for $case" }
    }
    $original = Join-Path $script:sessionDir '1-0.heic'
    [IO.File]::WriteAllBytes($original,[byte[]](1,2,3))
    $digest = (Get-FileHash -LiteralPath $original).Hash
    foreach ($match in @($true,$false)) {
        $pre = if ($match) { $digest } else { 'c'*64 }
        $data.images = @(@{file='1-0.heic';saveToPhotos='true';preImportSHA256=$pre})
        $data.op = 'capture'
        $data | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $path -Encoding UTF8
        $script:manifest = @(@{name='1.json';bytes=(Get-Item -LiteralPath $path).Length;sha256=(Get-FileHash $path).Hash},
                            @{name='1-0.heic';bytes=3;sha256=$digest})
        $accepted = $false
        try { $null = Receive-LumenStep 'capture'; $accepted = $true } catch { if ($match) { throw } }
        if ($accepted -ne $match) { throw 'Wrong pre-import digest verdict.' }
    }
    Write-Output "PASS $($matrix.Count) scenario entries, schema, SHA-256, stale, incomplete, unsafe and missing reports"
} finally {
    foreach ($name in 'test.json','1.json','1.done','1-0.heic') {
        Remove-Item -LiteralPath (Join-Path $script:sessionDir $name) -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $script:sessionDir
}
