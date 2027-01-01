# Run offline. Load only the manifest reader from the production script.
$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$path = Join-Path $PSScriptRoot '../Tools/usb_test.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
if ($errors) { throw $errors[0] }
$reader = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Wait-LumenManifest'
},$false)
. ([scriptblock]::Create($reader.Extent.Text))
$script:startedRun = [guid]::NewGuid().ToString()
$destination = Join-Path ([IO.Path]::GetTempPath()) ('LumenCollector-'+$script:startedRun)
$null = New-Item -ItemType Directory -Path $destination
$latest = Join-Path $destination 'latest.json'
$script:TimeoutSeconds = 10
function Receive-LumenFile {
    param($Remote,$Local)
    if ($Remote -ne 'Documents/USBDiagnostics/latest.json') { throw $Remote }
    $script:attempt += 1
    $status = if ($script:attempt -eq 1) { 'running' } else { $script:terminal }
    $result = @{runID=$script:mockID;status=$status;files=@{'report.json'=100}}
    $result | ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath $Local
}
try {
    foreach ($terminal in @('pass','fail')) {
        $script:mockID = $script:startedRun
        $script:attempt = 0
        $m = Wait-LumenManifest -Latest $latest -RunClock ([Diagnostics.Stopwatch]::StartNew())
        $local = Get-Content -Raw -LiteralPath $latest | ConvertFrom-Json
        if ($m.status -ne $terminal -or $local.status -ne $terminal -or $script:attempt -ne 2) {
            throw 'A nonterminal or mismatched manifest was published.'
        }
        Remove-Item -LiteralPath $latest
    }
    $script:attempt = 0
    $script:terminal = 'pass'
    try {
        $null = Wait-LumenManifest -Latest $latest -Finished 'fail' -RunClock ([Diagnostics.Stopwatch]::StartNew())
        throw 'Accepted a conflicting console verdict.'
    } catch {
        if ($_.Exception.Message -notmatch 'disagree') { throw }
    }
    $script:mockID = [guid]::NewGuid().ToString()
    try {
        $null = Wait-LumenManifest -Latest $latest -RunClock ([Diagnostics.Stopwatch]::StartNew())
        throw 'Accepted stale output'
    } catch {
        if ($_.Exception.Message -notmatch 'Refusing to import stale') { throw }
    }
    if (Test-Path -LiteralPath $latest) { throw 'Stale manifest persisted' }
    Write-Output 'PASS offline disconnected console, terminal pass/fail, stale launch rejection'
} finally {
    if (Test-Path -LiteralPath $latest) { Remove-Item -LiteralPath $latest }
    Remove-Item -LiteralPath $destination
}
