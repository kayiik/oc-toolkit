# Connection-local lifecycle for the opt-in standard tool-calling dialect.
# The existing 2026 event dialect remains the default compatibility path.
function Get-DotbridgeProtocolVersions {
    @('2026-07-28','2025-11-25')
}

function Select-DotbridgeProtocolVersion {
    param([string]$Requested)
    if ($Requested -cin (Get-DotbridgeProtocolVersions)) { return $Requested }
    '2026-07-28'
}

function New-DotbridgeMcpConnection {
    @{protocolVersion='2026-07-28';negotiated=$false;initialized=$false}
}

function Invoke-DotbridgeConnectionMessage {
    param($Config,$Message,$Connection,[string]$Principal='local')
    $standard=$Connection.protocolVersion -ceq '2025-11-25'
    $id=Get-DotbridgeProperty $Message 'id'
    $method=[string](Get-DotbridgeProperty $Message 'method' '')
    if ($standard -and ($Message -is [Collections.IList] -or $Message -isnot [Collections.IDictionary])) {
        return @{jsonrpc='2.0';id=$null;error=@{code=-32600;message='A single JSON-RPC message is required.'}}
    }
    if ($method -ceq 'initialize') {
        if ($standard -and $Connection.negotiated) {
            return @{jsonrpc='2.0';id=$id;error=@{code=-32600;message='This connection has already initialized.'}}
        }
        $requested=[string](Get-DotbridgeProperty (Get-DotbridgeProperty $Message 'params' @{}) 'protocolVersion' '')
        $selected=Select-DotbridgeProtocolVersion $requested
        if ($selected -ceq '2025-11-25' -and [string](Get-DotbridgeProperty $Message 'jsonrpc' '') -cne '2.0') {
            return @{jsonrpc='2.0';id=$id;error=@{code=-32600;message='A JSON-RPC 2.0 initialize request is required.'}}
        }
        if ($selected -ceq '2025-11-25') {
            $parameters=Get-DotbridgeProperty $Message 'params' @{}
            $clientInfo=Get-DotbridgeProperty $parameters 'clientInfo'
            if ((Get-DotbridgeProperty $parameters 'capabilities') -isnot [Collections.IDictionary] -or
                $clientInfo -isnot [Collections.IDictionary] -or
                [string]::IsNullOrWhiteSpace([string](Get-DotbridgeProperty $clientInfo 'name' '')) -or
                [string]::IsNullOrWhiteSpace([string](Get-DotbridgeProperty $clientInfo 'version' ''))) {
                return @{jsonrpc='2.0';id=$id;error=@{code=-32602;message='Standard initialize requires capabilities and clientInfo name/version.'}}
            }
        }
        if ($selected -ceq '2025-11-25' -and $null -eq $id) { return $null }
        $response=Invoke-DotbridgeMcpMessage -Config $Config -Message $Message -Principal $Principal -ProtocolVersion $selected
        if (-not (Get-DotbridgeProperty $response 'error')) {
            $Connection.protocolVersion=$selected; $Connection.negotiated=$true; $Connection.initialized=$false
        }
        return $response
    }
    if ($standard) {
        if ([string](Get-DotbridgeProperty $Message 'jsonrpc' '') -cne '2.0') {
            return @{jsonrpc='2.0';id=$id;error=@{code=-32600;message='A JSON-RPC 2.0 message is required.'}}
        }
        if (-not $method -and ($Message.Contains('result') -or $Message.Contains('error'))) { return $null }
        if ($method -ceq 'notifications/initialized' -and $null -eq $id) { $Connection.initialized=$true; return $null }
        if (-not $Connection.initialized -and $method -cne 'ping') {
            if ($null -eq $id) { return $null }
            return @{jsonrpc='2.0';id=$id;error=@{code=-32002;message='Send notifications/initialized before normal operations.'}}
        }
        if ($method -cnotin @('ping','tools/list','tools/call','resources/list','prompts/list')) {
            if ($null -eq $id) { return $null }
            return @{jsonrpc='2.0';id=$id;error=@{code=-32601;message='Unsupported standard tool-calling method.'}}
        }
    }
    $response=Invoke-DotbridgeMcpMessage -Config $Config -Message $Message -Principal $Principal -ProtocolVersion $Connection.protocolVersion
    if ($standard -and $null -eq $id) { return $null }
    $response
}
