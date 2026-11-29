[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ReceiptPath,
    [Parameter(Mandatory)] [string]$CommandPath,
    [Parameter(Mandatory)] [string]$WorkingDirectory,
    [string]$ArgumentsJson = '[]'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Receipt {
    param([object]$Value)
    $temp = "$ReceiptPath.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp, $ReceiptPath, $true)
}

$receipt = Get-Content -Raw -Encoding UTF8 -LiteralPath $ReceiptPath | ConvertFrom-Json -Depth 30
$arguments = @($ArgumentsJson | ConvertFrom-Json)
$psi = [Diagnostics.ProcessStartInfo]::new()
$psi.FileName = $CommandPath
$psi.WorkingDirectory = $WorkingDirectory
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.CreateNoWindow = $true
foreach ($argument in $arguments) { $psi.ArgumentList.Add([string]$argument) }

try {
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    $process.Start() | Out-Null
    $receipt.state = 'running'
    $receipt.pid = $process.Id
    Write-Receipt $receipt
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $output = $stdoutTask.GetAwaiter().GetResult()
    $errorOutput = $stderrTask.GetAwaiter().GetResult()
    [IO.File]::WriteAllText([string]$receipt.log, $output + $(if ($errorOutput) { "`n--- stderr ---`n$errorOutput" } else { '' }), [Text.UTF8Encoding]::new($false))
    $receipt.exitCode = $process.ExitCode
    $receipt.state = $(if ($process.ExitCode -eq 0) { 'succeeded' } else { 'failed' })
} catch {
    $receipt.state = 'launch-failed'
    $receipt.error = $_.Exception.ToString()
} finally {
    $receipt.completedAt = [DateTimeOffset]::UtcNow.ToString('o')
    Write-Receipt $receipt
}
