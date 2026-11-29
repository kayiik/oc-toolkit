$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$temp=Join-Path ([IO.Path]::GetTempPath()) ('bridge-user-binding-'+[guid]::NewGuid().ToString('N'))
function Check([bool]$value,[string]$message){if(-not $value){throw "FAIL $message"};"PASS $message"}
try {
  [IO.Directory]::CreateDirectory($temp)|Out-Null
  $installed=& (Join-Path $root 'install.ps1') -Scope User -UserHome $temp | ConvertFrom-Json
  $bridge=Join-Path $installed.runtime 'mcp/bridge.ps1'
  $profile=Join-Path $temp '.config/opencode/coordination/bridge-binding.json'
  $state=Join-Path $temp '.coordination/bridge-state'
  [IO.Directory]::CreateDirectory($state)|Out-Null
  $session='ses_bridgebinding0001';$workspace=$temp
  $setup=& $bridge setup -Config $profile -StateDirectory $state -OpenCodeServer 'http://127.0.0.1:4098' -PasswordEnv 'TEST_BRIDGE_PASSWORD' -Apply | ConvertFrom-Json
  $pinnedStatus=& $bridge status -Config $profile | ConvertFrom-Json
  Check ($pinnedStatus.sourcePolicy -eq 'pinned' -and $pinnedStatus.sourceCounts.opencode -eq 0 -and $pinnedStatus.issues -contains 'no-enrolled-first-release-source') 'pinned empty profile truthfully reports no static enrollment'
  $enroll=& $bridge enroll -Config $profile -Harness opencode -Session $session -Directory $workspace -Apply | ConvertFrom-Json
  $binding=& $bridge bind -Config $profile -Harness opencode -Session $session -Directory $workspace -Registration $installed.registration -Scope User -UserHome $temp -Apply | ConvertFrom-Json
  $registration=Get-Content -Raw -LiteralPath $installed.registration|ConvertFrom-Json
  Check ($setup.applied -and $enroll.applied -and $binding.applied) 'installed User bridge CLI setup enroll bind applies only reviewed local profile/registration'
  Check ($registration.scriptPath -eq (Join-Path $temp '.config/opencode/coordination/runtime/session-mcp-native.ps1') -and $registration.configPath -eq $profile) 'User bind selects visible managed worker and chosen durable profile'
  $config=Get-Content -Raw -LiteralPath $profile|ConvertFrom-Json
  $config.messaging.sourcePolicy='all-sessions';$config.messaging.sources=@();[IO.File]::WriteAllText($profile,($config|ConvertTo-Json -Depth 20))
  $status=& $bridge status -Config $profile | ConvertFrom-Json
  Check ($status.sourcePolicy -eq 'all-sessions' -and $status.sourceCounts.opencode -eq 0 -and $status.issues -notcontains 'no-enrolled-first-release-source') 'all-sessions status does not claim missing static enrollment'
} finally {if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -Recurse -Force}}
