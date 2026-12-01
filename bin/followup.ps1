[CmdletBinding()]
param(
    [Parameter(Position=0)][ValidateSet('help','arm','once','run','status','stop')][string]$Action = 'help',
    [string]$StateHome = $env:COORDINATION_HOME,
    [string]$Id,
    [string]$To,
    [string]$AddressFile,
    [string]$From,
    [string]$Text,
    [string]$QuestionId,
    [ValidateSet('active','context')][string]$Delivery = 'active',
    [ValidateRange(1,10080)][int]$EveryMinutes = 15,
    [ValidateRange(1,1000)][int]$MaxNudges = 2,
    [string]$ExpiresAt,
    [switch]$ForceDue
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'opencode-session.ps1')
. (Join-Path $PSScriptRoot 'relay-envelope.ps1')
$relay = Join-Path $PSScriptRoot 'relay.ps1'
if ($Action -eq 'help') {
    @'
followup.ps1: optional finite nudges, independent of coordinator/task configuration.
  arm -Id <name> -To <participant> -Text <nudge> -ExpiresAt <ISO time>
      [-QuestionId <relay message id>] [-Delivery active|context]
      [-EveryMinutes 15] [-MaxNudges 2]
  once -Id <name>          perform one due check; -ForceDue is for deliberate checks
  run -Id <name>           explicitly run finite checks until expiry/limit/stop/reply
  status -Id <name>        inspect without waking
  stop -Id <name>          cancel, without interrupting a participant session
Use the same -StateHome as relay.ps1. Arm never starts a process.
If your host has a native finite reminder, you may use it instead.
'@
    return
}
if (-not $StateHome) {
    $base = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $base) { $base = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.local/share' }
    $StateHome = Join-Path $base 'coordination-toolkit/state'
}
$StateHome = [IO.Path]::GetFullPath($StateHome)
if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$') { throw '-Id needs 1-48 letters, digits, dot, underscore, or hyphen.' }
$path = Join-Path $StateHome "followups/$Id.json"
$stopPath = "$path.stop"
function Read-Followup { Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable -Depth 30 -DateKind String }
function Save-Followup($Record) {
    [IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
    $temp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, ($Record | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp, $path, $true)
}
function Relay-Call([string]$Operation, [hashtable]$Arguments) {
    & $relay $Operation -StateHome $StateHome @Arguments | ConvertFrom-Json -AsHashtable -Depth 40 -DateKind String
}
function Cycle {
    $guard = [IO.File]::Open("$path.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $record = Read-Followup
        if ($record.state -ne 'active') { return $record }
        $now = [DateTimeOffset]::UtcNow
        if (Test-Path -LiteralPath $stopPath) { $record.state = 'stopped'; $record.lastCheck = 'cancelled' }
        elseif ($now -ge [DateTimeOffset]::Parse($record.expiresAt)) { $record.state = 'expired'; $record.lastCheck = 'expiry-reached' }
        elseif ($record.questionId) {
            $returnAddress = Get-OpenCodeProperty $record 'returnAddress'
            if ($returnAddress -and ($returnAddress.tool -eq 'opencode' -or
                ($returnAddress.tool -eq 'codex' -and (
                    [bool](Get-OpenCodeProperty $returnAddress.route 'experimentalQueue' $false) -or
                    [bool](Get-OpenCodeProperty $returnAddress.route 'nativeRead' $false))))) {
                try { $null = Relay-Call receive @{ AddressJson=($returnAddress | ConvertTo-Json -Depth 20 -Compress); Limit=100 } }
                catch { $record.lastCheck = 'native receive unavailable; checking saved receipts only' }
            }
            $folders = @(Join-Path $StateHome 'messages')
            if ($returnAddress) { $folders += Join-Path $StateHome "incoming/$(Get-RelayFingerprint $returnAddress)" }
            $answer = @(
                foreach ($folder in $folders) {
                if (-not (Test-Path -LiteralPath $folder)) { continue }
                Get-ChildItem -LiteralPath $folder -Filter '*.json' -File -Recurse | ForEach-Object {
                    $message = Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json -AsHashtable -Depth 40
                    $matchesQuestion = $message.inReplyTo -ceq $record.questionId
                    $matchesNudge = $record.lastMessageId -and $message.inReplyTo -ceq $record.lastMessageId
                    $routeMatches = -not $returnAddress -or (
                        (Get-RelayFingerprint $message.target) -ceq (Get-RelayFingerprint $returnAddress) -and
                        (Get-RelayFingerprint (Get-OpenCodeProperty $message.sender 'address')) -ceq (Get-RelayFingerprint $record.target))
                    $ownNudge = ([string]$message.messageId).StartsWith("followup_$Id-", [StringComparison]::Ordinal)
                    if ($routeMatches -and -not $ownNudge -and ($matchesQuestion -or $matchesNudge) -and $message.state -in @('accepted','accepted-reconciled','received')) { $message.messageId }
                }
                }
            )
            if ($answer.Count) { $record.state = 'reply-observed'; $record.lastCheck = 'Inspect the correlated reply; transport does not certify the answer.' }
        }
        if ($record.state -eq 'active' -and $record.attempts -ge $record.maxNudges) { $record.state = 'exhausted'; $record.lastCheck = 'limit-reached' }
        if ($record.state -eq 'active' -and ($ForceDue -or $now -ge [DateTimeOffset]::Parse($record.nextAt))) {
            $record.nextAt = $now.AddMinutes([int]$record.everyMinutes).ToString('o')
            if ($record.lastMessageId) {
                $previousPath = Join-Path $StateHome "messages/$($record.lastMessageId).json"
                if (-not (Test-Path -LiteralPath $previousPath)) {
                    $record.lastCheck = 'uncertain prior attempt; inspect the saved follow-up before any new send'
                    Save-Followup $record; return $record
                }
                $previous = Relay-Call reconcile @{MessageId=$record.lastMessageId}
                if ($previous.state -notin @('accepted','accepted-reconciled')) {
                    $record.lastCheck = 'prior send remains uncertain; no replacement nudge'
                    Save-Followup $record; return $record
                }
            }
            try {
                $address = $record.target | ConvertTo-Json -Depth 20 -Compress
                $activity = Relay-Call status @{AddressJson=$address}
                if (-not $activity.safeToNudge) { $record.lastCheck = 'busy, pending tool, or unobservable activity; skipped' }
                else {
                    $record.attempts++
                    $record.lastMessageId = "followup_$Id-$($record.attempts)"
                    $record.nextAt = $now.AddMinutes([int]$record.everyMinutes).ToString('o')
                    $record.lastCheck = 'attempt persisted before transport'
                    Save-Followup $record
                    $arguments = @{AddressJson=$address; Text=$record.text; MessageId=$record.lastMessageId}
                    $arguments.Delivery = [string](Get-OpenCodeProperty $record 'delivery' 'active')
                    if ($record.from) { $arguments.From = $record.from }
                    $returnAddress = Get-OpenCodeProperty $record 'returnAddress'
                    if ($returnAddress) { $arguments.ReplyAddressJson = $returnAddress | ConvertTo-Json -Depth 20 -Compress }
                    if ($record.questionId) {
                        $arguments.InReplyTo = $record.questionId
                        $arguments.CorrelationId = [string](Get-OpenCodeProperty $record 'correlationId' $record.questionId)
                        $arguments.Context = "Follow-up on message $($record.questionId); this is a reminder, not an answer."
                    }
                    $sent = Relay-Call send $arguments
                    $record.lastCheck = [string]$sent.state
                }
            } catch { $record.lastCheck = 'check/send unavailable: ' + $_.Exception.Message }
        }
        Save-Followup $record
        $record
    } finally { $guard.Dispose() }
}
switch ($Action) {
    'arm' {
        if ([string]::IsNullOrWhiteSpace($Text) -or -not $ExpiresAt) { throw '-Text and a finite -ExpiresAt are required.' }
        $expiry = [DateTimeOffset]::Parse($ExpiresAt)
        if ($expiry -le [DateTimeOffset]::UtcNow) { throw 'Expiry must be in the future.' }
        $arguments = @{}
        if ($To) { $arguments.To = $To }
        if ($AddressFile) { $arguments.AddressFile = $AddressFile }
        $target = Relay-Call resolve $arguments
        if ($target.tool -ne 'opencode') { throw 'This helper needs the implemented OpenCode activity/nudge adapter; use the other host''s verified reminder mechanism.' }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
        $guard = [IO.File]::Open("$path.lock", 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            if (Test-Path -LiteralPath $path) { throw 'Follow-up ID already exists. Inspect or stop it; choose a new ID for new work.' }
            $record = [ordered]@{ id=$Id; state='active'; target=$target; from=$From; text=$Text; questionId=$QuestionId; everyMinutes=$EveryMinutes; maxNudges=$MaxNudges; attempts=0; expiresAt=$expiry.ToString('o'); nextAt=[DateTimeOffset]::UtcNow.AddMinutes($EveryMinutes).ToString('o'); lastMessageId=$null; lastCheck='armed; no runner started' }
            $record.delivery = $Delivery
            if ($From) {
                $record.returnAddress = Relay-Call resolve @{To=$From}
                $source = @(Relay-Call find @{To=$From})
                if ($source.Count -ne 1) { throw 'Follow-up sender is not a unique configured participant.' }
                $record.from = $source[0].id
            }
            if ($QuestionId) {
                $questionPath = Join-Path $StateHome "messages/$QuestionId.json"
                if (-not (Test-Path -LiteralPath $questionPath)) { throw 'Question receipt is missing; no follow-up was armed.' }
                $question = Get-Content -Raw -LiteralPath $questionPath | ConvertFrom-Json -AsHashtable -Depth 40
                if ((Get-RelayFingerprint $question.target) -cne (Get-RelayFingerprint $target)) { throw 'Question belongs to another destination; no follow-up was armed.' }
                $record.correlationId = [string](Get-OpenCodeProperty $question 'correlationId' $QuestionId)
                if (-not $From -and $question.replyTo) { $record.returnAddress = $question.replyTo }
            }
            Save-Followup $record
            @{ record=$record; runnerStarted=$false } | ConvertTo-Json -Depth 30
        } finally { $guard.Dispose() }
    }
    'status' { Read-Followup | ConvertTo-Json -Depth 30 }
    'stop' {
        $null = Read-Followup
        [IO.File]::WriteAllText($stopPath, 'cancelled')
        Cycle | ConvertTo-Json -Depth 30
    }
    'once' { Cycle | ConvertTo-Json -Depth 30 }
    'run' {
        $runner = [IO.File]::Open("$path.runner", 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            do {
                $record = Cycle
                if ($record.state -ne 'active') { break }
                Start-Sleep -Seconds 5
            } while ($true)
            $record | ConvertTo-Json -Depth 30
        } finally { $runner.Dispose() }
    }
}
