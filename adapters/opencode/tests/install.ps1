[CmdletBinding()]
param([string]$PackageRoot)
$ErrorActionPreference = 'Stop'
$root = if ($PackageRoot) { [IO.Path]::GetFullPath($PackageRoot) } else { Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) }
$temp = Join-Path ([IO.Path]::GetTempPath()) ('shared-bundle-test-' + [guid]::NewGuid().ToString('N'))
$fakeHome = Join-Path $temp 'home'
$secondHome = Join-Path $temp 'modified-obsolete-home'
$project = Join-Path $temp 'project'
[IO.Directory]::CreateDirectory($fakeHome) | Out-Null
[IO.Directory]::CreateDirectory($secondHome) | Out-Null
[IO.Directory]::CreateDirectory($project) | Out-Null
function Assert-NativeAssets($Installation, $Manifest) {
    $assets = @(
        @{source='adapters/opencode/shared-message-v2.mjs';path=(Join-Path $Installation.openCode 'shared-message-v2.mjs')},
        @{source='adapters/opencode/plugins/coordination/index.ts';path=(Join-Path $Installation.openCode 'plugins/coordination/index.ts')},
        @{source='adapters/opencode/plugins/coordination/package.json';path=(Join-Path $Installation.openCode 'plugins/coordination/package.json')},
        @{source='adapters/opencode/tools/shared-message.ts';path=(Join-Path $Installation.openCode 'tools/shared-message.ts')},
        @{source='adapters/codex/host.ps1';path=(Join-Path $Installation.runtime 'adapters/codex/host.ps1')}
    )
    if ($Installation.scope -eq 'User') {
        $assets += @{source='adapters/codex/host.ps1';path=(Join-Path $Installation.openCode 'coordination/runtime/adapters/codex/host.ps1')}
    }
    foreach ($asset in $assets) {
        $entry = @($Manifest.files | Where-Object { $_.path -eq $asset.path })
        if (-not (Test-Path -LiteralPath $asset.path -PathType Leaf) -or $entry.Count -ne 1) { throw "Native asset is not manifest-owned exactly once: $($asset.source)" }
        $hash = (Get-FileHash -LiteralPath $asset.path -Algorithm SHA256).Hash
        if ($hash -ne $entry[0].sha256 -or $hash -ne (Get-FileHash -LiteralPath (Join-Path $root $asset.source) -Algorithm SHA256).Hash) { throw "Installed native asset differs: $($asset.source)" }
    }
    $plugin = Get-Content -Raw -LiteralPath (Join-Path $Installation.openCode 'plugins/coordination/package.json') | ConvertFrom-Json -AsHashtable
    if ($plugin.dependencies['@opencode/plugin'] -cne '2.4.1' -or $plugin.type -cne 'module' -or $plugin.scripts) { throw 'Native v2 plugin must use its reviewed exact SDK with no install scripts.' }
    $uri = ([uri](Join-Path $Installation.openCode 'shared-message-v2.mjs')).AbsoluteUri.Replace("'","%27")
    & node --input-type=module -e "await import('$uri');" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Installed v2 source module failed to import.' }
}
try {
    $installer = Join-Path $root 'install.ps1'
    $uninstaller = Join-Path $root 'uninstall.ps1'
    $preview = & $installer -Scope User -UserHome $fakeHome -Preview | ConvertFrom-Json
    if ($preview.mode -ne 'preview' -or (Test-Path -LiteralPath (Join-Path $fakeHome '.config'))) { throw 'Preview wrote user files.' }
    $unmanagedUser = Join-Path $fakeHome '.config/opencode/AGENTS.md'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $unmanagedUser)) | Out-Null
    $userBytes = [Text.Encoding]::UTF8.GetBytes("User-owned messaging instruction: keep exact bytes.`r`nNot a Toolkit section.`n")
    [IO.File]::WriteAllBytes($unmanagedUser, $userBytes)
    $ownerConfig = Join-Path $fakeHome '.config/opencode/opencode.jsonc'
    $ownerConfigBytes = [Text.Encoding]::UTF8.GetBytes("// Owner configuration; installer must not merge it.`r`n{ `"plugins`": [`"owner-plugin`"] }`n")
    [IO.File]::WriteAllBytes($ownerConfig, $ownerConfigBytes)
    $installed = & $installer -Scope User -UserHome $fakeHome | ConvertFrom-Json
    if ($installed.mode -ne 'installed' -or $installed.files.Count -lt 20) { throw 'Fake-user install failed.' }
    $manifest = Get-Content -Raw -LiteralPath $installed.manifest | ConvertFrom-Json
    if ($manifest.files.Count -ne $installed.files.Count) { throw 'Bundle ledger incomplete.' }
    Assert-NativeAssets $installed $manifest
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($ownerConfig)) -cne [Convert]::ToHexString($ownerConfigBytes)) { throw 'Installing an auto-discovered v2 plugin changed owner configuration.' }
    foreach ($reference in @('GETTING-STARTED.md', 'RUNTIME.md', 'SUPPORT.md', 'PRIVACY.md', 'CLI.md', 'COMMUNICATION.md', 'PROTOCOL.md', 'MIGRATION.md', 'MCP.md', 'VISUAL-GUIDE.html', 'HARNESS-CONTRACT.md', 'NAMED-HARNESSES.md', 'LIFECYCLE.md', 'STATE.md', 'RELEASE-WALKTHROUGH.md')) {
        $path = Join-Path $installed.runtime "docs/$reference"
        $managed = @($manifest.files | Where-Object { $_.path -eq $path })
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or $managed.Count -ne 1 -or (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash -ne $managed[0].sha256) { throw "Installed reference missing from manifest or hash differs: $reference" }
    }
    $helpText = (& (Join-Path $installed.runtime 'coord.ps1') help -Root $project) -join "`n"
    if (-not (Test-Path -LiteralPath (Join-Path $installed.runtime 'lifecycle.ps1')) -or -not $helpText.Contains('assignment-close') -or -not $helpText.Contains('evidence-release')) { throw 'Installed lifecycle helper/commands missing.' }
    if(-not(Test-Path -LiteralPath (Join-Path $installed.runtime 'task-actions.ps1')) -or -not $helpText.Contains('task-ask') -or -not $helpText.Contains('lane-takeover') -or -not $helpText.Contains('lane-close')){throw 'Installed dialogue/control interface is incomplete.'}
    foreach ($reference in @('docs/CLI.md', 'docs/HARNESS-CONTRACT.md')) { if (-not $helpText.Contains($reference)) { throw "Installed help does not resolve $reference" } }
    $commandReference = Get-Content -Raw -LiteralPath (Join-Path $installed.runtime 'docs/CLI.md')
    foreach ($required in @(' init -Root ', ' discover -Root ', ' adopt -Root ', ' new -Root ', ' assign -Root ', ' report -Root ', ' assignment-status -Root ', ' report-retry -Root ', ' -Status blocked', '30-minute', 'shared-message_read_reply')) {
        if (-not $commandReference.Contains($required)) { throw "Installed command reference lacks $required" }
    }
    $namedReference = Join-Path $installed.runtime 'docs/NAMED-HARNESSES.md'
    $namedText = Get-Content -Raw -LiteralPath $namedReference
    if (-not $commandReference.Contains('docs/NAMED-HARNESSES.md') -or -not $namedText.Contains('staged source-only binding') -or -not $namedText.Contains('actual CLI extension discovery/reload and live delivery remain **unverified**') -or -not $namedText.Contains('registerCopilotSource({ configPath, backendPath })') -or -not $namedText.Contains('Codex') -or -not $namedText.Contains('Claude Code') -or -not $namedText.Contains('GitHub Copilot CLI')) { throw 'Named harness capability guidance not visible from installed CLI.' }
    $package = Get-Content -Raw -LiteralPath (Join-Path $root 'package-files.json') | ConvertFrom-Json
    if (@($package.files | Where-Object { $_.area -notin @('runtime', 'opencode') -or ($_.area -eq 'opencode' -and $_.target -match 'codex|claude|copilot' -and $_.target -notmatch '^coordination/runtime/') -or $_.target -match 'claude|\.github/extensions' }).Count -ne 0) { throw 'Unproven harness binding or automatic Copilot extension registration packaged.' }
    if (@($package.files | Where-Object { $_.source -eq 'adapters/codex/peer-queue.ps1' -and $_.area -eq 'runtime' -and $_.target -eq 'adapters/codex/peer-queue.ps1' }).Count -ne 1) { throw 'Codex peer queue adapter is not packaged exactly once.' }
    if (@($package.files | Where-Object { $_.source -eq 'adapters/opencode/peer-return.ps1' -and $_.area -eq 'runtime' -and $_.target -eq 'adapters/opencode/peer-return.ps1' }).Count -ne 1) { throw 'OpenCode peer return adapter is not packaged exactly once.' }
    $registration = Get-Content -Raw -LiteralPath $installed.registration | ConvertFrom-Json
    $visibleRuntime = Join-Path $fakeHome '.config/opencode/coordination/runtime'
    if (-not $registration.scriptPath.EndsWith('coordination\runtime\session-mcp-native.ps1') -or -not (Test-Path -LiteralPath $registration.scriptPath) -or -not (Test-Path -LiteralPath $registration.configPath) -or -not (Test-Path -LiteralPath (Join-Path $visibleRuntime 'Dotbridge.psm1')) -or -not (Test-Path -LiteralPath (Join-Path $visibleRuntime 'CopilotSource.ps1'))) { throw 'Visible User native registration is not self-contained.' }
    & pwsh -NoProfile -Command "`$ErrorActionPreference='Stop'; Import-Module -Force -DisableNameChecking '$($visibleRuntime.Replace("'","''"))\Dotbridge.psm1'" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Installed visible Dotbridge module failed to import.' }
    $visibleCore=Join-Path $fakeHome '.config/opencode/coordination/runtime/core'
    $coreFiles=@('coord.ps1','relay.ps1','followup.ps1','opencode-session.ps1','codex-queue.ps1','lifecycle.ps1','task-actions.ps1','supervise.ps1','receipt-runner.ps1','config.schema.json','docs/GETTING-STARTED.md','docs/RUNTIME.md','docs/SUPPORT.md','docs/PRIVACY.md','docs/CLI.md','docs/COMMUNICATION.md','docs/PROTOCOL.md','docs/MIGRATION.md','docs/HARNESS-CONTRACT.md','docs/LIFECYCLE.md','docs/STATE.md','docs/NAMED-HARNESSES.md','docs/RELEASE-WALKTHROUGH.md','docs/RELEASE-CHECKLIST.md')
    foreach($relative in $coreFiles){$installedCore=Join-Path $visibleCore $relative;$sourceCore=Join-Path $root $(if($relative -like 'docs/*'){$relative}else{"bin/$relative"});if($relative -eq 'config.schema.json'){$sourceCore=Join-Path $root 'schemas/config.schema.json'};if(-not(Test-Path -LiteralPath $installedCore) -or (Get-FileHash -LiteralPath $installedCore -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $sourceCore -Algorithm SHA256).Hash){throw "Visible User core asset missing or hash differs: $relative"}}
    $coreHelp=(& (Join-Path $visibleCore 'coord.ps1') help -Root $project)-join "`n"
    if(-not $coreHelp.Contains('assignment-handoff') -or -not $coreHelp.Contains('task-accept')){throw 'Installed visible User core help is incomplete.'}
    $relayHelp = (& (Join-Path $visibleCore 'relay.ps1') help) -join "`n"
    if (-not $relayHelp.Contains('announce') -or -not $relayHelp.Contains('No task state, coordinator, watcher')) { throw 'Installed coordinator-free relay help is missing.' }
    foreach ($name in @('coordinate-work','coordinate-lane','session-communication')) {
        $portableSkill = Join-Path $installed.runtime "skills/$name/SKILL.md"
        if (-not (Test-Path -LiteralPath $portableSkill)) { throw "Tool-neutral portable skill missing: $name" }
    }
    $durableRelayState = Join-Path $temp 'independent-relay-state'
    $announced = & (Join-Path $visibleCore 'relay.ps1') announce -StateHome $durableRelayState -Label install-check -Session ses_install_fixture -Server http://127.0.0.1:1 | ConvertFrom-Json
    if (-not $announced.id -or (Test-Path -LiteralPath (Join-Path $durableRelayState '.coordination/config.json'))) { throw 'Installed relay requires coordinator state or failed ordinary announcement.' }
    $peer = Get-Content -Raw -LiteralPath $installed.peerRegistration | ConvertFrom-Json
    $peerUri = ([uri]$peer.adapterPath).AbsoluteUri.Replace("'","%27")
    & node --input-type=module -e "await import('$peerUri');" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Installed visible peer adapter failed to import.' }
    if (-not $peer.adapterPath.EndsWith('coordination\runtime\adapters\opencode\peer-send.mjs') -or -not (Test-Path -LiteralPath $peer.adapterPath) -or -not (Test-Path -LiteralPath $peer.configPath) -or -not (Test-Path -LiteralPath (Join-Path $installed.openCode 'tools/peer-message.ts')) -or -not (Test-Path -LiteralPath (Join-Path $fakeHome '.config/opencode/coordination/runtime/adapters/peer-state.mjs')) -or -not (Test-Path -LiteralPath (Join-Path $fakeHome '.config/opencode/coordination/runtime/adapters/codex/hook-peer.mjs')) -or -not (Test-Path -LiteralPath (Join-Path $fakeHome '.config/opencode/coordination/runtime/adapters/codex/local-proxy.mjs'))) { throw 'Visible User peer runtime installation is incomplete.' }
    if ((Get-Content -Raw -LiteralPath $peer.configPath | ConvertFrom-Json).enabled -ne $false) { throw 'Peer install silently enabled messaging.' }
    foreach($relative in @('mcp/bridge.ps1','mcp/codex-source.ps1','mcp/profile.template.json','adapters/dot/codex-source-client.mjs')){if(-not(Test-Path -LiteralPath (Join-Path $installed.runtime $relative))){throw 'Dot product runtime asset is missing.'}}
    $dotTemplate=Get-Content -Raw -LiteralPath (Join-Path $installed.runtime 'mcp/profile.template.json')|ConvertFrom-Json
    if(@($dotTemplate.allowlist).Count -ne 0 -or $dotTemplate.messaging.enabled -ne $false -or -not $dotTemplate.messaging.requireRecipientSubscription){throw 'Dot template must be disabled, recipient-guarded and free of management IDs.'}
    if ((Test-Path -LiteralPath (Join-Path $fakeHome '.codex/hooks.json')) -or (Test-Path -LiteralPath (Join-Path $project '.codex/hooks.json'))) { throw 'Bundle install activated Codex hooks.' }
    $profile = Get-Content -Raw -LiteralPath $registration.configPath | ConvertFrom-Json
    if ($profile.messaging.enabled -or $profile.events.enabled -or @($profile.allowlist).Count -ne 0 -or @($profile.messaging.sources).Count -ne 0 -or @($profile.messaging.codexSources).Count -ne 0) { throw 'Template profile must be disabled and unenrolled.' }
    $legacyProfilePath = Join-Path $installed.runtime 'mcp/config.json'
    $legacyProfileBytes = [Text.Encoding]::UTF8.GetBytes((Get-Content -Raw -LiteralPath $legacyProfilePath) + "`n")
    [IO.File]::WriteAllBytes($legacyProfilePath, $legacyProfileBytes)
    $malformedProfilePath = Join-Path $temp 'malformed-profile-home'
    [IO.Directory]::CreateDirectory($malformedProfilePath) | Out-Null
    $malformed = & $installer -Scope User -UserHome $malformedProfilePath | ConvertFrom-Json
    $malformedConfig = Join-Path $malformed.runtime 'mcp/config.json'
    [IO.File]::WriteAllText($malformedConfig, '{"schemaVersion":1}')
    $malformedPreview = & $installer -Scope User -UserHome $malformedProfilePath -Preview | ConvertFrom-Json
    if (@($malformedPreview.files | Where-Object { $_.path -eq $malformedConfig -and $_.action -eq 'conflict' }).Count -ne 1) { throw 'Malformed legacy profile did not remain a conflict.' }
    $tools = Join-Path $fakeHome '.config/opencode/tools/shared-message.ts'
    $skill = Join-Path $fakeHome '.config/opencode/skills/coordinate-lane/SKILL.md'
    $workSkill = Join-Path $fakeHome '.config/opencode/skills/coordinate-work/SKILL.md'
    $agent = Join-Path $fakeHome '.config/opencode/agents/coordinator.md'
    if (-not (Select-String -LiteralPath $tools -Pattern 'get_message_status' -Quiet) -or -not (Select-String -LiteralPath $skill -Pattern 'read_reply' -Quiet) -or -not (Select-String -LiteralPath $agent -Pattern '30-minute' -Quiet)) { throw 'Fresh installed guidance or tools undiscoverable.' }
    $harnessText = Get-Content -Raw -LiteralPath (Join-Path $installed.runtime 'docs/HARNESS-CONTRACT.md')
    $workText = Get-Content -Raw -LiteralPath $workSkill
    $laneText = Get-Content -Raw -LiteralPath $skill
    foreach ($marker in @('native-bound OpenCode sessions beyond the pinned management sessions', 'restricted to the originating session', 'separately authorized `message_reply`', 'platform approval reply-to attribution')) { if (-not $harnessText.Contains($marker)) { throw "Installed source/management guidance lacks $marker" } }
    foreach ($guide in @($workText,$laneText)) { foreach ($marker in @('source eligibility', 'alone grants', 'separately authorized exact-message reply')) { if (-not $guide.Contains($marker)) { throw "Installed role guidance lacks $marker" } } }
    if (-not $workText.Contains('pinned management/session-control routes') -or -not $laneText.Contains('Management remains pinned')) { throw 'Installed role guidance widened management.' }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($unmanagedUser)) -cne [Convert]::ToHexString($userBytes)) { throw 'User-owned guidance changed on install.' }
    $visibleProfile = Join-Path $fakeHome '.config/opencode/coordination/bridge.json'
    $visibleBytes = [Text.Encoding]::UTF8.GetBytes((Get-Content -Raw -LiteralPath $visibleProfile) + "`n")
    [IO.File]::WriteAllBytes($visibleProfile, $visibleBytes)
    $visiblePeerProfile = Join-Path $fakeHome '.config/opencode/coordination/peer-profile.json'
    $configuredPeer = Get-Content -Raw -LiteralPath $visiblePeerProfile | ConvertFrom-Json
    $configuredPeer.workspace = $fakeHome
    $configuredPeer.sourceSessionIds = @('ses_configuredpeer0001')
    $configuredPeer.stateDirectory = Join-Path $fakeHome '.coordination/peer-state'
    $configuredPeer.codexPath = 'C:\Fake\codex.exe'
    $configuredPeer.recipient.workspace = $fakeHome
    $visiblePeerBytes = [Text.Encoding]::UTF8.GetBytes(($configuredPeer | ConvertTo-Json -Depth 10))
    [IO.File]::WriteAllBytes($visiblePeerProfile, $visiblePeerBytes)
    $registration.scriptPath = Join-Path $installed.runtime 'mcp/session-mcp-native.ps1'
    $registration.configPath = $visibleProfile
    [IO.File]::WriteAllText($installed.registration, ($registration | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    $boundPreview = & $installer -Scope User -UserHome $fakeHome -Preview | ConvertFrom-Json
    if (@($boundPreview.files | Where-Object { $_.path -eq $installed.registration -and $_.action -eq 'migrate-binding' }).Count -ne 1 -or @($boundPreview.files | Where-Object { $_.path -eq $legacyProfilePath -and $_.action -eq 'preserve-profile' }).Count -ne 1 -or @($boundPreview.files | Where-Object { $_.path -eq $visiblePeerProfile -and $_.action -eq 'preserve-profile' }).Count -ne 1) { throw 'Visible User binding or configured profiles were not preserved in preview.' }
    $null = & $installer -Scope User -UserHome $fakeHome
    $boundRegistration = Get-Content -Raw -LiteralPath $installed.registration | ConvertFrom-Json
    if (-not $boundRegistration.scriptPath.EndsWith('coordination\runtime\session-mcp-native.ps1') -or $boundRegistration.configPath -ne $visibleProfile -or [Convert]::ToHexString([IO.File]::ReadAllBytes($visibleProfile)) -cne [Convert]::ToHexString($visibleBytes) -or [Convert]::ToHexString([IO.File]::ReadAllBytes($visiblePeerProfile)) -cne [Convert]::ToHexString($visiblePeerBytes) -or [Convert]::ToHexString([IO.File]::ReadAllBytes($legacyProfilePath)) -cne [Convert]::ToHexString($legacyProfileBytes)) { throw 'Visible User bridge binding or profile changed on update.' }
    $second = & $installer -Scope User -UserHome $fakeHome -Preview | ConvertFrom-Json
    if (@($second.files | Where-Object { $_.action -notin @('unchanged','preserve-binding','preserve-profile') }).Count -ne 0 -or [Convert]::ToHexString([IO.File]::ReadAllBytes($unmanagedUser)) -cne [Convert]::ToHexString($userBytes)) { throw 'Idempotent preview changed managed or user-owned guidance.' }
    [IO.File]::AppendAllText($tools, "`n// user modification`n")
    $installedCli = Join-Path $installed.runtime 'docs/CLI.md'
    [IO.File]::AppendAllText($installedCli, "`nUser-owned CLI notes`n")
    [IO.File]::AppendAllText($namedReference, "`nUser-owned named harness notes`n")
    $visibleCoreCoord=Join-Path $visibleCore 'coord.ps1'
    [IO.File]::AppendAllText($visibleCoreCoord, "`n# user core modification`n")
    $conflict = & $installer -Scope User -UserHome $fakeHome -Preview | ConvertFrom-Json
    if (@($conflict.files | Where-Object action -eq 'conflict').Count -ne 4) { throw 'Modified target, command references, or visible core not identified.' }
    $failed = $false
    try { $null = & $installer -Scope User -UserHome $fakeHome } catch { $failed = $true }
    if (-not $failed -or -not (Select-String -LiteralPath $tools -Pattern 'user modification' -Quiet) -or -not (Select-String -LiteralPath $installedCli -Pattern 'User-owned CLI notes' -Quiet) -or -not (Select-String -LiteralPath $namedReference -Pattern 'User-owned named harness notes' -Quiet) -or -not (Select-String -LiteralPath $visibleCoreCoord -Pattern 'user core modification' -Quiet)) { throw 'Modified target not preserved on reinstall.' }
    $removed = & $uninstaller -Scope User -UserHome $fakeHome | ConvertFrom-Json
    if (@($removed.files | Where-Object action -eq 'keep-modified').Count -ne 4 -or -not (Test-Path -LiteralPath $tools) -or -not (Test-Path -LiteralPath $installedCli) -or -not (Test-Path -LiteralPath $namedReference) -or -not (Test-Path -LiteralPath $visibleCoreCoord) -or -not (Test-Path -LiteralPath $installed.registration) -or -not (Test-Path -LiteralPath $visibleProfile) -or -not (Test-Path -LiteralPath $visiblePeerProfile) -or -not (Test-Path -LiteralPath $legacyProfilePath) -or (Test-Path -LiteralPath $skill)) { throw 'Uninstall failed to preserve modified command references, visible core/profiles, legacy profile, or remove clean guidance.' }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($unmanagedUser)) -cne [Convert]::ToHexString($userBytes)) { throw 'User-owned guidance changed on uninstall.' }
    if (-not (Test-Path -LiteralPath (Join-Path $durableRelayState 'participants.json'))) { throw 'Uninstall removed external relay state.' }
    $secondInstall = & $installer -Scope User -UserHome $secondHome | ConvertFrom-Json
    $secondManifest = Get-Content -Raw -LiteralPath $secondInstall.manifest | ConvertFrom-Json
    $modifiedObsolete = Join-Path $secondInstall.runtime 'obsolete-local.txt'
    [IO.File]::WriteAllText($modifiedObsolete, 'original managed content')
    $oldHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $modifiedObsolete).Hash
    $secondManifest.files = @($secondManifest.files) + @([ordered]@{ path = $modifiedObsolete; sha256 = $oldHash })
    [IO.File]::WriteAllText($secondInstall.manifest, ($secondManifest | ConvertTo-Json -Depth 10))
    [IO.File]::WriteAllText($modifiedObsolete, 'user modification of obsolete file')
    $secondPreview = & $installer -Scope User -UserHome $secondHome -Preview | ConvertFrom-Json
    if (@($secondPreview.files | Where-Object { $_.path -eq $modifiedObsolete -and $_.action -eq 'keep-modified' }).Count -ne 1) { throw 'Modified obsolete user file preview failed.' }
    $null = & $installer -Scope User -UserHome $secondHome
    $retainedManifest = Get-Content -Raw -LiteralPath $secondInstall.manifest | ConvertFrom-Json
    if (-not (Test-Path -LiteralPath $modifiedObsolete) -or @($retainedManifest.files | Where-Object { $_.path -eq $modifiedObsolete -and $_.sha256 -eq $oldHash }).Count -ne 1) { throw 'Modified obsolete user file lost or became untracked after update.' }
    $secondRemoved = & $uninstaller -Scope User -UserHome $secondHome | ConvertFrom-Json
    if (-not (Test-Path -LiteralPath $modifiedObsolete) -or @($secondRemoved.files | Where-Object { $_.path -eq $modifiedObsolete -and $_.action -eq 'keep-modified' }).Count -ne 1) { throw 'Modified obsolete user file lost during uninstall.' }
    $unmanagedProject = Join-Path $project '.opencode/AGENTS.md'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $unmanagedProject)) | Out-Null
    $projectBytes = [Text.Encoding]::UTF8.GetBytes("Project-owned note: leave explicit messaging choices to owner.`n")
    [IO.File]::WriteAllBytes($unmanagedProject, $projectBytes)
    $projectInstalled = & $installer -Target $project | ConvertFrom-Json
    if ($projectInstalled.scope -ne 'Project' -or -not (Test-Path -LiteralPath $projectInstalled.manifest) -or -not (Test-Path -LiteralPath (Join-Path $project '.opencode/commands/coordinate.md'))) { throw 'Default project install missing required assets.' }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($unmanagedProject)) -cne [Convert]::ToHexString($projectBytes)) { throw 'Project-owned guidance changed on install.' }
    $projectPeerProfile = Join-Path $project '.coordination/opencode-peer-profile.json'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $projectPeerProfile)) | Out-Null
    $projectPeer = @{schemaVersion=1;enabled=$false;workspace=$project;sourceSessionIds=@('ses_projectpeer0001');stateDirectory=(Join-Path $project '.coordination/peer-state');codexPath='C:\Fake\codex.exe';recipient=@{alias='project-codex';harness='codex';threadId='00000000-0000-0000-0000-000000000000';workspace=$project}}
    $projectPeerBytes=[Text.Encoding]::UTF8.GetBytes(($projectPeer|ConvertTo-Json -Depth 10));[IO.File]::WriteAllBytes($projectPeerProfile,$projectPeerBytes)
    $projectPeerRegistration = Get-Content -Raw -LiteralPath $projectInstalled.peerRegistration | ConvertFrom-Json
    $projectPeerRegistration.adapterPath = $projectPeerRegistration.adapterPath.Replace('\','/')
    $projectPeerRegistration.configPath=$projectPeerProfile
    [IO.File]::WriteAllText($projectInstalled.peerRegistration,($projectPeerRegistration|ConvertTo-Json -Depth 10),[Text.UTF8Encoding]::new($false))
    $projectBoundPreview=& $installer -Scope Project -Target $project -Preview|ConvertFrom-Json
    if(@($projectBoundPreview.files|Where-Object {$_.path -eq $projectInstalled.peerRegistration -and $_.action -eq 'preserve-peer-binding'}).Count -ne 1){throw 'Configured Project peer binding was not preserved in preview.'}
    $null=& $installer -Scope Project -Target $project
    if((Get-Content -Raw -LiteralPath $projectInstalled.peerRegistration|ConvertFrom-Json).configPath -ne $projectPeerProfile -or [Convert]::ToHexString([IO.File]::ReadAllBytes($projectPeerProfile)) -cne [Convert]::ToHexString($projectPeerBytes)){throw 'Configured Project peer binding/profile changed on update.'}
    $projectManifest = Get-Content -Raw -LiteralPath $projectInstalled.manifest | ConvertFrom-Json
    Assert-NativeAssets $projectInstalled $projectManifest
    foreach ($reference in @('CLI.md', 'MCP.md', 'HARNESS-CONTRACT.md', 'NAMED-HARNESSES.md')) {
        $path = Join-Path $projectInstalled.runtime "docs/$reference"
        $managed = @($projectManifest.files | Where-Object { $_.path -eq $path })
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or $managed.Count -ne 1 -or (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash -ne $managed[0].sha256) { throw "Project reference missing from manifest or hash differs: $reference" }
    }
    $state = Join-Path $project '.coordination/assignments/keep.json'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $state)) | Out-Null
    [IO.File]::WriteAllText($state, 'keep coordination state')
    $projectManifest = Get-Content -Raw -LiteralPath $projectInstalled.manifest | ConvertFrom-Json
    $obsolete = Join-Path $projectInstalled.runtime 'obsolete.txt'
    [IO.File]::WriteAllText($obsolete, 'unchanged managed file')
    $projectManifest.files = @($projectManifest.files) + @([ordered]@{ path = $obsolete; sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $obsolete).Hash })
    [IO.File]::WriteAllText($projectInstalled.manifest, ($projectManifest | ConvertTo-Json -Depth 10))
    $projectGuide = Join-Path $project '.opencode/skills/coordinate-work/SKILL.md'
    $pristineGuide = [IO.File]::ReadAllBytes($projectGuide)
    [IO.File]::AppendAllText($projectGuide, "`nlocal change`n")
    $refused = $false
    try { $null = & $installer -Scope Project -Target $project } catch { $refused = $true }
    if (-not $refused -or -not (Test-Path -LiteralPath $obsolete)) { throw 'Conflict preflight removed an obsolete file before refusing the update.' }
    [IO.File]::WriteAllBytes($projectGuide, $pristineGuide)
    $obsoletePreview = & $installer -Scope Project -Target $project -Preview | ConvertFrom-Json
    if (-not (Test-Path -LiteralPath $obsolete) -or @($obsoletePreview.files | Where-Object { $_.path -eq $obsolete -and $_.action -eq 'remove-obsolete' }).Count -ne 1) { throw 'Obsolete project file preview wrote files or omitted removal.' }
    $null = & $installer -Scope Project -Target $project
    $projectUpdatedManifest = Get-Content -Raw -LiteralPath $projectInstalled.manifest | ConvertFrom-Json
    if ((Test-Path -LiteralPath $obsolete) -or @($projectUpdatedManifest.files | Where-Object path -eq $obsolete).Count -ne 0 -or -not (Test-Path -LiteralPath $state)) { throw 'Update failed to remove unchanged obsolete managed file while preserving coordination state.' }
    $projectRemoved = & $uninstaller -Scope Project -Target $project | ConvertFrom-Json
    if ((Test-Path -LiteralPath $projectInstalled.manifest) -or -not (Test-Path -LiteralPath $state) -or -not (Test-Path -LiteralPath $projectInstalled.peerRegistration) -or -not (Test-Path -LiteralPath $projectPeerProfile) -or (Test-Path -LiteralPath (Join-Path $projectInstalled.runtime 'docs/NAMED-HARNESSES.md'))) { throw 'Project uninstall removed coordination state, configured peer binding/profile, or retained clean guidance/manifest.' }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($unmanagedProject)) -cne [Convert]::ToHexString($projectBytes)) { throw 'Project-owned guidance changed on uninstall.' }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($ownerConfig)) -cne [Convert]::ToHexString($ownerConfigBytes)) { throw 'Uninstall changed owner plugin configuration.' }
    'PASS: fake-user/project install and uninstall, v2 source plugin/legacy assets and optional Codex host hashes/imports, unchanged owner plugin configuration, explicit source versus pinned management guidance, unmanaged user/project guidance byte preservation, named-harness help, obsolete-file update, modified files, coordination state, native registration, preview and conflict refusal'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
