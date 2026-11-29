# The documented native queue operation already used by the bound peer adapter,
# exposed here without pretending a cooperative sender label is native identity.
function Submit-CodexQueue {
    param(
        [string]$Session,
        [string]$Text,
        [string]$Program = 'codex',
        [string]$Directory,
        [bool]$Wake = $false,
        [int]$TimeoutSeconds = 30
    )
    $process = $null; $launched = $false
    try {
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
        if ($Directory) {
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
