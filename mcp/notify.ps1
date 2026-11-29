param(
    [string]$Config = (Join-Path $PSScriptRoot 'config.json'),
    [int]$IntervalSeconds = 5,
    [switch]$Watch,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Dotbridge.psm1') -Force -DisableNameChecking
$bridgeConfig = Read-DotbridgeConfig -Path $Config

if (-not $Watch -and -not $Once) { $Once = $true }

do {
    $result = Invoke-DotbridgeTick -Config $bridgeConfig
    Write-DotbridgeJson (Get-DotbridgeStatePath $bridgeConfig 'notifier-heartbeat.json') @{at=[DateTimeOffset]::UtcNow.ToString('o');pid=$PID;watch=[bool]($Watch -and -not $Once);intervalSeconds=[math]::Max(1,$IntervalSeconds);deliveryFailures=[int]$result.delivery.failed}
    [ordered]@{
        at = (Get-Date).ToUniversalTime().ToString('o')
        created = $result.poll.created
        skipped = $result.poll.skipped
        delivered = $result.delivery.delivered
        retried = $result.delivery.retried
        failed = $result.delivery.failed
    } | ConvertTo-Json -Compress
    if ($Once) { break }
    Start-Sleep -Seconds ([math]::Max(1, $IntervalSeconds))
} while ($true)

