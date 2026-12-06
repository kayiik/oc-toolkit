# The documented native queue operation already used by the bound peer adapter,
# exposed here without pretending a cooperative sender label is native identity.
function Get-CodexRemoteUri {
    param([string]$Remote, [string]$RemoteAuthTokenEnv)
    if (-not $Remote) { throw 'An explicit Codex app-server endpoint is required.' }
    $origin = [uri]$Remote
    if (-not $origin.IsAbsoluteUri -or $origin.Scheme -notin @('ws','wss') -or
        $origin.UserInfo -or $origin.Query -or $origin.Fragment) { throw 'Codex remote needs a ws/wss URL without embedded credentials, query or fragment.' }
    if (-not $origin.IsLoopback -and ($origin.Scheme -ne 'wss' -or -not $RemoteAuthTokenEnv)) {
        throw 'A non-loopback Codex remote requires WSS and an explicit credential environment reference.'
    }
    if ($RemoteAuthTokenEnv -and $RemoteAuthTokenEnv -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw 'Invalid remote credential environment reference.' }
    $origin
}

function Submit-CodexQueue {
    param(
        [string]$Session,
        [string]$Text,
        [string]$Program = 'codex',
        [string]$Directory,
        [bool]$Wake = $false,
        [int]$TimeoutSeconds = 30,
        [string]$Remote,
        [string]$RemoteAuthTokenEnv,
        [string]$CodexHome
    )
    $process = $null; $launched = $false
    try {
        if ([string]::IsNullOrWhiteSpace($Session) -or $Session -match '[\x00-\x1f]') { throw 'An exact native Codex session ID or name is required.' }
        if ($RemoteAuthTokenEnv -and -not $Remote) { throw 'A remote token reference requires an explicit remote endpoint.' }
        if ($Remote) {
            $null = Get-CodexRemoteUri $Remote $RemoteAuthTokenEnv
        }
        if ($RemoteAuthTokenEnv -and $RemoteAuthTokenEnv -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw 'Invalid remote credential environment reference.' }
        if ($CodexHome -and -not (Test-Path -LiteralPath $CodexHome -PathType Container)) { throw 'The configured Codex home must already exist.' }
        $command = Get-Command -Name $Program -CommandType Application,ExternalScript -ErrorAction Stop | Select-Object -First 1
        $extension = [IO.Path]::GetExtension($command.Source)
        if ($extension -in @('.cmd','.bat')) {
            return @{ state='unavailable'; exitCode=$null; detail='Select the native codex executable or a PowerShell launcher in route.codexPath. No command-shell string is constructed and no input was submitted.' }
        }
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.UseShellExecute = $false; $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
        if ($extension -eq '.ps1') {
            $shell = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
            if (-not (Test-Path -LiteralPath $shell)) { $shell = (Get-Command pwsh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source }
            $start.FileName = $shell
            foreach ($arg in @('-NoProfile','-File',$command.Source)) { $start.ArgumentList.Add($arg) }
        } else { $start.FileName = $command.Source }
        foreach ($arg in @('queue','--thread',$Session,'--message',$Text)) { $start.ArgumentList.Add($arg) }
        if ($Remote) {
            foreach ($arg in @('--remote',$Remote)) { $start.ArgumentList.Add($arg) }
            if ($RemoteAuthTokenEnv) {
                $value = [Environment]::GetEnvironmentVariable($RemoteAuthTokenEnv)
                if (-not $value) { $value = [Environment]::GetEnvironmentVariable($RemoteAuthTokenEnv, 'User') }
                if (-not $value) { throw 'The configured remote credential reference is unavailable.' }
                $start.Environment[$RemoteAuthTokenEnv] = $value
                foreach ($arg in @('--remote-auth-token-env',$RemoteAuthTokenEnv)) { $start.ArgumentList.Add($arg) }
            }
        }
        if ($CodexHome) { $start.Environment['CODEX_HOME'] = [IO.Path]::GetFullPath($CodexHome) }
        if ($Directory -and -not $Remote) {
            $start.WorkingDirectory = [IO.Path]::GetFullPath($Directory)
            foreach ($arg in @('-C',$start.WorkingDirectory)) { $start.ArgumentList.Add($arg) }
        }
        if ($Wake) { $start.ArgumentList.Add('--resume') }
        $process = [Diagnostics.Process]::new(); $process.StartInfo = $start
        $null = $process.Start()
        $launched = $true
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            # Stop only this CLI call, never an existing daemon/session.
            $process.Kill()
            return @{ state='unknown'; exitCode=$null; detail='Codex queue timed out. Admission/resume may have occurred; inspect the native thread before any deliberate retry.' }
        }
        $null = $stdout.GetAwaiter().GetResult(); $null = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -eq 0) {
            return @{ state='accepted'; exitCode=0; detail='Codex queue accepted the message. This does not prove consumption or completion; a requested resume may fail with only a native warning.' }
        }
        @{ state='unknown'; exitCode=$process.ExitCode; detail='Codex queue returned an error. Admission is unconfirmed; no automatic retry. Inspect the native thread before a replacement message.' }
    } catch {
        if ($launched) { return @{state='unknown';exitCode=$null;detail='Codex call failed after launch; inspect the native thread before retrying.'} }
        @{ state='unavailable'; exitCode=$null; detail=('Codex executable/launcher or working directory is unavailable. Nothing was submitted. ' + $_.Exception.Message) }
    } finally { if ($process) { $process.Dispose() } }
}
