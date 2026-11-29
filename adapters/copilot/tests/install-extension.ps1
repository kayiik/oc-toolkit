$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$temp = Join-Path ([IO.Path]::GetTempPath()) ('copilot-package-test-' + [guid]::NewGuid().ToString('N'))
$project = Join-Path $temp 'project'
$fakeHome = Join-Path $temp 'home'
[IO.Directory]::CreateDirectory($project) | Out-Null
[IO.Directory]::CreateDirectory($fakeHome) | Out-Null
try {
    $install = Join-Path $root 'install.ps1'
    $remove = Join-Path $root 'uninstall.ps1'
    $localBundle = & $install -Target $project | ConvertFrom-Json
    $userBundle = & $install -Scope User -UserHome $fakeHome | ConvertFrom-Json
    $localInstaller = Join-Path $localBundle.runtime 'adapters/copilot/install-extension.ps1'
    $localRemover = Join-Path $localBundle.runtime 'adapters/copilot/uninstall-extension.ps1'
    $userInstaller = Join-Path $userBundle.runtime 'adapters/copilot/install-extension.ps1'
    $userRemover = Join-Path $userBundle.runtime 'adapters/copilot/uninstall-extension.ps1'
    foreach ($bundle in @($localBundle, $userBundle)) {
        foreach ($required in @('mcp/CopilotSource.ps1','mcp/copilot-source.ps1','adapters/copilot/extension.mjs','adapters/copilot/source-core.mjs','adapters/copilot/source-profile.template.json')) {
            $file = Join-Path $bundle.runtime $required
            $record = @((Get-Content -Raw -LiteralPath $bundle.manifest | ConvertFrom-Json).files | Where-Object path -eq $file)
            if ($record.Count -ne 1 -or -not (Test-Path -LiteralPath $file) -or (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash -ne $record[0].sha256) { throw "Packaged binding missing/hash mismatch: $required" }
        }
    }
    $disabledConfig = Join-Path $localBundle.runtime 'adapters/copilot/source-profile.template.json'
    $disabled = $false
    try { $null = & $localInstaller -Target $project -ConfigPath $disabledConfig -Preview } catch { $disabled = $_.Exception.Message -match 'Copilot source config must explicitly enable' }
    if (-not $disabled) { throw 'Disabled template was accepted for extension registration.' }
    $profile = Get-Content -Raw -LiteralPath $disabledConfig | ConvertFrom-Json
    $profile.messaging.enabled = $true
    $profile.messaging.copilotSources = @([ordered]@{ sessionId = 'copilottest0001'; directory = $project })
    $approved = Join-Path $temp 'reviewed-synthetic-config.json'
    [IO.File]::WriteAllText($approved, ($profile | ConvertTo-Json -Depth 14))
    $before = & $localInstaller -Target $project -ConfigPath $approved -Preview | ConvertFrom-Json
    if ($before.mode -ne 'preview' -or @($before.files | Where-Object action -eq 'create').Count -ne 3 -or (Test-Path -LiteralPath (Join-Path $project '.github'))) { throw 'Project preview wrote or failed to plan exactly three extension files.' }
    $registered = & $localInstaller -Target $project -ConfigPath $approved | ConvertFrom-Json
    $entry = Join-Path $registered.destination 'extension.mjs'
    $entryText = Get-Content -Raw -LiteralPath $entry
    if (-not $entryText.Contains('registerCopilotSource({ configPath:') -or $entryText.Contains('joinSession:') -or -not $entryText.Contains('copilot-source.ps1') -or -not $entryText.Contains((ConvertTo-Json -InputObject $approved -Compress))) { throw 'Project wrapper does not use the verified import-owned SDK interface and approved paths.' }
    $again = & $localInstaller -Target $project -ConfigPath $approved -Preview | ConvertFrom-Json
    if (@($again.files | Where-Object action -ne 'unchanged').Count -ne 0) { throw 'Project extension idempotent preview failed.' }
    $binding = Join-Path $registered.destination 'binding.mjs'
    [IO.File]::AppendAllText($binding, "`n// user-owned modification`n")
    $conflict = & $localInstaller -Target $project -ConfigPath $approved -Preview | ConvertFrom-Json
    if (@($conflict.files | Where-Object action -eq 'conflict').Count -ne 1) { throw 'Modified extension binding conflict not identified.' }
    $refused = $false
    try { $null = & $localInstaller -Target $project -ConfigPath $approved } catch { $refused = $true }
    if (-not $refused -or -not (Test-Path -LiteralPath $entry)) { throw 'Project registration overwrote modified binding.' }
    $uninstalled = & $localRemover -Target $project | ConvertFrom-Json
    if (@($uninstalled.files | Where-Object action -eq 'keep-modified').Count -ne 1 -or -not (Test-Path -LiteralPath $binding) -or (Test-Path -LiteralPath $entry) -or (Test-Path -LiteralPath $uninstalled.destination -PathType Container) -eq $false) { throw 'Project extension uninstall did not preserve modified binding.' }
    $userExtensions = Join-Path $fakeHome '.copilot/extensions'
    $missingPath = $false
    try { $null = & $userInstaller -Scope User -UserHome $fakeHome -ConfigPath $approved -Preview } catch { $missingPath = $_.Exception.Message -match 'CLI-verified user extensions directory' }
    if (-not $missingPath) { throw 'User registration silently guessed Copilot extensions root.' }
    $userPreview = & $userInstaller -Scope User -UserHome $fakeHome -ExtensionsRoot $userExtensions -ConfigPath $approved -Preview | ConvertFrom-Json
    if ($userPreview.mode -ne 'preview' -or @($userPreview.files | Where-Object action -eq 'create').Count -ne 3 -or (Test-Path -LiteralPath (Join-Path $fakeHome '.copilot'))) { throw 'Explicit user preview mutated or omitted extension files.' }
    $userRegistered = & $userInstaller -Scope User -UserHome $fakeHome -ExtensionsRoot $userExtensions -ConfigPath $approved | ConvertFrom-Json
    if (-not (Test-Path -LiteralPath (Join-Path $userRegistered.destination 'extension.mjs')) -or -not (Test-Path -LiteralPath $userRegistered.manifest)) { throw 'Explicit fake-user extension registration failed.' }
    $null = & $userRemover -Scope User -UserHome $fakeHome -ExtensionsRoot $userExtensions
    if ((Test-Path -LiteralPath $userRegistered.manifest) -or (Test-Path -LiteralPath (Join-Path $userRegistered.destination 'extension.mjs'))) { throw 'Fake-user extension uninstall retained managed files.' }
    $null = & $remove -Target $project
    $null = & $remove -Scope User -UserHome $fakeHome
    'PASS: staged project/user Copilot package, disabled-template refusal, project/user explicit extension preview/install/uninstall, no guessed user path, modified binding preservation'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
