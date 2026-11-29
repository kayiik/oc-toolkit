[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('format', 'submit')][string]$Action,
    [Parameter(Mandatory)][string]$Thread,
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory)][string]$RecipientBindingPath,
    [Parameter(Mandatory)][string]$SenderBindingPath,
    [Parameter(Mandatory)][string]$MessageId,
    [Parameter(Mandatory)][string]$CorrelationId,
    [Parameter(Mandatory)][ValidateSet('ask', 'answer')][string]$Kind,
    [Parameter(Mandatory)][string]$Body,
    [string]$ReplyTo,
    [string]$CodexPath = 'codex'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-Identifier {
    param([string]$Value, [string]$Name)
    if ($Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$') {
        throw "$Name must be 8-128 characters of letters, digits, dot, underscore, colon, or hyphen."
    }
}

function Read-TestSessionBinding {
    param([string]$Path, [string]$ExpectedHarness, [string]$Role)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Role binding does not exist: $Path" }
    try { $binding = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -Depth 10 } catch { throw "$Role binding is not valid JSON." }
    foreach ($field in @('schemaVersion', 'harness', 'nativeId', 'runtimeId', 'workspace', 'ownership')) {
        if (-not $binding.PSObject.Properties[$field] -or -not [string]$binding.$field) { throw "$Role binding is missing '$field'." }
    }
    if ($binding.schemaVersion -ne 1 -or $binding.harness -ne $ExpectedHarness -or $binding.ownership -ne 'dedicated-test') {
        throw "$Role binding is not an authorized $ExpectedHarness dedicated-test mapping."
    }
    Assert-Identifier ([string]$binding.nativeId) "$Role nativeId"
    Assert-Identifier ([string]$binding.runtimeId) "$Role runtimeId"
    if (-not (Test-Path -LiteralPath ([string]$binding.workspace) -PathType Container)) { throw "$Role bound workspace does not exist: $($binding.workspace)" }
    [ordered]@{
        harness = [string]$binding.harness
        nativeId = [string]$binding.nativeId
        runtimeId = [string]$binding.runtimeId
        workspace = [IO.Path]::GetFullPath([string]$binding.workspace)
    }
}

function New-PeerEnvelope {
    param(
        [string]$Thread,
        [string]$Workspace,
        [string]$RecipientBindingPath,
        [string]$SenderBindingPath,
        [string]$MessageId,
        [string]$CorrelationId,
        [string]$Kind,
        [string]$Body,
        [string]$ReplyTo
    )

    $recipient = Read-TestSessionBinding $RecipientBindingPath 'codex' 'Recipient'
    $sender = Read-TestSessionBinding $SenderBindingPath 'opencode' 'Sender'
    Assert-Identifier $Thread 'Thread'
    Assert-Identifier $MessageId 'MessageId'
    Assert-Identifier $CorrelationId 'CorrelationId'
    if ($ReplyTo) { Assert-Identifier $ReplyTo 'ReplyTo' }
    if ([IO.Path]::GetFullPath($Workspace) -cne $recipient.workspace) { throw 'Recipient workspace does not match its dedicated-test binding.' }
    if ($Thread -cne $recipient.nativeId) { throw 'Recipient thread does not match its dedicated-test binding.' }
    if (-not $Body.Trim() -or $Body.Length -gt 4000) { throw 'Body must contain 1-4000 characters.' }

    $targetWorkspace = [IO.Path]::GetFullPath($Workspace)
    $header = "[hcoord/v0.2 message_id=$MessageId correlation_id=$CorrelationId kind=$Kind"
    if ($ReplyTo) { $header += " reply_to=$ReplyTo" }
    $header += ']'
    [ordered]@{
        schemaVersion = 1
        messageId = $MessageId
        correlationId = $CorrelationId
        kind = $Kind
        replyTo = if ($ReplyTo) { $ReplyTo } else { $null }
        sender = [ordered]@{ harness = $sender.harness; nativeId = $sender.nativeId; runtimeId = $sender.runtimeId; workspace = $sender.workspace }
        target = [ordered]@{ harness = 'codex'; thread = $Thread; runtimeId = $recipient.runtimeId; workspace = $targetWorkspace }
        text = "$header`n$Body"
    }
}

$envelope = New-PeerEnvelope -Thread $Thread -Workspace $Workspace -RecipientBindingPath $RecipientBindingPath -SenderBindingPath $SenderBindingPath -MessageId $MessageId -CorrelationId $CorrelationId -Kind $Kind -Body $Body -ReplyTo $ReplyTo
if ($Action -eq 'format') {
    $envelope | ConvertTo-Json -Depth 10
    return
}

$output = @()
$exitCode = $null
try {
    $output = @(& $CodexPath queue --thread $Thread --message $envelope.text 2>&1)
    $exitCode = $LASTEXITCODE
} catch {
    $output = @($_.Exception.Message)
    $exitCode = $null
}

[ordered]@{
    schemaVersion = 1
    messageId = $envelope.messageId
    correlationId = $envelope.correlationId
    target = $envelope.target
    state = if ($exitCode -eq 0) { 'accepted' } elseif ($null -eq $exitCode) { 'unavailable' } else { 'rejected' }
    detail = if ($exitCode -eq 0) { 'Codex queue accepted the message. This does not prove the interactive session read or completed it.' } else { ($output -join "`n") }
    exitCode = $exitCode
} | ConvertTo-Json -Depth 10
