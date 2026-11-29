param(
    [int]$Port = 47831,
    [string]$FreshDirectory = '',
    [string]$FreshCoordinatorSession = 'ses_fixturecoord0001',
    [string]$FreshWorkerSession = 'ses_fixtureworker0002',
    [string]$FreshWorkerDirectory = '',
    [string]$IntentRoot = '',
    [string]$FreshPeerSession = '',
    [switch]$V2
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
$created = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$sessions = [ordered]@{
    ses_existing = [ordered]@{ id = 'ses_existing'; title = 'Existing worker'; directory = 'C:\mock lane ü'; time = [ordered]@{ created = $created; updated = $created } }
    ses_controller = [ordered]@{ id = 'ses_controller'; title = 'Coordinator'; directory = 'C:\mock coordinator'; time = [ordered]@{ created = $created; updated = $created } }
    ses_child = [ordered]@{ id = 'ses_child'; parentID = 'ses_existing'; title = 'Helper'; directory = 'C:\mock lane ü'; time = [ordered]@{ created = $created; updated = $created } }
}
if ($FreshDirectory) {
    if (-not $FreshWorkerDirectory) { $FreshWorkerDirectory = $FreshDirectory }
    $sessions = [ordered]@{
    }
    $sessions[$FreshCoordinatorSession] = [ordered]@{ id = $FreshCoordinatorSession; title = 'Isolated coordinator'; directory = $FreshDirectory; time = [ordered]@{ created = $created; updated = $created } }
    $sessions[$FreshWorkerSession] = [ordered]@{ id = $FreshWorkerSession; title = 'Isolated worker'; directory = $FreshWorkerDirectory; time = [ordered]@{ created = $created; updated = $created } }
    if($FreshPeerSession){$sessions[$FreshPeerSession]=[ordered]@{id=$FreshPeerSession;title='Isolated peer';directory=$FreshDirectory;time=[ordered]@{created=$created;updated=$created}}}
}
$messages = @{}
$redirectTargetHits = 0
$validationFailures = 0
$creationFailures = 0
$creationPosts = 0
$intentObservations = @()
$postCounts=@{}
$statusOverrides=@{}
$wakeObservations=@()
$inbox = @{}
$inputs = @()
$apiRequest = $false

function Session-Value($value) {
    if (-not $V2) {
        if ($statusOverrides.ContainsKey([string]$value.id)) {
            $copy = [ordered]@{}
            foreach ($key in $value.Keys) { $copy[$key] = $value[$key] }
            $copy.state = [string]$statusOverrides[[string]$value.id]
            return $copy
        }
        return $value
    }
    $times = [ordered]@{ created = $value.time.created; updated = $value.time.updated }
    $state = [string]$statusOverrides[[string]$value.id]
    if ($state -eq 'busy') { $times.busy = $created + 100; $times.idle = $created }
    else { $times.busy = $created; $times.idle = $created + 100 }
    $result = [ordered]@{ id = $value.id; title = $value.title; location = @{ directory = $value.directory }; time = $times }
    if ($value.Contains('parentID')) { $result.parentID = $value.parentID }
    $result
}

function Reply($response, [int]$status, $body) {
    try {
        $response.StatusCode = $status
        if (-not [object]::ReferenceEquals($null, $body)) {
            if ($V2 -and $apiRequest -and $status -eq 200) { $body = @{ data = $body } }
            $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 30 -Compress))
            $response.ContentType = 'application/json; charset=utf-8'
            $response.ContentLength64 = $bytes.Length
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
        }
        $response.Close()
    } catch {
        try { $response.Abort() } catch {}
    }
}

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $request = $context.Request
        $path = $request.Url.AbsolutePath
        $apiRequest = $path.StartsWith('/api/')
        $directory = $request.QueryString['directory']
        if ($path -eq '/health') { Reply $context.Response 200 @{ ok = $true }; continue }
        if ($path -eq '/shutdown') { Reply $context.Response 200 @{ ok = $true }; break }
        if ($path -eq '/redirect-state') { Reply $context.Response 200 @{ redirectTargetHits = $redirectTargetHits }; continue }
        if ($path -eq '/test/validation-503') { $validationFailures = [int]$request.QueryString['count']; Reply $context.Response 200 @{ pending = $validationFailures }; continue }
        if ($path -eq '/test/creation-503') { $creationFailures = [int]$request.QueryString['count']; Reply $context.Response 200 @{ pending = $creationFailures }; continue }
        if ($path -eq '/test/creation-count') { Reply $context.Response 200 @{ count = $creationPosts }; continue }
        if ($path -eq '/test/intent-observations') { Reply $context.Response 200 @($intentObservations); continue }
        if ($path -eq '/test/inputs') { Reply $context.Response 200 @($inputs); continue }
        if($path -eq '/test/wake-intent-observations'){Reply $context.Response 200 @($wakeObservations);continue}
        if($path -eq '/test/post-count'){Reply $context.Response 200 @{count=[int]$postCounts[[string]$request.QueryString['session']]};continue}
        if($path -eq '/test/session-state'){$statusOverrides[[string]$request.QueryString['session']]=[string]$request.QueryString['type'];Reply $context.Response 200 @{ok=$true};continue}
        if ($path -eq '/test/message-count') {
            $id = [string]$request.QueryString['session']
            $contains = [string]$request.QueryString['contains']
            $count = 0
            foreach ($message in @($messages[$id])) {
                if (-not $message) { continue }
                $parts = if ($message -is [Collections.IDictionary]) { $message['parts'] } elseif ($message.PSObject.Properties['parts']) { $message.parts } else { $null }
                if (-not $parts) { continue }
                $text = @($parts | ForEach-Object {
                    if ($_ -is [Collections.IDictionary] -and $_.Contains('text')) { [string]$_['text'] }
                    elseif ($_.PSObject.Properties['text']) { [string]$_.text }
                }) -join "`n"
                if ($text.Contains($contains)) { $count++ }
            }
            Reply $context.Response 200 @{ count = $count }; continue
        }
        if ($path -eq '/test/read-error-only') {
            $id=[string]$request.QueryString['session']
            $messages[$id]=@([ordered]@{info=@{role='assistant';finish='error';error=@{name='ContextOverflowError'}};parts=@(@{type='tool';state=@{status='completed'}})})
            Reply $context.Response 200 @{ stored=$id }; continue
        }
        $expectedAuth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('mock-user:test-only'))
        if ($request.Headers['Authorization'] -ne $expectedAuth) { Reply $context.Response 401 @{ error = 'unauthorized' }; continue }
        if ($path -like '/session*') {
            Reply $context.Response 410 @{ error = 'legacy root API path rejected; use /api/session' }; continue
        }
        if ($path.StartsWith('/api/')) { $path = $path.Substring(4) }
        if ($path -like '/redirect/*') {
            $context.Response.RedirectLocation = "http://127.0.0.1:$($request.Url.Port)/redirect-target"
            Reply $context.Response 302 $null; continue
        }
        if ($path -eq '/redirect-target') { $redirectTargetHits++; Reply $context.Response 200 @{ error = 'redirect followed' }; continue }
        if ($path -eq '/session' -and $request.HttpMethod -eq 'GET') {
            if ($validationFailures -gt 0) { $validationFailures--; Reply $context.Response 503 @{ error = 'injected route validation failure' }; continue }
            $parentId = [string]$request.QueryString['parentID']
            $items = @($sessions.Values | Where-Object { $_.directory -eq $directory })
            if ($parentId) { $items = @($items | Where-Object { (($_ -is [Collections.IDictionary] -and $_.Contains('parentID')) -or $_.PSObject.Properties['parentID']) -and $_.parentID -eq $parentId }) }
            Reply $context.Response 200 @($items | ForEach-Object { Session-Value $_ }); continue
        }
        if ($path -eq '/session' -and $request.HttpMethod -eq 'POST') {
            $creationPosts++
            $reader = [IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
            $body = $reader.ReadToEnd() | ConvertFrom-Json -Depth 30
            if ($body.PSObject.Properties['location'] -and $body.location.directory) { $directory = [string]$body.location.directory }
            $id = 'ses_new'
            $sessions[$id] = [ordered]@{ id = $id; title = 'New worker'; directory = $directory; time = [ordered]@{ created = $created + 1; updated = $created + 1 } }
            if ($creationFailures -gt 0) { $creationFailures--; Reply $context.Response 503 @{ error = 'injected after creation' }; continue }
            Reply $context.Response 200 (Session-Value $sessions[$id]); continue
        }
        if ($path -eq '/session/status') {
            if ($FreshDirectory) {
                $states=@{$FreshCoordinatorSession=@{type='idle'};$FreshWorkerSession=@{type='idle'}}
                if($FreshPeerSession){$states[$FreshPeerSession]=@{type='idle'}}
                foreach($key in $statusOverrides.Keys){$states[$key]=@{type=[string]$statusOverrides[$key]}}
                Reply $context.Response 200 $states
            }
            else { Reply $context.Response 200 @{ ses_child = @{ type = 'busy' }; ses_new = @{ type = 'idle' } } }
            continue
        }
        if ($path -match '^/session/([^/]+)$' -and $request.HttpMethod -eq 'GET') {
            $id = $Matches[1]
            if (-not $sessions.Contains($id)) { Reply $context.Response 404 @{error='session not found'}; continue }
            Reply $context.Response 200 (Session-Value $sessions[$id]); continue
        }
        if ($path -match '^/session/([^/]+)$' -and $request.HttpMethod -eq 'DELETE') {
            $id = $Matches[1]; $sessions.Remove($id); Reply $context.Response 204 $null; continue
        }
        if ($path -match '^/session/([^/]+)/inbox$') {
            $id = $Matches[1]
            Reply $context.Response 200 @($inbox[$id] | Where-Object { $null -ne $_ }); continue
        }
        if ($path -match '^/session/([^/]+)/children$') {
            $id = $Matches[1]
            $children = @()
            if ($id -eq 'ses_existing') { $children = @($sessions['ses_child']) }
            Reply $context.Response 200 $children; continue
        }
        if ($path -match '^/session/([^/]+)/message$') {
            $id = $Matches[1]
            Reply $context.Response 200 @($messages[$id]); continue
        }
        if ($path -match '^/session/([^/]+)/(?:prompt_async|prompt|synthetic)$') {
            $id = $Matches[1]
            $reader = [IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
            $body = $reader.ReadToEnd() | ConvertFrom-Json -Depth 30
            $messageText = if ($body.PSObject.Properties['text']) { [string]$body.text } else { @($body.parts.text) -join "`n" }
            $inputs += @{ session = $id; body = $body }
            $postCounts[$id]=[int]$postCounts[$id]+1
            if($IntentRoot -and $messageText -match '\[supervision (?:wake|check|question)\] (?:assignment|task) ([A-Za-z0-9._-]+)'){
                $wakeId=$Matches[1];$path=Join-Path $IntentRoot ".coordination/supervision/$wakeId.json"
                $wake=Get-Content -Raw -LiteralPath $path|ConvertFrom-Json -Depth 30
                $pending=if($id -ceq [string]$wake.coordinator.sessionId){$wake.pendingCoordinator}else{$wake.pendingLane}
                $wakeObservations+=@{taskId=$wakeId;budgetCount=[int]$wake.wakeCount;pendingState=[string]$pending.state;receiptExisted=(Test-Path -LiteralPath ([string]$pending.receipt));conditionQuestionId=[string]$pending.conditionQuestionId}
            }
            if($messageText -match 'simulate-unobserved'){Reply $context.Response 503 @{error='fixture unavailable without admission'};continue}
            if ($IntentRoot -and $messageText -match '\[from coordinator\] assignment ([A-Za-z0-9._-]+)') {
                $taskId=$Matches[1]
                $intentPath=Join-Path $IntentRoot ".coordination/assignments/$taskId.json"
                $intent=if(Test-Path -LiteralPath $intentPath){Get-Content -Raw -LiteralPath $intentPath|ConvertFrom-Json -Depth 20}else{$null}
                $intentObservations+=@{taskId=$taskId;found=($null -ne $intent);status=if($intent){[string]$intent.status}else{''};dispatchState=if($intent){[string]$intent.dispatchState}else{''};briefHash=if($intent){[string]$intent.briefEvidence.sha256}else{''};receiptExisted=if($intent){Test-Path -LiteralPath $intent.dispatchReceipt}else{$false}}
            }
            if ($V2) {
                $nativeId = 'msg_' + [guid]::NewGuid().ToString('N')
                $admission = @{ id = $nativeId; sessionID = $id; payload = @{ text = $messageText }; time = @{ created = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }; delivery = 'queue'; type = $(if ($path -match '/synthetic$') { 'synthetic' } else { 'user' }) }
                if ($body.PSObject.Properties['resume'] -and -not $body.resume) { $inbox[$id] = @($inbox[$id] | Where-Object { $null -ne $_ }) + @($admission) }
                else { $messages[$id] = @($messages[$id] | Where-Object { $null -ne $_ }) + @(@{ id = $nativeId; type = 'user'; text = $messageText; time = $admission.time }, @{ id = 'msg_answer'; type = 'assistant'; time = @{created = $admission.time.created + 1}; finish = 'stop'; content = @(@{ type = 'text'; text = 'processed' }) }) }
                if ($messageText -match 'simulate-admitted-error') { Reply $context.Response 503 @{ error = 'injected after native admission' }; continue }
                Reply $context.Response 200 $admission; continue
            }
            $messages[$id] = @($messages[$id]) + @([ordered]@{ info = @{ role = 'user' }; parts = @(@{type='text';text=$messageText}) })
            if ($messageText -match 'simulate-timeout') { Start-Sleep -Seconds 2 }
            if ($path -notmatch '/synthetic$') { $messages[$id] = @($messages[$id]) + @([ordered]@{ info = @{ role = 'assistant' }; parts = @(@{ type = 'text'; text = 'processed' }) }) }
            Reply $context.Response 204 $null; continue
        }
        if ($path -match '^/session/([^/]+)/(?:abort|interrupt)$') { Reply $context.Response 200 $true; continue }
        Reply $context.Response 404 @{ error = 'not found'; path = $path }
    }
} finally {
    $listener.Stop()
}
