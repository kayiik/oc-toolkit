[CmdletBinding()]
param(
    [ValidateSet('Project','User')][string]$Scope = 'Project',
    [string]$Target = (Get-Location).Path,
    [string]$UserHome = [Environment]::GetFolderPath('UserProfile'),
    [switch]$Preview
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Scope -eq 'Project') {
    $runtime = Join-Path ([IO.Path]::GetFullPath($Target)) '.coordination-toolkit'
    $openCode = Join-Path ([IO.Path]::GetFullPath($Target)) '.opencode'
} else {
    $homePath = [IO.Path]::GetFullPath($UserHome)
    $runtime = Join-Path $homePath 'AppData/Local/opencode-coordination-toolkit'
    $openCode = Join-Path $homePath '.config/opencode'
}
$manifestPath = Join-Path $runtime 'install-manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'No bundle manifest found.' }
$manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json -Depth 20
if ($manifest.schemaVersion -ne 2 -or $manifest.scope -ne $Scope -or $manifest.runtime -cne $runtime -or $manifest.openCode -cne $openCode) { throw 'Bundle manifest does not match install scope/paths.' }
$plan = @()
foreach ($entry in $manifest.files) {
    $path = [IO.Path]::GetFullPath([string]$entry.path)
    if (-not ($path.StartsWith(($runtime + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith(($openCode + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase))) { throw 'Manifest contains a path outside installed roots.' }
    $exists = Test-Path -LiteralPath $path
    $current = if ($exists) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash } else { '' }
    $action = if (-not $exists) { 'absent' } elseif ($current -ceq [string]$entry.sha256) { 'remove' } else { 'keep-modified' }
    $plan += [ordered]@{ path = $path; sha256 = [string]$entry.sha256; action = $action }
}
if (-not $Preview) {
    foreach ($entry in $plan) { if ($entry.action -eq 'remove') { Remove-Item -LiteralPath $entry.path } }
    $kept = @($plan | Where-Object action -eq 'keep-modified')
    if ($kept.Count -eq 0) { Remove-Item -LiteralPath $manifestPath } else {
        $manifest.files = @($kept | ForEach-Object { @{ path = $_.path; sha256 = $_.sha256 } })
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    }
}
[ordered]@{ mode = $(if ($Preview) { 'preview' } else { 'uninstalled' }); files = $plan; coordinationStatePreserved = $true; restartRequired = $true } | ConvertTo-Json -Depth 10
