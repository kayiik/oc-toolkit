# Shared OpenCode v2 transport. No coordinator, registry, or task state.
function Invoke-SelectedRustCore {
    param([ValidateSet('submit','observe')][string]$Operation, $Request)
    # Set only for the calling process/fixture. A selected binary failing
    # never falls through to another native write.
    $exe = $env:OC_TOOLKIT_RUST_CORE
    if (-not $exe -or -not [IO.Path]::IsPathFullyQualified($exe) -or -not [IO.File]::Exists($exe)) {
        throw 'Selected Rust core must be an existing absolute executable path.'
    }
    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    $start.UseShellExecute=$false; $start.CreateNoWindow=$true
    $start.RedirectStandardInput=$true; $start.RedirectStandardOutput=$true; $start.RedirectStandardError=$true
    $utf8=[Text.UTF8Encoding]::new($false)
    $start.StandardInputEncoding=$utf8; $start.StandardOutputEncoding=$utf8
    $start.ArgumentList.Add($Operation)
    $key = [string](Get-OpenCodeProperty $Request.target.route 'passwordEnv' 'OPENCODE_SERVER_PASSWORD')
    $start.Environment[$key] = Get-OpenCodePassword @{passwordEnv=$key}
    $process=[Diagnostics.Process]::Start($start)
    try {
        $output=$process.StandardOutput.ReadToEndAsync()
        $err=$process.StandardError.ReadToEndAsync()
        $process.StandardInput.Write(($Request | ConvertTo-Json -Depth 40 -Compress))
        $process.StandardInput.Close()
        $bound=if ($Operation -eq 'submit') { 5000+2000*[int]$Request.timeoutSeconds } else { 50000 }
        if (-not $process.WaitForExit($bound)) { $process.Kill($true); throw 'Rust core deadline; reconcile, never replay automatically.' }
        $null=$err.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw 'Selected Rust core did not return a valid operation result; no second transport attempted.' }
        $output.GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -Depth 40
    } finally { $process.Dispose() }
}

function Get-OpenCodePassword {
    param([object]$Connection)
    $name = [string]$Connection.passwordEnv
    $value = [Environment]::GetEnvironmentVariable($name)
    if (-not $value) { $value = [Environment]::GetEnvironmentVariable($name, 'User') }
    if (-not $value) { throw "The server password environment variable '$name' is not available." }
    $value
}

function Invoke-OpenCodeRequest {
    param(
        [object]$Connection,
        [ValidateSet('GET','POST','DELETE')][string]$Method,
        [string]$Path,
        [string]$Directory,
        [object]$Body,
        [int]$TimeoutSeconds = 30,
        [string]$AuthenticatedPassword,
        [switch]$AsHashtable
    )
    $base = ([string]$Connection.url).TrimEnd('/')
    $origin = [uri]$base
    if (-not $origin.IsAbsoluteUri -or $origin.Scheme -notin @('http','https') -or
        -not $origin.IsLoopback -or $origin.UserInfo -or $origin.Query -or $origin.Fragment -or
        $origin.AbsolutePath.TrimEnd('/') -notin @('', '/api')) {
        throw 'OpenCode requires a loopback server origin (optionally ending in /api), without embedded credentials.'
    }
    if (-not $base.EndsWith('/api', [StringComparison]::OrdinalIgnoreCase)) { $base += '/api' }
    $uri = $base + $Path
    if ($Directory) { $uri += $(if ($uri.Contains('?')) { '&' } else { '?' }) + 'directory=' + [uri]::EscapeDataString([IO.Path]::GetFullPath($Directory)) }
    if (-not $AuthenticatedPassword) { $AuthenticatedPassword = Get-OpenCodePassword $Connection }
    $credentials = '{0}:{1}' -f $Connection.username, $AuthenticatedPassword
    $params = @{
        Method = $Method; Uri = $uri
        Headers = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($credentials)) }
        TimeoutSec = $TimeoutSeconds; NoProxy = $true; MaximumRedirection = 0; SkipHttpErrorCheck = $true
    }
    if ($null -ne $Body) {
        $params.ContentType = 'application/json; charset=utf-8'
        $params.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 30 -Compress))
    }
    try { $response = Invoke-WebRequest @params }
    catch { throw 'The pinned OpenCode server did not respond (network or timeout).' }
    if ($response.StatusCode -lt 200 -or $response.StatusCode -ge 300) {
        $error = [Exception]::new("OpenCode rejected the request (HTTP $($response.StatusCode)).")
        $error.Data['status'] = [int]$response.StatusCode
        throw $error
    }
    if (-not $response.Content) { return $null }
    $contentType = [string]$response.Headers['Content-Type']
    if ($contentType -and -not $contentType.StartsWith('application/json', [StringComparison]::OrdinalIgnoreCase)) {
        throw "OpenCode API returned non-JSON content for '$Path'. Check the OpenCode v2 server address."
    }
    try { $value = $response.Content | ConvertFrom-Json -Depth 60 -AsHashtable:$AsHashtable -DateKind String }
    catch { throw "OpenCode API returned invalid JSON for '$Path'." }
    if ($null -ne $value -and (($value -is [Collections.IDictionary] -and $value.Contains('data')) -or $value.PSObject.Properties['data'])) { return $value.data }
    $value
}

function Invoke-OpenCodeApi {
    param(
        [object]$Connection,
        [ValidateSet('GET','POST','DELETE')][string]$Method,
        [string]$Path,
        [string]$Directory,
        [object]$Body,
        [int]$TimeoutSeconds = 30
    )
    Invoke-OpenCodeRequest @PSBoundParameters
}

function Get-OpenCodeProperty {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
    } elseif ($Object.PSObject.Properties[$Name]) { return $Object.$Name }
    $Default
}

function Get-OpenCodeDirectory {
    param([object]$Session)
    $directory = Get-OpenCodeProperty $Session 'directory'
    if ($directory) { return [string]$directory }
    $directory = Get-OpenCodeProperty (Get-OpenCodeProperty $Session 'location') 'directory'
    if ($directory) { return [string]$directory }
    $null
}

function Get-OpenCodeState {
    param([object]$Session)
    if ($Session.PSObject.Properties['state'] -and $Session.state) { return [string]$Session.state }
    if ($Session.PSObject.Properties['time'] -and $Session.time) {
        $busy = if ($Session.time.PSObject.Properties['busy']) { [long]$Session.time.busy } else { 0 }
        $idleAt = if ($Session.time.PSObject.Properties['idle']) { [long]$Session.time.idle } else { 0 }
        if ($busy -gt $idleAt) { return 'busy' }
        return 'idle'
    }
    'unknown'
}

function ConvertFrom-OpenCodeMessages {
    param([object[]]$Messages)
    # The managed workflow consumes {info,parts}; v2 returns {type,time,content}.
    # Normalize only at this boundary, retaining v1-shaped fixtures unchanged.
    $normalized = foreach ($message in $Messages) {
        if (-not $message) { continue }
        if (Get-OpenCodeProperty $message 'info') { $message; continue }
        $info = [ordered]@{ role = [string](Get-OpenCodeProperty $message 'type') }
        foreach ($field in @('id','time','finish','error')) {
            $value = Get-OpenCodeProperty $message $field
            if ($null -ne $value) { $info[$field] = $value }
        }
        $parts = @()
        $text = Get-OpenCodeProperty $message 'text'
        if ($null -ne $text) { $parts += @{ type = 'text'; text = [string]$text } }
        $content = Get-OpenCodeProperty $message 'content' @()
        if ($content) {
            foreach ($part in @($content)) {
                if ($part.type -eq 'tool') {
                    $state = [ordered]@{}
                    $nativeState = Get-OpenCodeProperty $part 'state' @{}
                    if ($nativeState -is [Collections.IDictionary]) {
                        foreach ($key in $nativeState.Keys) { $state[$key] = $nativeState[$key] }
                    } else {
                        foreach ($property in $nativeState.PSObject.Properties) { $state[$property.Name] = $property.Value }
                    }
                    $time = Get-OpenCodeProperty $part 'time'
                    if ($time) {
                        $start = Get-OpenCodeProperty $time 'ran' (Get-OpenCodeProperty $time 'created')
                        $state.time = @{ start = $start }
                    }
                    $parts += @{ type = 'tool'; tool = [string]$part.name; state = $state }
                } else { $parts += $part }
            }
        }
        [pscustomobject]@{ info = [pscustomobject]$info; parts = @($parts) }
    }
    @($normalized) | Sort-Object -Stable { [long](Get-OpenCodeProperty (Get-OpenCodeProperty $_.info 'time') 'created' 0) }
}

function Get-OpenCodeSession {
    param([object]$Connection, [string]$Id, [string]$Directory)
    if ($Id -notmatch '^ses_[A-Za-z0-9_-]+$') { throw 'A concrete OpenCode session ID is required.' }
    $session = Invoke-OpenCodeRequest $Connection GET "/session/$Id" '' $null
    if (-not $session -or $session.id -cne $Id) { throw "OpenCode returned no matching session '$Id'." }
    if ($Directory) {
        $reported = Get-OpenCodeDirectory $session
        if (-not $reported -or [IO.Path]::GetFullPath($reported) -ne [IO.Path]::GetFullPath($Directory)) {
            throw "OpenCode session '$Id' does not match directory '$Directory'."
        }
    }
    $session
}

function Find-OpenCodeMessage {
    param([object]$Connection, [string]$Id, [string]$Marker)
    $messages = @(Invoke-OpenCodeRequest $Connection GET "/session/$Id/message?limit=100&order=desc" '' $null)
    if ((ConvertTo-Json -InputObject $messages -Depth 60 -Compress).Contains($Marker)) { return 'history' }
    # A resume:false input, or an input waiting for execution, can still be in
    # OpenCode's own inbox. That is admission, not read/processed evidence.
    $inbox = @(Invoke-OpenCodeRequest $Connection GET "/session/$Id/inbox" '' $null)
    if ((ConvertTo-Json -InputObject $inbox -Depth 60 -Compress).Contains($Marker)) { return 'native-inbox' }
    $null
}

function Get-OpenCodeActivity {
    param([object]$Connection, [string]$Id, [string]$Directory)
    $session = Get-OpenCodeSession $Connection $Id $Directory
    $messages = @(ConvertFrom-OpenCodeMessages @(Invoke-OpenCodeRequest $Connection GET "/session/$Id/message?limit=50&order=desc" '' $null))
    $tools = @($messages | ForEach-Object { $_.parts } | Where-Object {
        $_.type -eq 'tool' -and $_.state.status -in @('pending','streaming','running','waiting','permission','ask')
    } | ForEach-Object { $_.tool } | Select-Object -Unique)
    $state = Get-OpenCodeState $session
    [ordered]@{ sessionId = $Id; directory = (Get-OpenCodeDirectory $session); state = $state; pendingTools = $tools; safeToNudge = ($state -eq 'idle' -and $tools.Count -eq 0) }
}

function Format-OpenCodeAttach {
    param([string]$Server, [string]$Id, [string]$Directory)
    $origin = $Server.TrimEnd('/') -replace '/api$', ''
    $command = "opencode --server '" + $origin.Replace("'","''") + "' --session '" + $Id.Replace("'","''") + "'"
    if ($Directory) { $command += " '" + $Directory.Replace("'","''") + "'" }
    $command
}
