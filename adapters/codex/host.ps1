# Optional Windows headless Codex launcher. It repairs shell discovery for this
# child only; it never changes native permissions, model settings, or global PATH.
$forwarded = @($args)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Resolve-Application([string]$Explicit, [string]$Name) {
    if ($Explicit) {
        if (-not [IO.Path]::IsPathRooted($Explicit) -or -not (Test-Path -LiteralPath $Explicit -PathType Leaf)) {
            throw "$Name must reference an existing absolute executable path."
        }
        return [IO.Path]::GetFullPath($Explicit)
    }
    $matches = @(Get-Command $Name -CommandType Application -All -ErrorAction SilentlyContinue |
        Where-Object { [IO.Path]::GetExtension($_.Source) -eq '.exe' })
    if ($matches.Count -eq 0) { throw "The native $Name executable is unavailable; set its documented launcher environment reference." }
    $matches[0].Source
}

$native = Resolve-Application $env:COORDINATION_CODEX_EXE 'codex'
if ($env:COORDINATION_PWSH) {
    $shells = @(Resolve-Application $env:COORDINATION_PWSH 'pwsh')
} else {
    $shells = @(Get-Command pwsh -CommandType Application -All -ErrorAction SilentlyContinue |
        ForEach-Object Source | Select-Object -Unique)
}
$shell = @($shells | Where-Object {
    $_ -notmatch '(?i)[\\/]WindowsApps[\\/]' -and
    [IO.Path]::GetExtension($_) -eq '.exe' -and
    [Diagnostics.FileVersionInfo]::GetVersionInfo($_).FileMajorPart -ge 7
} | Select-Object -First 1)
if ($shell.Count -ne 1) {
    throw 'An installed non-Store PowerShell 7 executable is required. Set COORDINATION_PWSH to its absolute path; sandbox policy will not be changed.'
}

$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = $native
$start.UseShellExecute = $false
foreach ($argument in $forwarded) { $start.ArgumentList.Add([string]$argument) }
$currentPath = [Environment]::GetEnvironmentVariable('PATH')
foreach ($key in @($start.Environment.Keys)) {
    if ($key -ieq 'PATH') { $null = $start.Environment.Remove($key) }
}
$start.Environment['Path'] = (Split-Path -Parent $shell[0]) + [IO.Path]::PathSeparator + $currentPath
$child = [Diagnostics.Process]::new()
try {
    $child.StartInfo = $start
    $null = $child.Start()
    $child.WaitForExit()
    $code = $child.ExitCode
} finally { $child.Dispose() }
exit $code
