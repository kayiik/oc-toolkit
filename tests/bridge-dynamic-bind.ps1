$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$temp = Join-Path ([IO.Path]::GetTempPath()) ('bridge-dynamic-bind-' + [guid]::NewGuid().ToString('N'))
$work = Join-Path $temp 'work'
$null = New-Item -ItemType Directory -Path $work -Force
$pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
$mock = $null
$oldPassword = $env:MCP_MOCK_PASSWORD
$count = 0
function Check([bool]$Value, [string]$Name) {
    if (-not $Value) { throw "FAIL $Name" }
    $script:count++
    "PASS $Name"
}
try {
    $installed = & (Join-Path $root 'install.ps1') -Scope Project -Target $work | ConvertFrom-Json
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); $port = $listener.LocalEndpoint.Port; $listener.Stop()
    $env:MCP_MOCK_PASSWORD = 'fixture-' + [guid]::NewGuid().ToString('N')
    $psi = [Diagnostics.ProcessStartInfo]::new($pwsh)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($value in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-opencode.ps1'),'-Port',[string]$port,'-Directory',$work,'-SessionId','ses_dynamicfixture0001','-DecoySessionId','ses_dynamicfixture0002')) { $psi.ArgumentList.Add($value) }
    $mock = [Diagnostics.Process]::Start($psi)
    $ready = $false
    for ($i=0; $i -lt 50; $i++) {
        try { $ready = (Invoke-WebRequest "http://127.0.0.1:$port/health" -NoProxy -TimeoutSec 1).StatusCode -eq 200; if ($ready) { break } } catch {}
        Start-Sleep -Milliseconds 100
    }
    Check $ready 'isolated native-shaped metadata server is ready'
    $profile = Join-Path $temp 'bridge.json'
    $template = Get-Content -Raw -LiteralPath (Join-Path $root 'adapters/opencode/source-profile.template.json') | ConvertFrom-Json -AsHashtable -DateKind String
    $template.opencode.url = "http://127.0.0.1:$port"
    $template.opencode.passwordEnv = 'MCP_MOCK_PASSWORD'
    $template.messaging.enabled = $true
    $template.messaging.sourcePolicy = 'all-sessions'
    $template.messaging.sources = @()
    $template.events.stateDirectory = Join-Path $temp 'state'
    [IO.File]::WriteAllText($profile, ($template | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    $before = (Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash
    $registration = $installed.registration
    $bridge = Join-Path $root 'mcp/bridge.ps1'
    $bound = & $bridge bind -Config $profile -Harness opencode -Session ses_dynamicfixture0001 -Directory $work -Registration $registration -Scope Project -Target $work -Apply | ConvertFrom-Json
    Check ($bound.applied -and $bound.sessionMetadataVerified -and -not $bound.sourceEnrollmentChanged) 'all-sessions bind verifies exact native metadata without static enrollment'
    Check ((Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash -ceq $before) 'binding changes no profile, source policy, enrollment or management pins'
    $registrationBefore = (Get-FileHash -LiteralPath $registration -Algorithm SHA256).Hash
    $wrong = $false
    try { $null = & $bridge bind -Config $profile -Harness opencode -Session ses_dynamicfixture0001 -Directory $temp -Registration $registration -Scope Project -Target $work -Apply } catch { $wrong = $true }
    Check ($wrong -and (Get-FileHash -LiteralPath $registration -Algorithm SHA256).Hash -ceq $registrationBefore) 'a mismatched native directory cannot rebind registration'
    $env:MCP_MOCK_PASSWORD = 'wrong-fixture-credential'
    $unauthorized = $false
    try { $null = & $bridge bind -Config $profile -Harness opencode -Session ses_dynamicfixture0001 -Directory $work -Registration $registration -Scope Project -Target $work -Apply } catch { $unauthorized = $true }
    Check ($unauthorized -and (Get-FileHash -LiteralPath $registration -Algorithm SHA256).Hash -ceq $registrationBefore) 'invalid native authentication cannot rebind registration'
    $codexRefused = $false
    try { $null = & $bridge bind -Config $profile -Harness codex -Session '11111111-1111-4111-8111-111111111111' -Directory $work -Registration (Join-Path $temp 'codex.json') -Apply } catch { $codexRefused = $true }
    Check ($codexRefused -and -not (Test-Path -LiteralPath (Join-Path $temp 'codex.json'))) 'all-sessions OpenCode policy does not bypass Codex enrollment'
    "Dynamic native bind: $count checks passed"
} finally {
    $env:MCP_MOCK_PASSWORD = $oldPassword
    if ($mock -and -not $mock.HasExited) { $mock.Kill($true); $null = $mock.WaitForExit(3000) }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
