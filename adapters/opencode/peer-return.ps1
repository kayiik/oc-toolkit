[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RecipientBindingPath,
    [Parameter(Mandatory)][string]$SenderBindingPath,
    [Parameter(Mandatory)][string]$MessageId,
    [Parameter(Mandatory)][string]$CorrelationId,
    [Parameter(Mandatory)][ValidateSet('ask', 'answer')][string]$Kind,
    [Parameter(Mandatory)][string]$Body,
    [string]$ReplyTo,
    [Parameter(Mandatory)][string]$ReceiptPath,
    [ValidateRange(1, 30)][int]$TimeoutSeconds = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$runtimeRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$nativeTransport = Join-Path $runtimeRoot 'opencode-session.ps1'
if (-not (Test-Path -LiteralPath $nativeTransport)) { $nativeTransport = Join-Path $runtimeRoot 'bin/opencode-session.ps1' }
. $nativeTransport

function Assert-Identifier {
    param([string]$Value, [string]$Name)
    if ($Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$') { throw "$Name must be 8-128 safe identifier characters." }
}

function Read-Binding {
    param([string]$Path, [string]$Harness, [string]$Role)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Role binding does not exist: $Path" }
    try { $value = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -Depth 10 } catch { throw "$Role binding is not valid JSON." }
    foreach ($field in @('schemaVersion', 'harness', 'nativeId', 'runtimeId', 'workspace', 'ownership')) {
        if (-not $value.PSObject.Properties[$field] -or -not [string]$value.$field) { throw "$Role binding is missing '$field'." }
    }
    if ($value.schemaVersion -ne 1 -or $value.harness -ne $Harness -or $value.ownership -ne 'dedicated-test') { throw "$Role binding is not an authorized $Harness dedicated-test mapping." }
    Assert-Identifier ([string]$value.nativeId) "$Role nativeId"
    if (-not (Test-Path -LiteralPath ([string]$value.workspace) -PathType Container)) { throw "$Role workspace does not exist." }
    $value
}

$recipient = Read-Binding $RecipientBindingPath 'opencode' 'Recipient'
$sender = Read-Binding $SenderBindingPath 'codex' 'Sender'
if ([IO.Path]::GetFullPath((Get-Location).Path) -cne [IO.Path]::GetFullPath([string]$sender.workspace)) { throw 'Current workspace does not match the bound Codex sender workspace.' }
Assert-Identifier $MessageId 'MessageId'
Assert-Identifier $CorrelationId 'CorrelationId'
if ($ReplyTo) { Assert-Identifier $ReplyTo 'ReplyTo' }
if (-not $Body.Trim() -or $Body.Length -gt 4000) { throw 'Body must contain 1-4000 characters.' }
if (-not $recipient.PSObject.Properties['endpoint'] -or -not $recipient.PSObject.Properties['passwordEnv']) { throw 'Recipient binding lacks approved loopback endpoint or password environment reference.' }
$endpoint = [uri][string]$recipient.endpoint
if ($endpoint.Scheme -notin @('http', 'https') -or -not $endpoint.IsLoopback -or $endpoint.UserInfo) { throw 'Recipient endpoint must be a credential-free loopback HTTP(S) URL.' }
$passwordName = [string]$recipient.passwordEnv
if ($passwordName -notmatch '^[A-Za-z_][A-Za-z0-9_]{0,127}$') { throw 'Recipient password environment reference is invalid.' }
$username = if ($recipient.PSObject.Properties['username'] -and [string]$recipient.username) { [string]$recipient.username } else { 'opencode' }
$password = [Environment]::GetEnvironmentVariable($passwordName)
if (-not $password) { $password = [Environment]::GetEnvironmentVariable($passwordName, 'User') }
if (-not $password) { throw "Recipient password environment variable '$passwordName' is unavailable." }

$marker = "[hcoord-peer:$MessageId]"
$header = "[hcoord/v0.2 message_id=$MessageId correlation_id=$CorrelationId kind=$Kind"
if ($ReplyTo) { $header += " reply_to=$ReplyTo" }
$text = "$marker`n$header]`n$Body"
$directory = [IO.Path]::GetFullPath([string]$recipient.workspace)
$base = $endpoint.AbsoluteUri.TrimEnd('/')
$connection = @{ url = $base; username = $username; passwordEnv = $passwordName }

function Write-Receipt {
    param([object]$Value)
    $parent = Split-Path -Parent $ReceiptPath
    if (-not [IO.Path]::IsPathRooted($ReceiptPath) -or -not (Test-Path -LiteralPath $parent -PathType Container)) { throw 'ReceiptPath must be an absolute path in an existing directory.' }
    [IO.File]::WriteAllText($ReceiptPath, ($Value | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
}

function Assert-RecipientRoute {
    try { $null = Get-OpenCodeSession $connection ([string]$recipient.nativeId) $directory }
    catch { throw 'Bound OpenCode recipient is not present at its exact mapped workspace.' }
}

function Find-Marker {
    [bool](Find-OpenCodeMessage $connection ([string]$recipient.nativeId) $marker)
}

$record = [ordered]@{ schemaVersion=1; messageId=$MessageId; correlationId=$CorrelationId; marker=$marker; state='prepared'; attemptedAt=$null; acceptedAt=$null; detail=$null }
Assert-RecipientRoute
if (Find-Marker) { $record.state='accepted-reconciled'; $record.detail='Marker already exists. Do not resend.'; Write-Receipt $record; $record | ConvertTo-Json -Depth 10; return }
Write-Receipt $record
$state = 'unknown'; $detail = ''
try {
    $record.state='attempted'; $record.attemptedAt=[DateTimeOffset]::UtcNow.ToString('o'); Write-Receipt $record
    $null = Invoke-OpenCodeApi $connection POST "/session/$($recipient.nativeId)/prompt" '' @{ text = $text; resume = $true; delivery = 'queue' } $TimeoutSeconds
    $state = 'accepted'; $detail = 'OpenCode accepted the message. Acceptance does not prove TUI consumption or completion.'
} catch {
    $detail = $_.Exception.Message
    try { if (Find-Marker) { $state = 'accepted-reconciled'; $detail = 'The send failed or timed out, but the marker is present. Do not resend.' } } catch { $detail += ' Reconciliation failed: ' + $_.Exception.Message }
}
$record.state=$state; $record.detail=$detail; if ($state -in @('accepted','accepted-reconciled')) { $record.acceptedAt=[DateTimeOffset]::UtcNow.ToString('o') }; Write-Receipt $record

[ordered]@{
    schemaVersion = 1; messageId = $MessageId; correlationId = $CorrelationId; replyTo = $ReplyTo
    sender = @{ harness = 'codex'; nativeId = [string]$sender.nativeId; runtimeId = [string]$sender.runtimeId; workspace = [IO.Path]::GetFullPath([string]$sender.workspace) }
    target = @{ harness = 'opencode'; sessionId = [string]$recipient.nativeId; runtimeId = [string]$recipient.runtimeId; workspace = $directory; endpoint = $base }
    state = $state; detail = $detail; receipt = [IO.Path]::GetFullPath($ReceiptPath)
} | ConvertTo-Json -Depth 10
