param([Parameter(Mandatory)][string]$Config)
$ErrorActionPreference='Stop'
[Console]::InputEncoding=[Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
try {
    # Serialization boundary only. The reviewed Codex native hook is the caller
    # authority; arbitrary worker stdin is not native caller attestation.
    $raw=[Console]::In.ReadToEnd()
    if ($raw.Length -gt 131072) { throw 'Bound exceeded.' }
    $request=$raw | ConvertFrom-Json -AsHashtable -Depth 15
    if (@($request.Keys | Where-Object { $_ -notin @('source','operation','arguments') }).Count -or $request.source.harness -cne 'codex') { throw 'Invalid envelope.' }
    Import-Module (Join-Path $PSScriptRoot 'Dotbridge.psm1') -Force -DisableNameChecking
    $bridge=Read-DotbridgeConfig $Config
    $result=Invoke-DotbridgeExplicitTool -Config $bridge -Role source -Name ([string]$request.operation) -Arguments $request.arguments -OriginSessionId ([string]$request.source.sessionId) -OriginDirectory ([string]$request.source.workspace) -Harness codex
    $result | ConvertTo-Json -Depth 35 -Compress
} catch {
    $code=if ($_.Exception.Data.Contains('dotbridge.code')) { [string]$_.Exception.Data['dotbridge.code'] } else { 'codex_source_refused' }
    @{isError=$true;structuredContent=@{error='Dot source request refused.';data=@{code=$code}}} | ConvertTo-Json -Depth 8 -Compress
    exit 1
}
