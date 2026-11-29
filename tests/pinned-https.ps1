$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Add-Type -Path (Join-Path $root 'mcp\PinnedHttps.cs'), (Join-Path $PSScriptRoot 'PinnedHttpsSmoke.cs')
$checks = @([OpenCodeDotbridge.CallbackV1.Smoke]::Run())
if ($checks.Count -ne 7) { throw "Expected 7 HTTPS helper checks, got $($checks.Count)." }
foreach ($check in $checks) { Write-Host "PASS $check" }
Write-Host ""
Write-Host "Pinned HTTPS helper tests: $($checks.Count) passed, 0 failed"
