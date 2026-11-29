param([string]$Config=(Join-Path $PSScriptRoot 'config.json'))
$ErrorActionPreference='Stop'
# Native invocation metadata is bound by the launching adapter, never supplied
# as MCP tool arguments. One worker process serves only this bound caller.
$originSessionId=[Environment]::GetEnvironmentVariable('COORD_MESSAGING_CALLER_SESSION_ID','Process')
$originDirectory=[Environment]::GetEnvironmentVariable('COORD_MESSAGING_CALLER_DIRECTORY','Process')
$passwordName=''
try {
    Import-Module (Join-Path $PSScriptRoot 'Dotbridge.psm1') -Force -DisableNameChecking
    $bridgeConfig=Read-DotbridgeConfig $Config
    $passwordName=[string]$bridgeConfig.opencode.passwordEnv
    foreach($name in @('CONTROL_PLANE_API_KEY','OPENAI_API_KEY','OPENAI_ADMIN_KEY')) {
        if($name -cne $passwordName){[Environment]::SetEnvironmentVariable($name,$null,'Process')}
    }
    Assert-DotbridgeExplicitEnabled $bridgeConfig
    $caller=Assert-DotbridgeCaller $bridgeConfig $originSessionId $originDirectory
    # Validate the exact origin with the configured OpenCode credential before
    # accepting source MCP requests. Dynamic child origins may be source-only.
    $null=Assert-DotbridgeSession -Config $bridgeConfig -SessionId ([string]$caller.sessionId) -ReplyRoute @{directory=[string]$caller.directory}
    if ([string](Get-DotbridgeProperty $bridgeConfig.messaging 'sourcePolicy' 'pinned') -eq 'all-sessions') {
        $bridgeConfig['_authenticatedPassword']=[Environment]::GetEnvironmentVariable($passwordName,'Process')
    }
    [Environment]::SetEnvironmentVariable($passwordName,$null,'Process')
    [Environment]::SetEnvironmentVariable('COORD_MESSAGING_CALLER_SESSION_ID',$null,'Process')
    [Environment]::SetEnvironmentVariable('COORD_MESSAGING_CALLER_DIRECTORY',$null,'Process')
    . (Join-Path $PSScriptRoot 'SourceMcpLoop.ps1')
    Invoke-DotbridgeSourceMcpLoop -Config $bridgeConfig -Caller $caller
} finally {
    if($bridgeConfig -and $bridgeConfig.ContainsKey('_authenticatedPassword')){$bridgeConfig.Remove('_authenticatedPassword')}
    if($passwordName){[Environment]::SetEnvironmentVariable($passwordName,$null,'Process')}
    [Environment]::SetEnvironmentVariable('COORD_MESSAGING_CALLER_SESSION_ID',$null,'Process')
    [Environment]::SetEnvironmentVariable('COORD_MESSAGING_CALLER_DIRECTORY',$null,'Process')
    foreach($name in @('CONTROL_PLANE_API_KEY','OPENAI_API_KEY','OPENAI_ADMIN_KEY')){[Environment]::SetEnvironmentVariable($name,$null,'Process')}
}
