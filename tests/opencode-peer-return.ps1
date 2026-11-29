$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fixtureScript = Join-Path $PSScriptRoot 'fresh-success-fixture.ps1'
$adapter = Join-Path $root 'adapters\opencode\peer-return.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('opencode-peer-return-' + [guid]::NewGuid().ToString('N'))
$fixture = $null
$script:checks = 0
function Check([bool]$condition, [string]$description) { if (-not $condition) { throw "FAIL $description" }; $script:checks++; "PASS $description" }
try {
    $fixture = & $fixtureScript start -Unit | ConvertFrom-Json
    $env:COORD_TEST_PASSWORD = [string]$fixture.fakePassword
    [IO.Directory]::CreateDirectory($temp) | Out-Null
    $recipient = Join-Path $temp 'opencode.json'; $sender = Join-Path $temp 'codex.json'
    @{ schemaVersion=1; harness='opencode'; nativeId=$fixture.workerSession; runtimeId='runtime-opencode-test'; workspace=$fixture.directory; ownership='dedicated-test'; endpoint=$fixture.server; username='mock-user'; passwordEnv='COORD_TEST_PASSWORD' } | ConvertTo-Json | Set-Content -LiteralPath $recipient -NoNewline
    @{ schemaVersion=1; harness='codex'; nativeId='thread-20261031-0001'; runtimeId='runtime-codex-test'; workspace=$fixture.directory; ownership='dedicated-test' } | ConvertTo-Json | Set-Content -LiteralPath $sender -NoNewline
    $receipt = Join-Path $temp 'receipt.json'
    Push-Location $fixture.directory
    try { $result = & $adapter -RecipientBindingPath $recipient -SenderBindingPath $sender -MessageId 'codex-to-opencode-test-001' -CorrelationId 'corr-codex-to-opencode-test-001' -Kind answer -ReplyTo 'oc-to-codex-test-001' -Body 'fixture reply' -ReceiptPath $receipt | ConvertFrom-Json } finally { Pop-Location }
    Check ($result.state -eq 'accepted' -and $result.target.sessionId -eq $fixture.workerSession -and $result.sender.harness -eq 'codex') ('submits only to the bound OpenCode loopback target; state=' + $result.state + '; target=' + $result.target.sessionId + '; detail=' + $result.detail)
    $messages = Invoke-RestMethod -Uri ($fixture.server + '/api/session/' + $fixture.workerSession + '/message?limit=100&directory=' + [uri]::EscapeDataString($fixture.directory)) -Headers @{ Authorization=('Basic '+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('mock-user:test-only'))) } -NoProxy
    Check ((@($messages | ForEach-Object parts | Where-Object { $_.type -eq 'text' -and $_.text -match 'hcoord-peer:codex-to-opencode-test-001' }).Count -eq 1)) 'writes one reconcilable marker to the exact bound session'
    Push-Location $fixture.directory
    try { $duplicate = & $adapter -RecipientBindingPath $recipient -SenderBindingPath $sender -MessageId 'codex-to-opencode-test-001' -CorrelationId 'corr-codex-to-opencode-test-001' -Kind answer -ReplyTo 'oc-to-codex-test-001' -Body 'fixture reply' -ReceiptPath $receipt | ConvertFrom-Json } finally { Pop-Location }
    $markerCount = (Invoke-RestMethod -Uri ($fixture.server + '/test/message-count?session=' + $fixture.workerSession + '&contains=' + [uri]::EscapeDataString('hcoord-peer:codex-to-opencode-test-001')) -NoProxy).count
    Check ($duplicate.state -eq 'accepted-reconciled' -and $markerCount -eq 1) 'reconciles a pre-existing marker without a second POST'
    Push-Location $fixture.directory
    try { $ambiguous = & $adapter -RecipientBindingPath $recipient -SenderBindingPath $sender -MessageId 'codex-to-opencode-test-timeout' -CorrelationId 'corr-codex-to-opencode-test-timeout' -Kind ask -Body 'simulate-timeout' -ReceiptPath $receipt -TimeoutSeconds 1 | ConvertFrom-Json } finally { Pop-Location }
    Check ($ambiguous.state -eq 'accepted-reconciled') 'reconciles a timeout after the mock recorded the marker'
    $invalidEndpoint = Join-Path $temp 'invalid-endpoint.json'
    @{ schemaVersion=1; harness='opencode'; nativeId=$fixture.workerSession; runtimeId='runtime-opencode-test'; workspace=$fixture.directory; ownership='dedicated-test'; endpoint='http://example.com'; passwordEnv='COORD_TEST_PASSWORD' } | ConvertTo-Json | Set-Content -LiteralPath $invalidEndpoint -NoNewline
    $rejected = $false
    Push-Location $fixture.directory
    try { try { $null = & $adapter -RecipientBindingPath $invalidEndpoint -SenderBindingPath $sender -MessageId 'codex-to-opencode-test-002' -CorrelationId 'corr-codex-to-opencode-test-002' -Kind ask -Body 'x' -ReceiptPath $receipt } catch { $rejected = $_.Exception.Message -match 'loopback' } } finally { Pop-Location }
    Check $rejected 'rejects a non-loopback recipient endpoint before send'
    $wrongRecipient = Join-Path $temp 'wrong-recipient.json'
    @{ schemaVersion=1; harness='opencode'; nativeId='ses_wrongrecipient0001'; runtimeId='runtime-opencode-test'; workspace=$fixture.directory; ownership='dedicated-test'; endpoint=$fixture.server; username='mock-user'; passwordEnv='COORD_TEST_PASSWORD' } | ConvertTo-Json | Set-Content -LiteralPath $wrongRecipient -NoNewline
    $wrongRoute = $false
    Push-Location $fixture.directory
    try { try { $null = & $adapter -RecipientBindingPath $wrongRecipient -SenderBindingPath $sender -MessageId 'codex-to-opencode-test-003' -CorrelationId 'corr-codex-to-opencode-test-003' -Kind ask -Body 'x' -ReceiptPath $receipt } catch { $wrongRoute = $_.Exception.Message -match 'not present' } } finally { Pop-Location }
    Check $wrongRoute 'rejects a wrong recipient before POST even at an existing workspace'
    "OpenCode peer return: $script:checks checks passed"
} finally {
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
    if ($fixture) { & $fixtureScript stop -FixtureRoot $fixture.fixtureRoot | Out-Null }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
