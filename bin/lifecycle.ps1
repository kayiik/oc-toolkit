# Shared local lifecycle helpers. These never send to a harness or approve tools.
function Assert-CoordUnlinkedPath {
    param([string]$Path)
    for ($cursor=[IO.Path]::GetFullPath($Path); $cursor; $cursor=Split-Path -Parent $cursor) {
        if ((Test-Path -LiteralPath $cursor) -and ((Get-Item -Force -LiteralPath $cursor).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Linked lifecycle/evidence paths are refused.' }
        if ($cursor -eq [IO.Path]::GetPathRoot($cursor)) { break }
    }
}

function Enter-CoordLifecycleLock {
    param([string]$ProjectRoot, [int]$WaitMilliseconds=30000)
    $state=Join-Path ([IO.Path]::GetFullPath($ProjectRoot)) '.coordination'
    if (-not (Test-Path -LiteralPath $state -PathType Container)) { throw 'Coordination state is not initialized.' }
    $path=Join-Path $state 'lifecycle.lock'
    Assert-CoordUnlinkedPath $path
    $deadline=[DateTimeOffset]::UtcNow.AddMilliseconds($WaitMilliseconds)
    do {
        try { return [IO.File]::Open($path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
        catch [IO.IOException] { if ([DateTimeOffset]::UtcNow -ge $deadline) { throw 'Another lifecycle operation holds this project lock. No new operation was started.' }; Start-Sleep -Milliseconds 50 }
    } while ($true)
}

function Get-CoordEvidence {
    param([string]$Path)
    if (-not [IO.Path]::IsPathRooted($Path)) { throw 'Evidence path must be absolute.' }
    $path=[IO.Path]::GetFullPath($Path)
    Assert-CoordUnlinkedPath $path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Evidence file is missing.' }
    @{path=$path;sha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash}
}

function Stop-CoordSupervision {
    param([string]$StateDirectory,[string]$Id,[switch]$RequireExisting)
    if($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'){throw 'Invalid supervision task identity.'}
    $recordPath=Join-Path $StateDirectory "supervision/$Id.json"
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
        if($RequireExisting){throw "Supervision '$Id' is not armed."}
        return @{stopped=$false;watcherRunning=$false;error=$null}
    }
    Assert-CoordUnlinkedPath $recordPath
    $record=Get-Content -Raw -LiteralPath $recordPath|ConvertFrom-Json -Depth 30 -DateKind String
    # Persist stop before considering process termination. Only this runtime's
    # matching token, PID and exact process-start identity permit termination.
    $record.status='stopped';$record.stoppedAt=[DateTimeOffset]::UtcNow.ToString('o');$record.updatedAt=$record.stoppedAt
    Write-JsonAtomic $recordPath $record
    $lockPath=Join-Path $StateDirectory "supervision/$Id.lock"
    $running=$false;$problem=$null
    if (Test-Path -LiteralPath $lockPath) {
        Assert-CoordUnlinkedPath $lockPath
        try {
            $lock=Get-Content -Raw -LiteralPath $lockPath|ConvertFrom-Json -DateKind String
            $process=Get-Process -Id ([int]$lock.pid) -ErrorAction SilentlyContinue
            if ($process) {
                $owned=$lock.PSObject.Properties['processStartTicks'] -and $record.PSObject.Properties['runnerToken'] -and $record.PSObject.Properties['runnerPid'] -and [string]$record.runnerToken -ceq [string]$lock.token -and [int]$record.runnerPid -eq [int]$lock.pid -and [string]$process.StartTime.ToUniversalTime().Ticks -ceq [string]$lock.processStartTicks
                if (-not $owned -or $process.Id -eq $PID) { $running=$null;$problem='Stop is durable; runner process identity is not verified. No process was terminated.' }
                else { $process.Kill(); if (-not $process.WaitForExit(5000)) { $running=$true;$problem='Stop is durable; runner termination is pending.' } }
            }
            if ($running -ceq $false) { Remove-Item -LiteralPath $lockPath -Force }
        } catch { $running=$null;$problem='Stop is durable; runner termination could not be verified.' }
    }
    if ($running -ceq $false) { $record.runnerPid=$null;Write-JsonAtomic $recordPath $record }
    @{stopped=($running -ceq $false);watcherRunning=$running;error=$problem}
}

function Get-CoordEvidenceReferences {
    param([string]$StateDirectory)
    $references=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    function Visit-CoordReference($Value) {
        if ($Value -is [string]) { if ([IO.Path]::IsPathRooted($Value)) { try { [void]$references.Add([IO.Path]::GetFullPath($Value)) } catch {} }; return }
        if ($null -eq $Value -or $Value -is [ValueType]) { return }
        if ($Value -is [Collections.IDictionary]) { foreach($item in $Value.Values){Visit-CoordReference $item};return }
        if ($Value -is [Collections.IEnumerable]) { foreach($item in $Value){Visit-CoordReference $item};return }
        foreach($property in $Value.PSObject.Properties){Visit-CoordReference $property.Value}
    }
    foreach($folder in @('assignments','supervision','receipts','dispatch','controls')) {
        $directory=Join-Path $StateDirectory $folder;Assert-CoordUnlinkedPath $directory
        foreach($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            Assert-CoordUnlinkedPath $file.FullName
            if($file.Length -gt 4MB){throw 'Evidence reference record exceeds review bound; cleanup refused.'}
            Visit-CoordReference (Get-Content -Raw -LiteralPath $file.FullName|ConvertFrom-Json -Depth 40 -DateKind String -ErrorAction Stop)
        }
    }
    return ,$references
}

function Get-CoordReleasePath {
    param([string]$StateDirectory,[string]$EvidencePath)
    $key=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($EvidencePath).ToLowerInvariant())))
    Join-Path $StateDirectory "cleanup/releases/$key.json"
}

function Assert-CoordDisposableReport {
    param([string]$StateDirectory,[string]$EvidencePath)
    $path=[IO.Path]::GetFullPath($EvidencePath)
    if ((Split-Path -Parent $path) -ine [IO.Path]::GetFullPath((Join-Path $StateDirectory 'reports'))) { throw 'Only a direct file in this project .coordination/reports can be released.' }
    Assert-CoordUnlinkedPath $path
    $path
}

function Get-CoordProperty {
    param($Value,[string]$Name,$Default=$null)
    if($null -eq $Value){return $Default}
    if($Value -is [Collections.IDictionary]){if($Value.Contains($Name)){return $Value[$Name]}}
    elseif($Value.PSObject.Properties[$Name]){return $Value.$Name}
    $Default
}

function Get-CoordRoleRoute {
    param($Config,[string]$RoleName)
    if($RoleName -ceq 'coordinator'){return $Config.coordinator}
    $matches=@($Config.lanes|Where-Object {[string]$_.name -ceq $RoleName})
    if($matches.Count -ne 1){throw 'Use an exact configured stable role name.'}
    $matches[0]
}

function Get-CoordControl {
    param([string]$StateDirectory,$Config,[string]$RoleName)
    if($RoleName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'){throw 'Invalid control role.'}
    $route=Get-CoordRoleRoute $Config $RoleName
    $path=Join-Path $StateDirectory "controls/$RoleName.json"
    Assert-CoordUnlinkedPath $path
    if(Test-Path -LiteralPath $path -PathType Leaf){
        $record=Get-Content -Raw -LiteralPath $path|ConvertFrom-Json -Depth 30 -DateKind String
        if($record.schemaVersion -ne 1 -or $record.role -cne $RoleName -or [int]$record.revision -lt 1){throw 'Invalid ownership control record.'}
        return $record
    }
    [pscustomobject]@{schemaVersion=1;role=$RoleName;revision=0;owner='automation';paused=$false;route=@{sessionId=[string]$route.sessionId;directory=[IO.Path]::GetFullPath([string]$route.directory)};history=@()}
}

function Assert-CoordControl {
    param([string]$StateDirectory,$Config,[string]$RoleName,[int]$ExpectedRevision=-1)
    $control=Get-CoordControl $StateDirectory $Config $RoleName
    $route=Get-CoordRoleRoute $Config $RoleName
    if([string]$control.route.sessionId -cne [string]$route.sessionId -or [string]$control.route.directory -cne [IO.Path]::GetFullPath([string]$route.directory)){throw 'Controlled role mapping changed. Record a deliberate handback against the current exact route before automation.'}
    if($control.owner -ne 'automation' -or $control.paused -or (Get-CoordProperty $control 'closed' $false)){throw "Role '$RoleName' is paused, closed or under human control. No automated send is allowed."}
    if(($control.revision -gt 0 -and $ExpectedRevision -ne $control.revision) -or ($ExpectedRevision -ge 0 -and $ExpectedRevision -ne $control.revision)){throw "Stale ownership revision for '$RoleName'. Read lane-control and use the current revision after an explicit handback."}
    $control
}

function Assert-CoordRouteControl {
    param([string]$StateDirectory,$Config,[string]$SessionId,[string]$Directory,[int]$ExpectedRevision=-1)
    $roles=@()
    if([string]$Config.coordinator.sessionId -ceq $SessionId -and [IO.Path]::GetFullPath([string]$Config.coordinator.directory) -ieq [IO.Path]::GetFullPath($Directory)){$roles+='coordinator'}
    foreach($laneEntry in $Config.lanes){if([string]$laneEntry.sessionId -ceq $SessionId -and [IO.Path]::GetFullPath([string]$laneEntry.directory) -ieq [IO.Path]::GetFullPath($Directory)){$roles+=[string]$laneEntry.name}}
    foreach($roleName in $roles){$null=Assert-CoordControl $StateDirectory $Config $roleName $ExpectedRevision}
}

function Assert-CoordAskEdge {
    param($Config,[string]$FromRole,[string]$ToRole)
    if($FromRole -ceq $ToRole){throw 'A question requires a distinct recipient.'}
    if($FromRole -ceq 'coordinator' -or $ToRole -ceq 'coordinator'){return}
    $edges=@(Get-CoordProperty $Config.policy 'peerEdges' @())
    if(-not @($edges|Where-Object {[string]$_.from -ceq $FromRole -and [string]$_.to -ceq $ToRole}).Count){throw 'This directed peer ask edge is not configured. No fallback transport is authorized.'}
}

function Assert-CoordUnambiguousRoleRoute {
    param($Config,[string]$RoleName)
    $route=Get-CoordRoleRoute $Config $RoleName
    $coordinator=$Config.coordinator
    $sameCoordinator=[string]$route.sessionId -ceq [string]$coordinator.sessionId -and [IO.Path]::GetFullPath([string]$route.directory) -ieq [IO.Path]::GetFullPath([string]$coordinator.directory)
    if($sameCoordinator -and @($Config.lanes|Where-Object {[string]$_.sessionId -ceq [string]$route.sessionId -and [IO.Path]::GetFullPath([string]$_.directory) -ieq [IO.Path]::GetFullPath([string]$route.directory)}).Count){throw 'The route identifies both a lane and the coordinator; resolve the ambiguous mapping before sending.'}
}

function Get-CoordRunnerObservation {
    param($Lock)
    if(-not $Lock){return @{running=$false;identity='absent'}}
    $process=Get-Process -Id ([int]$Lock.pid) -ErrorAction SilentlyContinue
    if(-not $process){return @{running=$false;identity='exited'}}
    if(-not (Get-CoordProperty $Lock 'processStartTicks' '') -or [string]$process.StartTime.ToUniversalTime().Ticks -cne [string]$Lock.processStartTicks){return @{running=$null;identity='unverified'}}
    @{running=$true;identity='verified'}
}

function Get-CoordOpenObligations {
    param($Task)
    foreach($question in @((Get-CoordProperty $Task 'questions' @())|Where-Object state -eq 'open')){[pscustomobject]@{taskId=[string]$Task.taskId;questionId=[string]$question.questionId;nextOwner=[string]$question.to;kind='question'}}
    $predecessor=Get-CoordProperty $Task 'predecessor' $null
    $dispositions=@(Get-CoordProperty $Task 'inheritedDispositions' @())
    foreach($question in @(Get-CoordProperty $predecessor 'unresolvedQuestions' @())){
        $originTaskId=[string](Get-CoordProperty $question 'taskId' ([string]$predecessor.taskId))
        if(-not @($dispositions|Where-Object {[string]$_.questionId -ceq [string]$question.questionId -and [string]$_.originTaskId -ceq $originTaskId}).Count){[pscustomobject]@{taskId=$originTaskId;questionId=[string]$question.questionId;nextOwner=[string]$Task.lane;kind='inherited-question'}}
    }
}

function Resolve-CoordOwnedFiles {
    param([string]$Workspace,[string[]]$Files)
    $workspace=[IO.Path]::GetFullPath($Workspace).TrimEnd('\','/')
    foreach($entry in $Files){
        if(-not $entry){throw 'OwnedFile entries must name exact files.'}
        $path=[IO.Path]::GetFullPath($(if([IO.Path]::IsPathRooted($entry)){$entry}else{Join-Path $workspace $entry}))
        if(-not $path.StartsWith(($workspace+[IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase)){throw 'An exact write claim must remain within the assigned workspace.'}
        Assert-CoordUnlinkedPath $path
        $path
    }
}

function Assert-CoordFileClaims {
    param([string]$StateDirectory,[string[]]$Files,[string]$PredecessorTaskId='')
    if(-not $Files){return}
    foreach($file in @(Get-ChildItem -LiteralPath (Join-Path $StateDirectory 'assignments') -Filter '*.json' -File -ErrorAction SilentlyContinue)){
        Assert-CoordUnlinkedPath $file.FullName
        $other=Get-Content -Raw -LiteralPath $file.FullName|ConvertFrom-Json -Depth 40 -DateKind String
        if($other.taskId -ceq $PredecessorTaskId -or $other.status -eq 'closed'){continue}
        $owned=@(Get-CoordProperty (Get-CoordProperty $other 'context' $null) 'ownedFiles' @())
        foreach($path in $Files){if($owned -icontains $path){throw "Exact write scope is still claimed by task '$($other.taskId)'. Resolve its ownership or use the accepted targeted handoff."}}
    }
}
