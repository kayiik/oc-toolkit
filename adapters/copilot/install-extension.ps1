param(
    [ValidateSet('Project', 'User')][string]$Scope = 'Project',
    [string]$Target = (Get-Location).Path,
    [string]$UserHome,
    [string]$ExtensionsRoot,
    [Parameter(Mandatory)][string]$ConfigPath,
    [string]$RuntimePath,
    [switch]$Preview
)
$ErrorActionPreference = 'Stop'

function Get-Hash([byte[]]$Bytes) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)) }
function Read-Hash([string]$Path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash }

if ($Scope -eq 'Project') {
    if ($ExtensionsRoot -or $UserHome) { throw 'Project extension root is fixed; UserHome and ExtensionsRoot are User-only.' }
    $base = [IO.Path]::GetFullPath($Target)
    if (-not (Test-Path -LiteralPath $base -PathType Container)) { throw 'Target project must exist.' }
    $extensions = Join-Path $base '.github/extensions'
    $runtime = if ($RuntimePath) { [IO.Path]::GetFullPath($RuntimePath) } else { Join-Path $base '.coordination-toolkit' }
} else {
    if (-not $UserHome -or -not $ExtensionsRoot) { throw 'User registration requires explicit UserHome and the CLI-verified user extensions directory; no path is guessed.' }
    $userBase = [IO.Path]::GetFullPath($UserHome)
    if (-not (Test-Path -LiteralPath $userBase -PathType Container)) { throw 'UserHome must exist.' }
    $extensions = [IO.Path]::GetFullPath($ExtensionsRoot)
    if (-not $extensions.StartsWith(($userBase + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $extensions) -ne 'extensions') { throw 'User extensions root must be a user-home extensions directory verified against the installed CLI.' }
    $runtime = if ($RuntimePath) { [IO.Path]::GetFullPath($RuntimePath) } else { Join-Path $userBase 'AppData/Local/opencode-coordination-toolkit' }
}
$config = [IO.Path]::GetFullPath($ConfigPath)
if (-not [IO.Path]::IsPathRooted($ConfigPath) -or -not (Test-Path -LiteralPath $config -PathType Leaf)) { throw 'Approved absolute Copilot source config is required; no template is activated.' }
$configReader = Join-Path $runtime 'mcp/Dotbridge.psm1'
if (-not (Test-Path -LiteralPath $configReader -PathType Leaf)) { throw 'Installed source config verifier missing; install the bundle first.' }
Import-Module -Name $configReader -Scope Local -Force -DisableNameChecking
$profile = Read-DotbridgeConfig -Path $config
if (-not $profile.messaging.enabled -or @($profile.messaging.copilotSources).Count -lt 1 -or $profile.messaging.recipient -ne 'dot-main' -or $profile.events.collectionMode -ne 'explicit' -or
    [int]$profile.policy.maxTextChars -gt 8000 -or [int]$profile.policy.maxTextChars -lt 100 -or [int]$profile.events.summaryMaxChars -gt 400 -or [int]$profile.policy.maxHops -gt 2 -or [int]$profile.policy.maxHops -lt 0) {
    throw 'Copilot source config must explicitly enable dot-main with a native source route, explicit collection, and 8000/400/2 bounds.'
}
$routes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($route in @($profile.messaging.copilotSources)) {
    if (-not $route.sessionId -or $route.sessionId -notmatch '^[A-Za-z0-9_-]{8,128}$' -or -not [IO.Path]::IsPathRooted([string]$route.directory) -or -not (Test-Path -LiteralPath $route.directory -PathType Container) -or -not $routes.Add([string]$route.sessionId)) {
        throw 'Each Copilot source route requires a unique native session ID and an existing absolute workspace.'
    }
}
$backend = Join-Path $runtime 'mcp/copilot-source.ps1'
$core = Join-Path $runtime 'adapters/copilot/source-core.mjs'
$binding = Join-Path $runtime 'adapters/copilot/extension.mjs'
foreach ($file in @($backend, $core, $binding)) { if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Installed Copilot source binding missing: $file. Run the project-local bundle install first." } }

$destination = Join-Path $extensions 'coordination-toolkit'
$ledgerPath = Join-Path $destination '.install-manifest.json'
$entry = "import { registerCopilotSource } from './binding.mjs';`nawait registerCopilotSource({ configPath: $($config | ConvertTo-Json -Compress), backendPath: $($backend | ConvertTo-Json -Compress) });`n"
$files = @(
    @{ path = (Join-Path $destination 'extension.mjs'); bytes = [Text.UTF8Encoding]::new($false).GetBytes($entry) },
    @{ path = (Join-Path $destination 'binding.mjs'); bytes = [IO.File]::ReadAllBytes($binding) },
    @{ path = (Join-Path $destination 'source-core.mjs'); bytes = [IO.File]::ReadAllBytes($core) }
)
$old = $null
if (Test-Path -LiteralPath $ledgerPath) {
    $old = Get-Content -Raw -LiteralPath $ledgerPath | ConvertFrom-Json -Depth 12
    if ($old.schemaVersion -ne 1 -or $old.scope -ne $Scope -or $old.destination -cne $destination -or $old.runtime -cne $runtime -or @($old.files).Count -ne 3) { throw 'Unknown or mismatched Copilot extension manifest; no files written.' }
}
$plan = @()
foreach ($file in $files) {
    $hash = Get-Hash $file.bytes
    $previous = @($old.files | Where-Object path -eq $file.path)
    if ($old -and ($previous.Count -ne 1 -or $previous[0].sha256 -notmatch '^[A-Fa-f0-9]{64}$')) { throw 'Invalid Copilot extension manifest; no files written.' }
    $existing = if (Test-Path -LiteralPath $file.path -PathType Leaf) { Read-Hash $file.path } else { $null }
    $action = if (-not $existing) { if ($old) { 'missing' } else { 'create' } }
              elseif ($existing -eq $hash) { 'unchanged' }
              else { 'conflict' }
    $plan += [ordered]@{ path = $file.path; action = $action; sha256 = $hash; currentSha256 = $existing }
}
if ((Test-Path -LiteralPath $ledgerPath) -and -not $old) { throw 'Unmanaged Copilot extension manifest; no files written.' }
$result = [ordered]@{ mode = $(if ($Preview) { 'preview' } else { 'installed' }); scope = $Scope; destination = $destination; runtime = $runtime; configPath = $config; manifest = $ledgerPath; files = $plan; restartRequired = $true }
if ($Preview) { $result | ConvertTo-Json -Depth 8; return }
if (@($plan | Where-Object action -in @('conflict','missing')).Count -gt 0) { throw 'Changed or missing Copilot extension file; no files written. Preview and review the conflict.' }
[IO.Directory]::CreateDirectory($destination) | Out-Null
foreach ($file in $files) {
    if (-not (Test-Path -LiteralPath $file.path)) { [IO.File]::WriteAllBytes($file.path, $file.bytes) }
}
$record = [ordered]@{ schemaVersion = 1; scope = $Scope; destination = $destination; runtime = $runtime; configPath = $config; files = @($plan | ForEach-Object { @{ path = $_.path; sha256 = $_.sha256 } }) }
[IO.File]::WriteAllText($ledgerPath, ($record | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
$result | ConvertTo-Json -Depth 8
