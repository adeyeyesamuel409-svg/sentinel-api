#requires -Version 5.1
<#
.SYNOPSIS
    Run Sentinel API security scans (Trivy, Gitleaks, pip-audit, Bandit) in Docker.

.DESCRIPTION
    before : tag the current image as sentinel-api:before and scan it + requirements.weak.txt
    after  : scan the rebuilt sentinel-api-app:latest + requirements.txt
    both   : run before then after

    Run "before" BEFORE rebuilding the image, otherwise you capture the hardened image twice.

.EXAMPLE
    .\scripts\scan.ps1 before
    docker compose build
    .\scripts\scan.ps1 after
#>
[CmdletBinding()]
param(
    [ValidateSet('before', 'after', 'both')]
    [string]$Mode = 'after'
)

$ErrorActionPreference = 'Continue'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$out = Join-Path $repo 'docs\security'
New-Item -ItemType Directory -Force -Path $out | Out-Null

# Trivy runs in a container and must talk to the host Docker daemon to inspect
# local images. This socket path is correct for Docker Desktop on Windows.
$dockerSock = '//var/run/docker.sock:/var/run/docker.sock'

function Invoke-Trivy {
    param([string]$Image, [string]$FileName)
    $path = Join-Path $out $FileName
    Write-Host "==> trivy: $Image" -ForegroundColor Cyan
    docker run --rm `
        -v $dockerSock `
        -v sentinel-trivy-cache:/root/.cache/trivy `
        -e NO_COLOR=1 `
        aquasec/trivy:latest image `
        --quiet --image-src docker --scanners vuln `
        --severity CRITICAL,HIGH --no-progress $Image 2>&1 |
        ForEach-Object { "$_" } |
        Tee-Object -FilePath $path | Out-Null

    $totals = Select-String -Path $path -Pattern '^Total:' | ForEach-Object { $_.Line }
    if ($totals) {
        $totals | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    }
    else {
        Write-Host 'No CRITICAL/HIGH findings (or scan failed - check the file).' -ForegroundColor Green
    }
}

function Invoke-Gitleaks {
    param([string]$FileName)
    Write-Host '==> gitleaks: working tree' -ForegroundColor Cyan
    docker run --rm -v "${repo}:/repo" zricethezav/gitleaks:latest `
        dir /repo --no-banner --no-color --redact --max-target-megabytes 2 -v 2>&1 |
        ForEach-Object { "$_" } |
        Tee-Object -FilePath (Join-Path $out $FileName)
}

function Invoke-PythonScans {
    param([string]$Requirements, [string]$Prefix)
    Write-Host "==> pip-audit + bandit: $Requirements" -ForegroundColor Cyan
    $cmd = "exec 2>&1; export PIP_ROOT_USER_ACTION=ignore; pip install -q pip-audit bandit; echo '--- pip-audit ---'; pip-audit -r /repo/$Requirements; echo '--- bandit ---'; bandit -r /repo/app"
    docker run --rm -v "${repo}:/repo" python:3.12-slim-bookworm bash -lc $cmd 2>&1 |
        ForEach-Object { "$_" } |
        Tee-Object -FilePath (Join-Path $out "$Prefix-python.txt")
}

if ($Mode -in @('before', 'both')) {
    $img = docker images -q sentinel-api-app:latest
    if ($img) {
        docker tag sentinel-api-app:latest sentinel-api:before
        Invoke-Trivy -Image 'sentinel-api:before' -FileName 'before-trivy.txt'
    }
    else {
        Write-Warning 'sentinel-api-app:latest not found - build the weak image first.'
    }
    Invoke-Gitleaks -FileName 'before-gitleaks.txt'
    if (Test-Path (Join-Path $repo 'requirements.weak.txt')) {
        Invoke-PythonScans -Requirements 'requirements.weak.txt' -Prefix 'before'
    }
}

if ($Mode -in @('after', 'both')) {
    $img = docker images -q sentinel-api-app:latest
    if ($img) {
        Invoke-Trivy -Image 'sentinel-api-app:latest' -FileName 'after-trivy.txt'
    }
    else {
        Write-Warning 'sentinel-api-app:latest not found - run docker compose build first.'
    }
    Invoke-Gitleaks -FileName 'after-gitleaks.txt'
    Invoke-PythonScans -Requirements 'requirements.txt' -Prefix 'after'
}

Write-Host "`nResults written to $out" -ForegroundColor Green
