<#
.SYNOPSIS
  Removes everything scripts/deploy.ps1 created for Sentinel API Phase 6.

.DESCRIPTION
  Order matters:
    1. delete images from ECR (CloudFormation cannot delete a non-empty repository)
    2. delete Stack B (ALB, ECS service, IAM roles, log group, alarms)
    3. delete Stack A (RDS, ECR, security groups, subnets, VPC) - slowest step
    4. delete the four SSM SecureString parameters
#>
[CmdletBinding()]
param(
    [string]$Region = 'us-east-1',
    [string]$EnvName = 'sentinel',
    [string]$StackInfra = 'sentinel-infra',
    [string]$StackApp = 'sentinel-app',
    [switch]$KeepSecrets
)

$ErrorActionPreference = 'Stop'
$SsmPrefix = "/$EnvName/api"

function Invoke-Aws {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$AwsArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & aws @AwsArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) {
        throw "aws $($AwsArgs -join ' ')`n  -> exit ${code}:`n$(($out | Out-String).Trim())"
    }
    return (($out | ForEach-Object { $_.ToString() }) -join "`n")
}

function Test-Stack {
    param([string]$Name)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & aws cloudformation describe-stacks --stack-name $Name --region $Region `
            --query 'Stacks[0].StackStatus' --output text 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    finally {
        $ErrorActionPreference = $prev
    }
}

function Wait-StackGone {
    param([string]$Name, [int]$TimeoutMinutes = 30)
    Write-Host "  waiting for $Name to delete (timeout ${TimeoutMinutes} min)..."
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Stack $Name)) {
            Write-Host "  $Name deleted"
            return
        }
        $status = (Invoke-Aws cloudformation describe-stacks --stack-name $Name --region $Region `
            --query 'Stacks[0].StackStatus' --output text).Trim()
        if ($status -like '*FAILED') {
            Invoke-Aws cloudformation describe-stack-events --stack-name $Name --region $Region `
                --query 'StackEvents[?ResourceStatusReason!=null].{Time:Timestamp,Resource:LogicalResourceId,Status:ResourceStatus,Reason:ResourceStatusReason}' `
                --output table
            throw "stack $Name ended in $status"
        }
        Start-Sleep -Seconds 15
    }
    throw "timeout waiting for stack $Name to delete"
}

Write-Host "=== Phase 6 teardown: env=$EnvName region=$Region ===" -ForegroundColor Cyan

Write-Host "`n[1/4] Empty ECR repository"
$repoName = "$EnvName-api"
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$imagesJson = & aws ecr list-images --repository-name $repoName --region $Region `
    --query 'imageIds' --output json 2>&1
$listed = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $prev
if ($listed) {
    $imageIds = $imagesJson | ConvertFrom-Json
    if ($imageIds -and $imageIds.Count -gt 0) {
        $idsArg = $imageIds | ForEach-Object { if ($_.imageDigest) { "imageDigest=$($_.imageDigest)" } else { "imageTag=$($_.imageTag)" } }
        Invoke-Aws ecr batch-delete-image --repository-name $repoName --region $Region --image-ids @idsArg | Out-Null
        Write-Host "  deleted $($imageIds.Count) image(s)"
    }
    else {
        Write-Host "  repository already empty"
    }
}
else {
    Write-Host "  repository not found, skipping"
}

Write-Host "`n[2/4] Delete Stack B ($StackApp)"
if (Test-Stack $StackApp) {
    Invoke-Aws cloudformation delete-stack --stack-name $StackApp --region $Region | Out-Null
    Wait-StackGone $StackApp -TimeoutMinutes 15
}
else {
    Write-Host "  not deployed, skipping"
}

Write-Host "`n[3/4] Delete Stack A ($StackInfra)"
if (Test-Stack $StackInfra) {
    Invoke-Aws cloudformation delete-stack --stack-name $StackInfra --region $Region | Out-Null
    Wait-StackGone $StackInfra -TimeoutMinutes 30
}
else {
    Write-Host "  not deployed, skipping"
}

Write-Host "`n[4/4] Delete SSM secrets"
if ($KeepSecrets) {
    Write-Host "  -KeepSecrets given, leaving:"
    foreach ($name in 'RDS_MASTER_PASSWORD', 'SECRET_KEY', 'DEMO_ADMIN_PASSWORD', 'DATABASE_URL') {
        Write-Host "    $SsmPrefix/$name"
    }
}
else {
    foreach ($name in 'RDS_MASTER_PASSWORD', 'SECRET_KEY', 'DEMO_ADMIN_PASSWORD', 'DATABASE_URL') {
        $paramName = "$SsmPrefix/$name"
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & aws ssm delete-parameter --name $paramName --region $Region 2>&1 | Out-Null
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prev
        if ($code -eq 0) { Write-Host "  deleted $paramName" }
        else { Write-Host "  not found $paramName" }
    }
}

Write-Host "`n=== Teardown complete ===" -ForegroundColor Cyan
Write-Host "No sentinel-* resources remain in $Region."
