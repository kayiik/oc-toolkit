param([int]$Port, [string]$Password, [string]$LogPath, [string]$AuthLogPath='')
$ErrorActionPreference='Stop'
$listener=[Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
try {
    while($listener.IsListening) {
        $context=$listener.GetContext()
        $request=$context.Request
        $response=$context.Response
        try {
            $expected='Basic '+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("opencode:$Password"))
            if($request.Url.AbsolutePath -eq '/health') { $value=@{ok=$true}; $code=200 }
            elseif($request.Headers['Authorization'] -cne $expected) { $value=@{error='unauthorized'}; $code=401 }
            elseif($request.Url.AbsolutePath -eq '/api/session') {
                $directory=[uri]::UnescapeDataString(([string]$request.Url.Query).TrimStart('?').Split('=')[-1])
                $id=if($directory -eq 'C:\mock\callerA'){'ses_callerA0001'}elseif($directory -eq 'C:\mock\callerB'){'ses_callerB0002'}elseif($directory -eq 'C:\mock\sourceC'){'ses_sourceC0003'}else{''}
                if($AuthLogPath){[IO.File]::AppendAllText($AuthLogPath,(@{sessionId=$id;directory=$directory;authenticated=$true}|ConvertTo-Json -Compress)+"`n")}
                $value=if($id){@(@{id=$id;directory=$directory;parentID=$null})}else{@()}
                $code=200
            }
            else {
                $id=$request.Url.AbsolutePath.Split('/')[3]
                $directory=[uri]::UnescapeDataString(([string]$request.Url.Query).TrimStart('?').Split('=')[-1])
                $valid=($id -eq 'ses_callerA0001' -and $directory -eq 'C:\mock\callerA') -or ($id -eq 'ses_callerB0002' -and $directory -eq 'C:\mock\callerB') -or ($id -eq 'ses_sourceC0003' -and $directory -eq 'C:\mock\sourceC') -or ($id -eq 'ses_futureD0004' -and $directory -eq 'C:\mock\futureD')
                if(-not $valid){$value=@{error='wrong route'};$code=404}
                elseif($request.Url.AbsolutePath -eq "/api/session/$id") {
                    if($AuthLogPath){[IO.File]::AppendAllText($AuthLogPath,(@{sessionId=$id;directory=$directory;authenticated=$true}|ConvertTo-Json -Compress)+"`n")}
                    $value=@{data=@{id=$id;location=@{directory=$directory};parentID=$null}};$code=200
                }
                elseif($request.Url.AbsolutePath -eq "/api/session/$id/prompt") {
                    $reader=[IO.StreamReader]::new($request.InputStream)
                    try {$body=$reader.ReadToEnd()|ConvertFrom-Json -AsHashtable} finally {$reader.Dispose()}
                    [IO.File]::AppendAllText($LogPath,(@{sessionId=$id;directory=$directory;body=$body}|ConvertTo-Json -Depth 20 -Compress)+"`n")
                    $text=[string]$body.text
                    if($body.ContainsKey('parts') -or $body.ContainsKey('noReply') -or $body.resume -isnot [bool] -or $body.delivery -ne 'queue'){$value=@{error='v2 payload required'};$code=400}
                    elseif($text -match 'REJECT_RESPONSE'){$value=@{error='rejected for isolated test'};$code=400}
                    elseif($text -match 'UNKNOWN_RESPONSE'){$value=@{error='unknown for isolated test'};$code=500}
                    else {$value=@{ok=$true};$code=200}
                } elseif($request.Url.AbsolutePath.EndsWith('/message') -or $request.Url.AbsolutePath.EndsWith('/inbox')) {$value=@{data=@()};$code=200}
                else {$value=@{error='not found'};$code=404}
            }
            $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $value -Depth 20 -Compress))
            $response.StatusCode=$code
            $response.ContentType='application/json'
            $response.OutputStream.Write($bytes,0,$bytes.Length)
        } finally {$response.Close()}
    }
} finally {$listener.Close()}
