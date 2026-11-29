Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$coord = Join-Path $repo 'bin\coord.ps1'
$fixtureScript = Join-Path $PSScriptRoot 'fresh-success-fixture.ps1'
$fixture = $null
$checks = 0
function Check([bool]$condition,[string]$description) {
    if (-not $condition) { throw "FAIL $description" }
    $script:checks++
    "PASS $description"
}
try {
    $fixture = & $fixtureScript start -Unit | ConvertFrom-Json
    $env:COORD_TEST_PASSWORD = [string]$fixture.fakePassword
    $root = [string]$fixture.coordRoot
    $id = 'cli-read-fixture'
    $assignment = & $coord assign -Root $root -Lane worker -TaskId $id -Role 'isolated CLI test' -Ownership 'fixture' -Outcome 'readable task' -Acceptance 'read without mutation' -Summary 'Fixture only.' -DetailPath $fixture.assignmentBrief -NoSupervision | ConvertFrom-Json
    $path = [string]$assignment.assignment
    $before = [IO.File]::ReadAllBytes($path)
    $beforeTime = [IO.File]::GetLastWriteTimeUtc($path)
    $read = & $coord assignment-status -Root $root -TaskId $id | ConvertFrom-Json -DateKind String
    Check ($read.schemaVersion -eq 1 -and $read.taskId -eq $id -and $read.status -eq 'active' -and $read.dispatchState -eq 'accepted' -and $read.laneRoute.sessionId -eq $fixture.workerSession) 'read returns complete schema-versioned persisted assignment'
    Check ([Linq.Enumerable]::SequenceEqual([byte[]]$before,[byte[]][IO.File]::ReadAllBytes($path)) -and [IO.File]::GetLastWriteTimeUtc($path) -eq $beforeTime) 'read does not rewrite assignment or update timestamp'
    $update = & $coord assignment-status -Root $root -TaskId $id -Status blocked -Note 'fixture update'
    $blocked = & $coord assignment-status -Root $root -TaskId $id | ConvertFrom-Json -DateKind String
    Check ($update -match 'blocked' -and $blocked.status -eq 'blocked' -and $blocked.note -eq 'fixture update' -and $blocked.terminalAt) 'explicit status update remains compatible and terminal state readable'
    $terminalBytes = [IO.File]::ReadAllBytes($path)
    $terminalRead = & $coord assignment-status -Root $root -TaskId $id | ConvertFrom-Json -DateKind String
    Check ($terminalRead.status -eq 'blocked' -and [Linq.Enumerable]::SequenceEqual([byte[]]$terminalBytes,[byte[]][IO.File]::ReadAllBytes($path))) 'terminal read remains no-mutation'
    $reactivated = & $coord assignment-status -Root $root -TaskId $id -Status active -Note 'reopened fixture'
    $active = & $coord assignment-status -Root $root -TaskId $id | ConvertFrom-Json -DateKind String
    Check ($reactivated -match 'active' -and $active.status -eq 'active' -and $null -eq $active.terminalAt) 'explicit active update clears terminal timestamp'
    $missing = $false
    try { $null = & $coord assignment-status -Root $root -TaskId 'missing-task' } catch { $missing = $_.Exception.Message -match 'does not exist' }
    Check $missing 'missing assignment rejects without creating a record'
    Check (-not (Test-Path -LiteralPath (Join-Path $root '.coordination\assignments\missing-task.json'))) 'missing assignment does not create a file'
    $headers = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('mock-user:test-only')) }
    $url = [string]$fixture.server + '/api/session/' + [string]$fixture.workerSession
    $directoryQuery = '?directory=' + [uri]::EscapeDataString([string]$fixture.directory)
    $childrenResponse = Invoke-WebRequest -Uri ($fixture.server + '/api/session' + $directoryQuery + '&parentID=' + $fixture.workerSession) -Headers $headers -NoProxy
    $parentResponse = Invoke-WebRequest -Uri ($url + $directoryQuery) -Headers $headers -NoProxy
    Check ($childrenResponse.Content -eq '[]' -and ($parentResponse.Content | ConvertFrom-Json).id -eq $fixture.workerSession) 'mock provides valid JSON empty children and populated parent session'
    $monitor = @(& $coord monitor -Root $root -Json | ConvertFrom-Json)
    Check ($monitor.Count -eq 1 -and $monitor[0].session -eq $fixture.workerSession -and $monitor[0].kind -eq 'lane' -and $monitor[0].state -eq 'idle' -and @($monitor[0].flags).Count -eq 0) ('valid empty-children monitor returns lane, no error: ' + ($monitor | ConvertTo-Json -Compress -Depth 10))
    Invoke-WebRequest -Uri ($fixture.server + '/test/read-error-only?session=' + $fixture.workerSession) -NoProxy | Out-Null
    $readError = & $coord read -Root $root -Lane worker | ConvertFrom-Json
    Check ($readError.finish -eq 'error' -and $readError.error.name -eq 'ContextOverflowError' -and $readError.text -eq '') 'read preserves error-only assistant finish/error and ignores non-text parts'
    "CLI runtime correction: $checks checks passed"
} finally {
    if ($fixture) { & $fixtureScript stop -FixtureRoot $fixture.fixtureRoot | Out-Null }
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
