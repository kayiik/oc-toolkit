$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$adapter = Join-Path $root 'adapters\codex\peer-queue.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('codex-peer-queue-' + [guid]::NewGuid().ToString('N'))
$script:checks = 0

function Check([bool]$condition, [string]$description) {
    if (-not $condition) { throw "FAIL $description" }
    $script:checks++
    "PASS $description"
}

try {
    [IO.Directory]::CreateDirectory($temp) | Out-Null
    $fake = Join-Path $temp 'fake-codex.cmd'
    $otherWorkspace = Join-Path $temp 'other-workspace'
    [IO.Directory]::CreateDirectory($otherWorkspace) | Out-Null
    $recipientBinding = Join-Path $temp 'recipient.json'
    $senderBinding = Join-Path $temp 'sender.json'
    [IO.File]::WriteAllText($recipientBinding, (@{ schemaVersion = 1; harness = 'codex'; nativeId = 'thread-20261031-0001'; runtimeId = 'runtime-20261031-0001'; workspace = $temp; ownership = 'dedicated-test' } | ConvertTo-Json))
    [IO.File]::WriteAllText($senderBinding, (@{ schemaVersion = 1; harness = 'opencode'; nativeId = 'session-20261031-0001'; runtimeId = 'runtime-20261031-0002'; workspace = $temp; ownership = 'dedicated-test' } | ConvertTo-Json))
    [IO.File]::WriteAllText($fake, '@echo off' + "`r`n" + 'echo %*' + "`r`n" + 'exit /b 7' + "`r`n")
    $workspace = $temp
    $messageId = 'message-20261031-0001'
    $correlationId = 'correlation-20261031-0001'
    $formatted = & $adapter format -Thread 'thread-20261031-0001' -Workspace $workspace -RecipientBindingPath $recipientBinding -SenderBindingPath $senderBinding -MessageId $messageId -CorrelationId $correlationId -Kind ask -Body 'Please confirm the fixture route.' | ConvertFrom-Json
    Check ($formatted.target.harness -eq 'codex' -and $formatted.target.workspace -eq $workspace -and $formatted.target.runtimeId -eq 'runtime-20261031-0001' -and $formatted.sender.nativeId -eq 'session-20261031-0001' -and $formatted.text -match [regex]::Escape("message_id=$messageId")) 'formats a bound Codex target and correlated envelope'
    Check ($formatted.text -notmatch 'dot-main') 'peer envelope does not route through dot'
    $rejected = & $adapter submit -Thread 'thread-20261031-0001' -Workspace $workspace -RecipientBindingPath $recipientBinding -SenderBindingPath $senderBinding -MessageId $messageId -CorrelationId $correlationId -Kind ask -Body 'Please confirm the fixture route.' -CodexPath $fake | ConvertFrom-Json
    Check ($rejected.state -eq 'rejected' -and $rejected.exitCode -eq 7 -and $rejected.detail -match 'queue --thread thread-20261031-0001 --message' -and $rejected.detail -match [regex]::Escape("correlation_id=$correlationId")) 'submits the selected recipient thread with correlation'
    [IO.File]::WriteAllText($fake, '@echo off' + "`r`n" + 'exit /b 0' + "`r`n")
    $submitted = & $adapter submit -Thread 'thread-20261031-0001' -Workspace $workspace -RecipientBindingPath $recipientBinding -SenderBindingPath $senderBinding -MessageId $messageId -CorrelationId $correlationId -Kind ask -Body 'Please confirm the fixture route.' -CodexPath $fake | ConvertFrom-Json
    Check ($submitted.state -eq 'accepted' -and $submitted.exitCode -eq 0 -and $submitted.detail -match 'does not prove') 'queue acceptance is distinct from read or completion'
    $wrongWorkspace = $false
    try { $null = & $adapter format -Thread 'thread-20261031-0001' -Workspace $otherWorkspace -RecipientBindingPath $recipientBinding -SenderBindingPath $senderBinding -MessageId $messageId -CorrelationId $correlationId -Kind ask -Body 'x' } catch { $wrongWorkspace = $_.Exception.Message -match 'Recipient workspace does not match' }
    Check $wrongWorkspace 'rejects an existing workspace outside the recipient binding before queue invocation'
    $wrongThread = $false
    try { $null = & $adapter format -Thread 'thread-20261031-9999' -Workspace $workspace -RecipientBindingPath $recipientBinding -SenderBindingPath $senderBinding -MessageId $messageId -CorrelationId $correlationId -Kind ask -Body 'x' } catch { $wrongThread = $_.Exception.Message -match 'Recipient thread does not match' }
    Check $wrongThread 'rejects a recipient thread outside the dedicated-test binding before queue invocation'
    $badReply = $false
    try { $null = & $adapter format -Thread 'thread-20261031-0001' -Workspace $workspace -RecipientBindingPath $recipientBinding -SenderBindingPath $senderBinding -MessageId $messageId -CorrelationId $correlationId -ReplyTo 'bad' -Kind answer -Body 'x' } catch { $badReply = $_.Exception.Message -match 'ReplyTo' }
    Check $badReply 'rejects an invalid reply correlation before queue invocation'
    "Codex peer queue: $script:checks checks passed"
} finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
