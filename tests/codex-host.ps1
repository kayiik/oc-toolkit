$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$hostScript = Join-Path $root 'adapters/codex/host.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('codex-host-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp
$oldNative = $env:COORDINATION_CODEX_EXE
$oldShell = $env:COORDINATION_PWSH
$oldPath = $env:PATH
$count = 0
function Check([bool]$Value, [string]$Label) {
    if (-not $Value) { throw "FAIL $Label" }
    $script:count++
    "PASS $Label"
}
try {
    $shell = @(Get-Command pwsh -CommandType Application -All | ForEach-Object Source |
        Where-Object { $_ -notmatch '(?i)[\\/]WindowsApps[\\/]' -and [Diagnostics.FileVersionInfo]::GetVersionInfo($_).FileMajorPart -ge 7 } |
        Select-Object -First 1)[0]
    $env:COORDINATION_CODEX_EXE = (Get-Command node -CommandType Application | Select-Object -First 1).Source
    $env:COORDINATION_PWSH = $shell
    $fixture = Join-Path $temp 'inspect.mjs'
    [IO.File]::WriteAllText($fixture, 'console.log(JSON.stringify({args:process.argv.slice(2),path:process.env.Path??process.env.PATH,stdin:await new Promise(r=>{let s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>r(s));})}));process.exit(Number(process.env.CODEX_HOST_TEST_EXIT??0));')
    $psi = [Diagnostics.ProcessStartInfo]::new($shell)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $psi.CreateNoWindow = $true
    foreach ($value in @('-NoProfile','-File',$hostScript,$fixture,'spaces and ü','--thread','exact-id')) { $psi.ArgumentList.Add($value) }
    $psi.Environment['CODEX_HOST_TEST_EXIT'] = '7'
    $process = [Diagnostics.Process]::Start($psi)
    $process.StandardInput.Write('stdin preserved')
    $process.StandardInput.Close()
    $output = $process.StandardOutput.ReadToEnd()
    $errors = $process.StandardError.ReadToEnd()
    if (-not $process.WaitForExit(15000)) { $process.Kill($true); throw 'Owned launcher fixture timed out.' }
    $data = $output | ConvertFrom-Json
    Check ($process.ExitCode -eq 7 -and -not $errors) 'native exit code and standard streams are preserved'
    Check ($data.args.Count -eq 3 -and $data.args[0] -ceq 'spaces and ü' -and $data.args[1] -ceq '--thread' -and $data.args[2] -ceq 'exact-id') ('native arguments are forwarded without a command-shell string: ' + ($data.args | ConvertTo-Json -Compress))
    Check ($data.stdin -ceq 'stdin preserved') 'native standard input is inherited'
    Check ($data.path.Split([IO.Path]::PathSeparator)[0] -eq (Split-Path -Parent $shell)) 'only the child resolves an installed non-Store PowerShell first'
    Check ($env:PATH -ceq $oldPath) 'calling environment PATH is unchanged'
    $env:COORDINATION_PWSH = Join-Path $temp 'missing.exe'
    $refused = & $shell -NoProfile -File $hostScript --version 2>&1
    Check ($LASTEXITCODE -ne 0 -and ($refused -join "`n") -match 'existing absolute executable') 'invalid shell references refuse rather than loosening policy'
    $env:COORDINATION_PWSH = $shell
    $source = Get-Content -Raw -LiteralPath $hostScript
    Check ($source -notmatch 'dangerously|full-auto|sandbox_mode|approval_policy|SetEnvironmentVariable|Set-Acl') 'launcher has no model, trust, sandbox, persistent environment, or ACL override'
    "Codex host: $count checks passed"
} finally {
    $env:COORDINATION_CODEX_EXE = $oldNative
    $env:COORDINATION_PWSH = $oldShell
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
