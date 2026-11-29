param(
    [ValidateSet('Project', 'User')][string]$Scope = 'Project',
    [string]$Target = (Get-Location).Path,
    [string]$UserHome,
    [string]$ExtensionsRoot,
    [switch]$Preview
)
$ErrorActionPreference = 'Stop'
if ($Scope -eq 'Project') {
    if ($ExtensionsRoot -or $UserHome) { throw 'Project extension root is fixed.' }
    $base = [IO.Path]::GetFullPath($Target)
    $extensions = Join-Path $base '.github/extensions'
} else {
    if (-not $UserHome -or -not $ExtensionsRoot) { throw 'User extension directory must be supplied explicitly.' }
    $userBase = [IO.Path]::GetFullPath($UserHome)
    $extensions = [IO.Path]::GetFullPath($ExtensionsRoot)
    if (-not $extensions.StartsWith(($userBase + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $extensions) -ne 'extensions') { throw 'Not a verified user-home extensions directory.' }
}
$destination = Join-Path $extensions 'coordination-toolkit'
$ledgerPath = Join-Path $destination '.install-manifest.json'
if (-not (Test-Path -LiteralPath $ledgerPath -PathType Leaf)) { throw 'No managed Copilot extension manifest at target.' }
$old = Get-Content -Raw -LiteralPath $ledgerPath | ConvertFrom-Json -Depth 12
if ($old.schemaVersion -ne 1 -or $old.scope -ne $Scope -or $old.destination -cne $destination -or @($old.files).Count -ne 3) { throw 'Unknown or mismatched Copilot extension manifest.' }
$expected = @('extension.mjs', 'binding.mjs', 'source-core.mjs')
$plan = @()
foreach ($name in $expected) {
    $path = Join-Path $destination $name
    $entry = @($old.files | Where-Object path -eq $path)
    if ($entry.Count -ne 1 -or $entry[0].sha256 -notmatch '^[A-Fa-f0-9]{64}$') { throw 'Invalid managed Copilot extension file list.' }
    $current = if (Test-Path -LiteralPath $path -PathType Leaf) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash } else { $null }
    $action = if (-not $current) { 'absent' } elseif ($current -eq $entry[0].sha256) { 'remove' } else { 'keep-modified' }
    $plan += [ordered]@{ path = $path; action = $action }
}
$result = [ordered]@{ mode = $(if ($Preview) { 'preview' } else { 'uninstalled' }); scope = $Scope; destination = $destination; files = $plan }
if ($Preview) { $result | ConvertTo-Json -Depth 6; return }
foreach ($file in $plan) { if ($file.action -eq 'remove') { Remove-Item -LiteralPath $file.path -Force } }
Remove-Item -LiteralPath $ledgerPath -Force
if (@($plan | Where-Object action -eq 'keep-modified').Count -eq 0) { Remove-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue }
$result | ConvertTo-Json -Depth 6
