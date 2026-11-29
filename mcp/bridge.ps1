[CmdletBinding()]
param(
    [ValidateSet('setup','enroll','bind','enable','status','doctor','repair')][string]$Action='status',
    [string]$Config='', [string]$StateDirectory='', [string]$Recipient='dot-main',
    [string]$OpenCodeServer='http://127.0.0.1:9', [string]$PasswordEnv='COORD_MESSAGING_PASSWORD_UNCONFIGURED',
    [ValidateSet('opencode','codex')][string]$Harness='opencode',
    [string]$Session='', [string]$Directory='', [string]$Registration='',
    [ValidateSet('disabled','https')][string]$CallbackMode='https',
    [string]$PackageRoot='', [ValidateSet('Project','User')][string]$Scope='Project',
    [string]$Target=(Get-Location).Path, [string]$UserHome=[Environment]::GetFolderPath('UserProfile'),
    [switch]$Apply
)
$ErrorActionPreference='Stop'
function Absolute([string]$Value) {
    if (-not $Value -or -not [IO.Path]::IsPathRooted($Value)) { throw 'An explicit absolute path is required.' }
    [IO.Path]::GetFullPath($Value)
}
function Assert-NoLink([string]$Path) {
    for ($cursor=$Path; $cursor; $cursor=Split-Path -Parent $cursor) {
        if ((Test-Path -LiteralPath $cursor) -and ((Get-Item -Force -LiteralPath $cursor).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Linked configuration or registration paths are refused.' }
        if ($cursor -eq [IO.Path]::GetPathRoot($cursor)) { break }
    }
}
function Write-Reviewed([string]$Path,$Value,[string]$ExpectedHash='') {
    Assert-NoLink $Path
    if ($ExpectedHash) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -cne $ExpectedHash) { throw 'Target changed after review/preflight.' }
    } elseif (Test-Path -LiteralPath $Path) { throw 'Setup refuses an existing target.' }
    Write-DotbridgeJson $Path $Value
}
function Public-Config($Value) {
    $copy=@{}; foreach($key in $Value.Keys){if(-not ([string]$key).StartsWith('_')){$copy[$key]=$Value[$key]}}; $copy
}
function Get-OpenCodeSourceWorker {
    if($Scope -ne 'User'){return (Join-Path $PSScriptRoot 'session-mcp-native.ps1')}
    $userHomePath=Absolute $UserHome
    $worker=Join-Path $userHomePath '.config/opencode/coordination/runtime/session-mcp-native.ps1'
    if(-not(Test-Path -LiteralPath $worker -PathType Leaf)){throw 'Installed visible User source worker is missing; review/update the User package before binding.'}
    $worker
}
if ($Action -eq 'repair') {
    $package=Absolute $PackageRoot
    if (-not (Test-Path -LiteralPath (Join-Path $package 'install.ps1') -PathType Leaf) -or -not (Test-Path -LiteralPath (Join-Path $package 'package-files.json') -PathType Leaf)) { throw 'Repair requires an explicitly chosen approved toolkit package containing install.ps1 and package-files.json.' }
    $runtime=if($Scope -eq 'User'){Join-Path (Absolute $UserHome) 'AppData/Local/opencode-coordination-toolkit'}else{Join-Path (Absolute $Target) '.coordination-toolkit'}
    $openCode=if($Scope -eq 'User'){Join-Path (Absolute $UserHome) '.config/opencode'}else{Join-Path (Absolute $Target) '.opencode'}
    $ledger=Join-Path $runtime 'install-manifest.json'
    if(-not(Test-Path -LiteralPath $ledger -PathType Leaf)){
        if($Apply){throw 'No installed manifest exists. Review and run the ordinary installer instead of guessing a repair.'}
        & (Join-Path $package 'install.ps1') -Scope $Scope -Target $Target -UserHome $UserHome -Preview
        exit
    }
    Assert-NoLink $ledger
    $installed=Get-Content -Raw -LiteralPath $ledger|ConvertFrom-Json -Depth 25
    if($installed.schemaVersion -ne 2 -or $installed.scope -cne $Scope -or $installed.runtime -cne $runtime -or $installed.openCode -cne $openCode){throw 'Installed manifest does not match the explicit repair target.'}
    $sources=@{}
    foreach($entry in (Get-Content -Raw -LiteralPath (Join-Path $package 'package-files.json')|ConvertFrom-Json).files){
        if($entry.source -notmatch '^[A-Za-z0-9._/-]+$' -or $entry.target -notmatch '^[A-Za-z0-9._/-]+$' -or $entry.source -match '(^|/)\.\.(/|$)' -or $entry.target -match '(^|/)\.\.(/|$)' -or $entry.area -notin @('runtime','opencode')){throw 'Invalid approved-package file mapping.'}
        $base=if($entry.area -eq 'runtime'){$runtime}else{$openCode}
        $sources[[IO.Path]::GetFullPath((Join-Path $base $entry.target))]=Join-Path $package $entry.source
    }
    $plan=@();$restore=@();$seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach($entry in $installed.files){
        $file=Absolute ([string]$entry.path)
        if(-not $seen.Add($file) -or [string]$entry.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or -not($file.StartsWith(($runtime+'\'),[StringComparison]::OrdinalIgnoreCase) -or $file.StartsWith(($openCode+'\'),[StringComparison]::OrdinalIgnoreCase))){throw 'Invalid repair ledger target.'}
        Assert-NoLink $file
        $repairAction=if(Test-Path -LiteralPath $file -PathType Leaf){if((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ieq $entry.sha256){'present'}else{'keep-modified'}}elseif(-not $sources.ContainsKey($file)){'requires-bind-or-original-package'}elseif(-not(Test-Path -LiteralPath $sources[$file] -PathType Leaf)){'package-file-missing'}elseif((Get-FileHash -LiteralPath $sources[$file] -Algorithm SHA256).Hash -ine $entry.sha256){'package-version-mismatch'}else{'restore'}
        $plan+=@{path=$file;action=$repairAction}
        if($repairAction -eq 'restore'){$restore+=@{path=$file;source=$sources[$file];sha256=[string]$entry.sha256}}
    }
    if($Apply){foreach($item in $restore){if(Test-Path -LiteralPath $item.path){throw 'Repair target appeared after preview.'};Assert-NoLink $item.path;$bytes=[IO.File]::ReadAllBytes($item.source);if([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $item.sha256){throw 'Approved repair source changed.'};[IO.Directory]::CreateDirectory((Split-Path -Parent $item.path))|Out-Null;[IO.File]::WriteAllBytes($item.path,$bytes)}}
    @{mode=if($Apply){'repaired-missing'}else{'repair-preview'};files=$plan;restored=if($Apply){$restore.Count}else{0};modifiedFilesPreserved=$true;runtimeActivated=$false}|ConvertTo-Json -Depth 12
    exit
}
Import-Module (Join-Path $PSScriptRoot 'Dotbridge.psm1') -Force -DisableNameChecking
$configPath=Absolute $Config
Assert-NoLink $configPath
if ($Action -eq 'setup') {
    $state=Absolute $StateDirectory; Assert-NoLink $state
    if(Test-Path -LiteralPath $configPath){throw 'Choose a new profile path; setup never overwrites existing configuration.'}
    $template=Join-Path $PSScriptRoot 'profile.template.json'
    if(-not(Test-Path -LiteralPath $template)){$template=Join-Path (Split-Path -Parent $PSScriptRoot) 'adapters/opencode/source-profile.template.json'}
    $value=Get-Content -Raw -LiteralPath $template | ConvertFrom-Json -AsHashtable -Depth 30
    $value.events.stateDirectory=$state; $value.messaging.recipient=$Recipient
    $value.opencode.url=$OpenCodeServer; $value.opencode.passwordEnv=$PasswordEnv
    $null=($value|ConvertTo-Json -Depth 30)|Test-Json -SchemaFile (Join-Path $PSScriptRoot 'config.schema.json') -ErrorAction Stop
    if($Apply){Write-Reviewed $configPath $value}
    @{action='setup';applied=[bool]$Apply;config=$configPath;messagingEnabled=$false;managementPins=0;runtimeStarted=$false}|ConvertTo-Json
    exit
}
$configHash=(Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash
$bridge=Read-DotbridgeConfig $configPath
if($Action -in @('status','doctor')) {
    $subscriptions=@(Get-DotbridgeActiveSubscriptions $bridge | Where-Object { $_.name -ceq 'message.to_dot' -and [string]$_.arguments.recipient -ceq [string]$bridge.messaging.recipient })
    $heartbeat=Read-DotbridgeJson (Get-DotbridgeStatePath $bridge 'notifier-heartbeat.json')
    $notifier='not-observed'; $age=$null
    if($heartbeat){
        try{$age=[math]::Max(0,([DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse([string]$heartbeat.at)).TotalSeconds);$notifier=if($age -gt [math]::Max(30,3*[int]$heartbeat.intervalSeconds)){'stale-tick'}elseif($heartbeat.watch){'recent-watch-tick'}else{'last-tick-only'}}catch{$notifier='unreadable-tick'}
    }
    $sources=@((Get-DotbridgeProperty $bridge.messaging 'sources' @()))
    $codex=@((Get-DotbridgeProperty $bridge.messaging 'codexSources' @()))
    $issues=@()
    if(-not $bridge.messaging.enabled){$issues+='messaging-disabled'}
    $sourcePolicy=[string](Get-DotbridgeProperty $bridge.messaging 'sourcePolicy' 'pinned')
    if(($sources.Count+$codex.Count) -eq 0 -and $sourcePolicy -ne 'all-sessions'){$issues+='no-enrolled-first-release-source'}
    if(-not $bridge.events.enabled){$issues+='events-disabled'}
    if([string]$bridge.events.callbackMode -eq 'disabled'){$issues+='callbacks-disabled'}
    if($subscriptions.Count -eq 0){$issues+='no-active-recipient-subscription'}
    if($notifier -ne 'recent-watch-tick'){$issues+='notifier-not-currently-observed'}
    $credentialAvailable=[bool][Environment]::GetEnvironmentVariable([string]$bridge.opencode.passwordEnv)
    if($sources.Count -and -not $credentialAvailable){$issues+='opencode-credential-reference-unavailable'}
    $missing=@('Dotbridge.psm1','ExplicitMessaging.ps1','session-mcp-native.ps1','codex-source.ps1','notify.ps1','config.schema.json','PinnedHttps.cs') | Where-Object {-not(Test-Path -LiteralPath (Join-Path $PSScriptRoot $_) -PathType Leaf)}
    if(@($missing).Count){$issues+='missing-runtime-components'}
    @{action=$Action;config=$configPath;messagingEnabled=[bool]$bridge.messaging.enabled;sourcePolicy=$sourcePolicy;sourceCounts=@{opencode=$sources.Count;codex=$codex.Count};managementPins=@($bridge.allowlist).Count;callbackMode=[string]$bridge.events.callbackMode;activeRecipientSubscriptions=$subscriptions.Count;notifierState=$notifier;lastTickAgeSeconds=$age;cloudConnection='not-observed';nativeOriginQualification='not-attested-by-status';opencodeCredentialReferenceAvailable=$credentialAvailable;credentialAvailabilityScope='current-process-only';missingComponents=@($missing);issues=$issues;statusReadsEnqueue=$false}|ConvertTo-Json -Depth 10
    exit
}
if($Action -eq 'enable') {
    if((@((Get-DotbridgeProperty $bridge.messaging 'sources' @())).Count+@((Get-DotbridgeProperty $bridge.messaging 'codexSources' @())).Count) -eq 0){throw 'Enroll an exact source before enabling a new bridge profile.'}
    $bridge.messaging.enabled=$true; $bridge.events.enabled=$true; $bridge.events.callbackMode=$CallbackMode
    if($Apply){Write-Reviewed $configPath (Public-Config $bridge) $configHash}
    @{action='enable';applied=[bool]$Apply;runtimeStarted=$false;cloudConnection='not-observed';subscriptionRequired=[bool](Get-DotbridgeProperty $bridge.messaging 'requireRecipientSubscription' $false)}|ConvertTo-Json
    exit
}
$directoryPath=Absolute $Directory
if(($Harness -eq 'opencode' -and $Session -notmatch '^ses_[A-Za-z0-9]{8,128}$') -or ($Harness -eq 'codex' -and $Session -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')){throw 'Use an exact operator-observed native identity for this harness.'}
$key=if($Harness -eq 'codex'){'codexSources'}else{'sources'}
$sources=@((Get-DotbridgeProperty $bridge.messaging $key @()))
$existing=@($sources|Where-Object{[string]$_.sessionId -ceq $Session})
if($existing.Count -gt 1 -or ($existing.Count -eq 1 -and [string]$existing[0].directory -cne $directoryPath)){throw 'Source ID is already mapped differently; deliberate remapping is required.'}
if($Action -eq 'enroll') {
    $all=@($bridge.allowlist)+@((Get-DotbridgeProperty $bridge.messaging 'sources' @()))+@((Get-DotbridgeProperty $bridge.messaging 'codexSources' @()))+@((Get-DotbridgeProperty $bridge.messaging 'copilotSources' @()))
    if(-not $existing.Count -and @($all|Where-Object{[string]$_.sessionId -ceq $Session}).Count){throw 'Source identity already belongs to another route; no management pin is changed.'}
    if(-not $existing.Count){$bridge.messaging[$key]=@($sources)+@(@{sessionId=$Session;directory=$directoryPath})}
    if($Apply -and -not $existing.Count){Write-Reviewed $configPath (Public-Config $bridge) $configHash}
    @{action='enroll';applied=([bool]$Apply -and -not $existing.Count);harness=$Harness;sessionId=$Session;directory=$directoryPath;nativeIdentityVerified=$false;authority='operator enrollment policy only; native callback/tool context is still required';managementPinsChanged=$false}|ConvertTo-Json
    exit
}
$dynamicOpenCode=($Harness -eq 'opencode' -and [string](Get-DotbridgeProperty $bridge.messaging 'sourcePolicy' 'pinned') -eq 'all-sessions')
$sessionMetadataVerified=$false
if($dynamicOpenCode){
    # The existing policy already authorizes authenticated native sources.
    # Bind only after the server verifies this exact session/directory; do not
    # add a redundant enrollment or treat metadata as a native tool callback.
    $null=Assert-DotbridgeCaller -Config $bridge -SessionId $Session -Directory $directoryPath -Harness opencode
    $sessionMetadataVerified=$true
} elseif($existing.Count -ne 1){throw 'Bind requires this exact source to be explicitly enrolled first.'}
$registrationPath=Absolute $Registration; Assert-NoLink $registrationPath
$expected=if(Test-Path -LiteralPath $registrationPath -PathType Leaf){(Get-FileHash -LiteralPath $registrationPath -Algorithm SHA256).Hash}else{''}
if($Harness -eq 'opencode') {
    $value=@{schemaVersion=1;scriptPath=(Get-OpenCodeSourceWorker);configPath=$configPath}
} else {
    $value=if($expected){Get-Content -Raw -LiteralPath $registrationPath|ConvertFrom-Json -AsHashtable -Depth 20}else{@{schemaVersion=1;enabled=$false;workspace=$directoryPath;sourceSessionIds=@($Session)}}
    if($value.schemaVersion -ne 1 -or [string]$value.workspace -cne $directoryPath -or -not(@($value.sourceSessionIds) -ccontains $Session)){throw 'Existing Codex profile does not match this enrolled source; no overwrite permitted.'}
    $value['dot']=@{enabled=$true;configPath=$configPath}
}
if($Apply){Write-Reviewed $registrationPath $value $expected}
@{action='bind';applied=[bool]$Apply;harness=$Harness;registration=$registrationPath;hooksActivated=$false;nativeSourceEnabled=($Harness -eq 'codex' -and [bool]$value.enabled);requiresNativeSetup=$true;sessionMetadataVerified=$sessionMetadataVerified;sourceEnrollmentChanged=$false}|ConvertTo-Json
