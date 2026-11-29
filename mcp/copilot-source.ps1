param([Parameter(Mandatory=$true)][string]$Config)
$ErrorActionPreference='Stop'
# Private one-shot child of the SDK extension. The extension must validate
# invocation ID against a fresh same-session hook and cwd before launching.
try {
    Import-Module (Join-Path $PSScriptRoot 'Dotbridge.psm1') -Force -DisableNameChecking
    $settings = Read-DotbridgeConfig $Config
    Assert-DotbridgeExplicitEnabled $settings
    $request = [Console]::In.ReadLine() | ConvertFrom-Json -AsHashtable -Depth 30
    if (-not $request -or [string]$request.harness -cne 'copilot') { Throw-DotbridgeError 'caller_identity_missing' 'Native Copilot invocation is required.' }
    $caller = Assert-DotbridgeCaller $settings ([string]$request.sessionId) ([string]$request.directory) 'copilot'
    $name = [string]$request.name
    if ($name -cnotin @('send_message_to_dot','get_message_status','read_reply')) { Throw-DotbridgeError 'unknown_tool' 'Copilot source has no management tools.' }
    $result = Invoke-DotbridgeExplicitTool -Config $settings -Role source -Name $name -Arguments $request.arguments -OriginSessionId $caller.sessionId -OriginDirectory $caller.directory -Harness copilot
    [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 45 -Compress))
} catch {
    [Console]::Out.WriteLine((@{isError=$true;content=@(@{type='text';text=$_.Exception.Message});code=(Get-DotbridgeExceptionCode $_.Exception)} | ConvertTo-Json -Depth 15 -Compress))
}
