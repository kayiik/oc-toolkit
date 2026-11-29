function Invoke-DotbridgeSourceMcpLoop {
    param($Config, $Caller)
    [Console]::InputEncoding=[Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
    while($null -ne ($line=[Console]::In.ReadLine())) {
        if([string]::IsNullOrWhiteSpace($line)){continue}
        $id=$null
        try {
            $request=$line|ConvertFrom-Json -AsHashtable -Depth 40
            $id=Get-DotbridgeProperty $request 'id' $null
            $parameters=Get-DotbridgeProperty $request 'params' @{}
            switch([string]$request.method) {
                'initialize' {$result=@{protocolVersion='2026-07-28';serverInfo=@{name='dotbridge-session';version='0.3.0'};capabilities=@{tools=@{}}}}
                'tools/list' {$result=@{tools=@(Get-DotbridgeExplicitTools $Config 'source')}}
                'tools/call' {$result=Invoke-DotbridgeExplicitTool -Config $Config -Role source -Name ([string]$parameters.name) -Arguments (Get-DotbridgeProperty $parameters 'arguments' @{}) -OriginSessionId ([string]$Caller.sessionId) -OriginDirectory ([string]$Caller.directory)}
                'ping' {$result=@{}}
                'notifications/initialized' {continue}
                default {Throw-DotbridgeError 'method_not_found' 'Unsupported source-side MCP method.'}
            }
            if($null -ne $id){[Console]::Out.WriteLine((@{jsonrpc='2.0';id=$id;result=$result}|ConvertTo-Json -Depth 45 -Compress))}
        } catch {
            [Console]::Out.WriteLine((@{jsonrpc='2.0';id=$id;error=@{code=-32602;message='Source MCP request failed.'}}|ConvertTo-Json -Depth 10 -Compress))
        }
    }
}
