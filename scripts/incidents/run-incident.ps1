param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("db-outage", "app-down", "error-spike", "latency-spike", "memory-pressure")]
    [string]$Scenario
)

$ErrorActionPreference = "Stop"

$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")
$Stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$EvidenceDir = Join-Path $RepoRoot "docs\incidents\evidence\$Scenario-$Stamp"
New-Item -ItemType Directory -Force -Path $EvidenceDir | Out-Null

$script:Timeline = New-Object System.Collections.Generic.List[string]
$alertResult = $null
$recovered = $null
$resolved = $null

function Add-Timeline {
    param([string]$Message)
    $line = "$((Get-Date).ToUniversalTime().ToString('o')) $Message"
    $script:Timeline.Add($line) | Out-Null
    Write-Host "  $Message"
}

function Save-Text {
    param([string]$Name, [string]$Text)
    $path = Join-Path $EvidenceDir $Name
    $Text | Out-File -LiteralPath $path -Encoding utf8
}

function Save-Json {
    param([string]$Name, $Object)
    $path = Join-Path $EvidenceDir $Name
    $Object | ConvertTo-Json -Depth 30 | Out-File -LiteralPath $path -Encoding utf8
}

function Invoke-Http {
    param(
        [string]$Method = "GET",
        [string]$Url,
        [string]$Body,
        [string]$ContentType = "application/json",
        [hashtable]$Headers = @{}
    )
    $curlArgs = @("-s", "--max-time", "30", "-w", "`n__STATUS__%{http_code}", "-X", $Method)
    if ($Body) {
        $curlArgs += @("-H", "Content-Type: $ContentType", "--data", $Body)
    }
    foreach ($key in $Headers.Keys) {
        $curlArgs += @("-H", "${key}: $($Headers[$key])")
    }
    $curlArgs += $Url
    $raw = (& curl.exe @curlArgs) -join "`n"
    $parts = $raw -split "`n__STATUS__"
    if ($parts.Count -lt 2) {
        return [pscustomobject]@{ Status = 0; Content = $raw }
    }
    return [pscustomobject]@{ Status = [int]$parts[1]; Content = $parts[0] }
}

function Get-Alerts {
    try {
        $resp = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/alerts" -TimeoutSec 10
        return @($resp.data.alerts)
    } catch {
        return @()
    }
}

function Get-FiringAlert {
    param([string]$Name)
    $alerts = Get-Alerts
    foreach ($a in $alerts) {
        if ($a.labels.alertname -eq $Name -and $a.state -eq "firing") {
            return $a
        }
    }
    return $null
}

function Wait-ForAlert {
    param([string]$Name, [int]$TimeoutSeconds = 120)
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt $TimeoutSeconds) {
        $alert = Get-FiringAlert -Name $Name
        if ($alert) {
            $elapsed = [math]::Round(((Get-Date) - $start).TotalSeconds, 1)
            Write-Host "  alert $Name is firing after $elapsed s"
            return [pscustomobject]@{ Alert = $alert; ElapsedSeconds = $elapsed }
        }
        Start-Sleep -Seconds 5
    }
    Write-Host "  alert $Name did not fire within $TimeoutSeconds s"
    return $null
}

function Wait-ForNoAlert {
    param([string]$Name, [int]$TimeoutSeconds = 180)
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt $TimeoutSeconds) {
        if (-not (Get-FiringAlert -Name $Name)) {
            $elapsed = [math]::Round(((Get-Date) - $start).TotalSeconds, 1)
            Write-Host "  alert $Name resolved after $elapsed s"
            return $true
        }
        Start-Sleep -Seconds 10
    }
    Write-Host "  alert $Name still firing after $TimeoutSeconds s"
    return $false
}

function Wait-ForReady {
    param([int]$TimeoutSeconds = 90)
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt $TimeoutSeconds) {
        $r = Invoke-Http -Url "http://localhost:8000/ready"
        if ($r.Status -eq 200) {
            $elapsed = [math]::Round(((Get-Date) - $start).TotalSeconds, 1)
            Write-Host "  readiness restored after $elapsed s"
            return $true
        }
        Start-Sleep -Seconds 3
    }
    Write-Host "  readiness not restored within $TimeoutSeconds s"
    return $false
}

function Capture-Prometheus {
    param([string]$Prefix)
    Save-Json "$Prefix-alerts.json" (Invoke-RestMethod -Uri "http://localhost:9090/api/v1/alerts" -TimeoutSec 10)
    Save-Json "$Prefix-rules.json" (Invoke-RestMethod -Uri "http://localhost:9090/api/v1/rules" -TimeoutSec 10)
}

function Capture-Metrics {
    param([string]$Prefix)
    $r = Invoke-Http -Url "http://localhost:8000/metrics"
    Save-Text "$Prefix-metrics.txt" $r.Content
}

function Capture-Docker {
    param([string]$Prefix)
    $ps = docker compose --profile observability ps
    Save-Text "$Prefix-docker-ps.txt" ($ps -join "`n")
}

function Capture-AppLogs {
    param([string]$Prefix, [int]$Lines = 100)
    $logs = docker compose logs app --tail $Lines
    Save-Text "$Prefix-app-logs.txt" ($logs -join "`n")
}

function Capture-Events {
    param([string]$Prefix, [datetime]$Since)
    $sinceIso = $Since.ToUniversalTime().ToString("o")
    $untilIso = (Get-Date).ToUniversalTime().ToString("o")
    $events = docker events --since $sinceIso --until $untilIso --filter "container=sentinel-api-app-1" --format "{{json .}}"
    Save-Text "$Prefix-docker-events.jsonl" ($events -join "`n")
}

function Capture-Inspect {
    param([string]$Prefix)
    $inspect = docker inspect sentinel-api-app-1
    Save-Text "$Prefix-app-inspect.json" ($inspect -join "`n")
}

function Capture-Logs {
    param([string]$Prefix, [string]$Query = '{service="sentinel-api"}', [int]$Limit = 100)
    $end = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000
    $start = $end - [int64]900000000000
    $q = [uri]::EscapeDataString($Query)
    $uri = "http://localhost:3100/loki/api/v1/query_range?query=$q&start=$start&end=$end&limit=$Limit&direction=backward"
    try {
        $data = Invoke-RestMethod -Uri $uri -TimeoutSec 15
        Save-Json "$Prefix-logs.json" $data
    } catch {
        Save-Text "$Prefix-logs-error.txt" $_.Exception.Message
    }
}

$startedAt = (Get-Date).ToUniversalTime()
Add-Timeline "scenario=$Scenario started"
Write-Host "Evidence directory: $EvidenceDir"
Write-Host "Checking prerequisites..."

$prereq = @{
    "API" = "http://localhost:8000/health"
    "Prometheus" = "http://localhost:9090/-/ready"
    "Loki" = "http://localhost:3100/ready"
}
foreach ($name in $prereq.Keys) {
    $check = Invoke-Http -Url $prereq[$name]
    if ($check.Status -ne 200) {
        throw "$name is not ready at $($prereq[$name]) (status $($check.Status)). Start the stack with: docker compose --profile observability up -d"
    }
}

Write-Host "Capturing baseline..."
Capture-Docker "baseline"
Capture-Prometheus "baseline"
Capture-Metrics "baseline"
Capture-Logs "baseline" -Limit 50
$health = Invoke-Http -Url "http://localhost:8000/health"
$ready = Invoke-Http -Url "http://localhost:8000/ready"
Save-Json "baseline-health.json" @{ health = $health.Content; ready = $ready.Content }

try {
    switch ($Scenario) {
        "db-outage" {
            Add-Timeline "stopping database"
            docker compose stop db | Out-Null
            Start-Sleep -Seconds 2

            $readyAfterStop = Invoke-Http -Url "http://localhost:8000/ready"
            Add-Timeline "readiness after db stop: HTTP $($readyAfterStop.Status)"
            Save-Text "db-stop-ready.txt" "status=$($readyAfterStop.Status)`n$($readyAfterStop.Content)"
            Capture-Metrics "db-stop"

            $alertResult = Wait-ForAlert -Name "DatabaseNotReady" -TimeoutSeconds 90
            if ($alertResult) { Save-Json "alert-database-not-ready.json" $alertResult.Alert }
            Capture-Prometheus "db-stop"
            Capture-Logs "db-stop" -Limit 100
            Capture-AppLogs "db-stop"

            Add-Timeline "starting database"
            docker compose start db | Out-Null
            $recovered = Wait-ForReady -TimeoutSeconds 90
            Add-Timeline "readiness recovered: $recovered"
            if ($recovered) {
                Capture-Metrics "recovered"
                Capture-Prometheus "recovered"
            }

            $resolved = Wait-ForNoAlert -Name "DatabaseNotReady" -TimeoutSeconds 90
            Add-Timeline "DatabaseNotReady resolved: $resolved"
            if ($resolved) { Capture-Prometheus "resolved" }
        }
        "app-down" {
            Add-Timeline "stopping app"
            docker compose stop app | Out-Null

            $alertResult = Wait-ForAlert -Name "SentinelApiDown" -TimeoutSeconds 120
            if ($alertResult) { Save-Json "alert-sentinel-api-down.json" $alertResult.Alert }
            Capture-Prometheus "app-stop"
            Capture-Docker "app-stop"
            Capture-AppLogs "app-stop" -Lines 100

            Add-Timeline "starting app"
            docker compose start app | Out-Null
            $recovered = Wait-ForReady -TimeoutSeconds 90
            Add-Timeline "readiness recovered: $recovered"
            if ($recovered) {
                Capture-Metrics "recovered"
                Capture-Prometheus "recovered"
            }

            $resolved = Wait-ForNoAlert -Name "SentinelApiDown" -TimeoutSeconds 90
            Add-Timeline "SentinelApiDown resolved: $resolved"
            if ($resolved) { Capture-Prometheus "resolved" }
        }
        "error-spike" {
            Add-Timeline "generating 50 errors"
            for ($i = 1; $i -le 50; $i++) {
                Invoke-Http -Url "http://localhost:8000/debug/error" | Out-Null
            }
            $trace = Invoke-Http -Url "http://localhost:8000/debug/error" -Headers @{ "X-Request-ID" = "incident-error-spike" }
            Add-Timeline "trace request status: $($trace.Status)"
            Save-Text "trace-request.txt" "status=$($trace.Status)`n$($trace.Content)"

            $alertResult = Wait-ForAlert -Name "HighErrorRate" -TimeoutSeconds 120
            if ($alertResult) { Save-Json "alert-high-error-rate.json" $alertResult.Alert }
            Capture-Prometheus "error-spike"
            Capture-Metrics "error-spike"
            Capture-Logs "error-spike" -Query '{service="sentinel-api"} |= "incident-error-spike"' -Limit 50
            Capture-Logs "error-spike-all" -Query '{service="sentinel-api"}' -Limit 100

            Add-Timeline "waiting for HighErrorRate to resolve"
            $resolved = Wait-ForNoAlert -Name "HighErrorRate" -TimeoutSeconds 180
            Add-Timeline "HighErrorRate resolved: $resolved"
            if ($resolved) { Capture-Prometheus "resolved" }
        }
        "latency-spike" {
            Add-Timeline "generating 30 slow requests (1000ms each)"
            for ($i = 1; $i -le 30; $i++) {
                Invoke-Http -Url "http://localhost:8000/debug/latency?ms=1000" | Out-Null
            }
            Add-Timeline "slow requests complete"

            $alertResult = Wait-ForAlert -Name "HighLatencyP95" -TimeoutSeconds 180
            if ($alertResult) { Save-Json "alert-high-latency-p95.json" $alertResult.Alert }
            Capture-Prometheus "latency-spike"
            Capture-Metrics "latency-spike"
            Capture-Logs "latency-spike" -Query '{service="sentinel-api"}' -Limit 100

            Add-Timeline "waiting for HighLatencyP95 to resolve"
            $resolved = Wait-ForNoAlert -Name "HighLatencyP95" -TimeoutSeconds 240
            Add-Timeline "HighLatencyP95 resolved: $resolved"
            if ($resolved) { Capture-Prometheus "resolved" }
        }
        "memory-pressure" {
            Add-Timeline "allocating 1200 MB (app limit is 512 MB, swap limit 1 GB)"
            $memoryStart = Get-Date
            $memResult = Invoke-Http -Url "http://localhost:8000/debug/memory?mb=1200&fill=true&hold_seconds=5"
            Add-Timeline "memory request returned HTTP $($memResult.Status)"
            Save-Text "memory-request.txt" "status=$($memResult.Status)`n$($memResult.Content)"

            Start-Sleep -Seconds 5
            Capture-Docker "memory-after"
            Capture-Inspect "memory-after"
            Capture-Events "memory-after" -Since $memoryStart
            Capture-AppLogs "memory-after" -Lines 120
            Capture-Prometheus "memory-after"

            $recovered = Wait-ForReady -TimeoutSeconds 90
            Add-Timeline "readiness recovered: $recovered"
            if ($recovered) {
                Capture-Metrics "recovered"
                Capture-Prometheus "recovered"
            }

            $alertResult = Wait-ForAlert -Name "SentinelApiRestarted" -TimeoutSeconds 120
            if ($alertResult) {
                Save-Json "alert-sentinel-api-restarted.json" $alertResult.Alert
                Capture-Prometheus "restart-alert"
            }

            $resolved = Wait-ForNoAlert -Name "SentinelApiRestarted" -TimeoutSeconds 180
            Add-Timeline "SentinelApiRestarted resolved: $resolved"
            if ($resolved) { Capture-Prometheus "resolved" }
        }
    }
}
finally {
    if ($Scenario -in @("db-outage", "app-down")) {
        Add-Timeline "ensuring db and app are running"
        docker compose start db app | Out-Null
    }

    $finishedAt = (Get-Date).ToUniversalTime()
    $summary = [pscustomobject]@{
        scenario = $Scenario
        started_at = $startedAt.ToString("o")
        finished_at = $finishedAt.ToString("o")
        duration_seconds = [math]::Round(($finishedAt - $startedAt).TotalSeconds, 1)
        alert_fired = $(if ($alertResult) { $alertResult.Alert.labels.alertname } else { $null })
        alert_elapsed_seconds = $(if ($alertResult) { $alertResult.ElapsedSeconds } else { $null })
        alert_resolved = $resolved
        recovered = $recovered
        evidence_dir = $EvidenceDir
    }
    Save-Json "summary.json" $summary
    Save-Text "timeline.txt" ($script:Timeline -join "`n")
    Write-Host ""
    Write-Host "Evidence: $EvidenceDir"
}
