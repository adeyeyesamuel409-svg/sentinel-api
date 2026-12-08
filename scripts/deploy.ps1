<#
.SYNOPSIS
  Deploys Sentinel API Phase 6 to AWS (ECS Fargate + ALB).

.DESCRIPTION
  Order of operations:
    1. cfn-lint both templates
    2. ensure the four SSM SecureString secrets exist (generated once, reused)
    3. deploy Stack A  (network + ECR + RDS)          ~12 min on first run
    4. compose DATABASE_URL into SSM (needs the RDS endpoint from Stack A)
    5. docker build + push to ECR (unique tag, immutable repo)
    6. deploy Stack B  (logs + IAM + ECS + ALB + alarms) ~5 min
    7. wait for the service to reach STABLE
    8. smoke test the ALB URL (health, ready, login, items CRUD, metrics, DEBUG off)
    9. write evidence to docs/deploy/evidence/<timestamp>/

.PARAMETER AlarmEmail
  Optional email subscribed to the CloudWatch alarm SNS topic.
#>
[CmdletBinding()]
param(
    [string]$Region = 'us-east-1',
    [string]$EnvName = 'sentinel',
    [string]$StackInfra = 'sentinel-infra',
    [string]$StackApp = 'sentinel-app',
    [string]$AlarmEmail = '',
    [switch]$SkipBuild,
    [switch]$SkipSmoke
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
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

function Test-Command {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function New-RandomPassword {
    param([int]$Length)
    $chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] $Length
    $rng.GetBytes($bytes)
    return -join (($bytes | ForEach-Object { $chars[$_ % $chars.Length] }))
}

function Test-SsmParameter {
    param([string]$Name)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & aws ssm get-parameter --name $Name --with-decryption --region $Region `
            --query 'Parameter.Value' --output text 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    finally {
        $ErrorActionPreference = $prev
    }
}

function Ensure-SsmSecret {
    param([string]$Name, [int]$Length)
    if (Test-SsmParameter $Name) {
        Write-Host "  secret exists: $Name"
        return
    }
    $value = New-RandomPassword $Length
    Invoke-Aws ssm put-parameter --name $Name --type SecureString --value $value --region $Region | Out-Null
    Write-Host "  secret created: $Name"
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

function Get-StackStatus {
    param([string]$Name)
    if (-not (Test-Stack $Name)) { return $null }
    return (Invoke-Aws cloudformation describe-stacks --stack-name $Name --region $Region `
        --query 'Stacks[0].StackStatus' --output text).Trim()
}

function Wait-StackGone {
    param([string]$Name, [int]$TimeoutMinutes = 30)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Stack $Name)) { return }
        $status = Get-StackStatus $Name
        if ($status -like '*FAILED') { throw "stack $Name ended in $status while waiting for deletion" }
        Start-Sleep -Seconds 15
    }
    throw "timeout waiting for stack $Name to delete"
}

function Remove-RollbackStack {
    param([string]$Name)
    if ((Get-StackStatus $Name) -eq 'ROLLBACK_COMPLETE') {
        Write-Host "  $Name is ROLLBACK_COMPLETE (a failed create cannot be updated) - deleting it first"
        Invoke-Aws cloudformation delete-stack --stack-name $Name --region $Region | Out-Null
        Wait-StackGone $Name
        Write-Host "  deleted, will recreate"
    }
}

function Get-StackOutput {
    param([string]$StackName, [string]$Key)
    $value = Invoke-Aws cloudformation describe-stacks --stack-name $StackName --region $Region `
        --query "Stacks[0].Outputs[?OutputKey=='$Key'].OutputValue | [0]" --output text
    $value = $value.Trim()
    if (-not $value -or $value -eq 'None') { throw "Stack $StackName has no output '$Key'" }
    return $value
}

function Get-StackParameter {
    param([string]$StackName, [string]$Key)
    $value = Invoke-Aws cloudformation describe-stacks --stack-name $StackName --region $Region `
        --query "Stacks[0].Parameters[?ParameterKey=='$Key'].ParameterValue | [0]" --output text
    return $value.Trim()
}

function Get-SsmSecretValue {
    param([string]$Name)
    return (Invoke-Aws ssm get-parameter --name $Name --with-decryption --region $Region `
        --query 'Parameter.Value' --output text).Trim()
}

function Save-Evidence {
    param([string]$Path, [Parameter(ValueFromRemainingArguments = $true)][string[]]$AwsArgs)
    $json = Invoke-Aws @AwsArgs
    Set-Content -Path (Join-Path $RepoRoot $Path) -Value $json -Encoding UTF8
}

function Invoke-Http {
    param([string]$Method, [string]$Uri, [hashtable]$Headers = $null, [string]$Body = $null, [string]$ContentType = $null)
    $params = @{ Uri = $Uri; Method = $Method; TimeoutSec = 15; UseBasicParsing = $true }
    if ($Headers) { $params.Headers = $Headers }
    if ($Body) { $params.Body = $Body }
    if ($ContentType) { $params.ContentType = $ContentType }
    return Invoke-RestMethod @params
}

Write-Host "=== Phase 6 deploy: env=$EnvName region=$Region ===" -ForegroundColor Cyan

Write-Host "`n[1/9] Lint templates"
if (Test-Command cfn-lint) {
    $lint = & cfn-lint (Join-Path $RepoRoot 'infra\sentinel-infra.yml') (Join-Path $RepoRoot 'infra\sentinel-app.yml')
    if ($LASTEXITCODE -ne 0) { throw "cfn-lint failed:`n$($lint | Out-String)" }
    Write-Host "  cfn-lint: clean"
}
else {
    Write-Host "  cfn-lint not installed, skipping"
}

Write-Host "`n[2/9] Ensure SSM secrets"
Ensure-SsmSecret "$SsmPrefix/RDS_MASTER_PASSWORD" 32
Ensure-SsmSecret "$SsmPrefix/SECRET_KEY" 64
Ensure-SsmSecret "$SsmPrefix/DEMO_ADMIN_PASSWORD" 24

Write-Host "`n[3/9] Deploy Stack A ($StackInfra)"
Remove-RollbackStack $StackInfra
$infraFirstRun = -not (Test-Stack $StackInfra)
$infraArgs = @(
    'cloudformation', 'deploy',
    '--stack-name', $StackInfra,
    '--template-file', (Join-Path $RepoRoot 'infra\sentinel-infra.yml'),
    '--region', $Region,
    '--parameter-overrides', "EnvName=$EnvName"
)
Invoke-Aws @infraArgs | Out-Null
if ($infraFirstRun) { Write-Host "  stack created" } else { Write-Host "  stack updated" }

$vpcId = Get-StackOutput $StackInfra 'VpcId'
$publicSubnets = Get-StackOutput $StackInfra 'PublicSubnetIds'
$albSg = Get-StackOutput $StackInfra 'AlbSecurityGroupId'
$appSg = Get-StackOutput $StackInfra 'AppSecurityGroupId'
$ecrUri = Get-StackOutput $StackInfra 'EcrRepositoryUri'
$dbEndpoint = Get-StackOutput $StackInfra 'DatabaseEndpoint'
$dbName = Get-StackOutput $StackInfra 'DatabaseName'
$dbUser = Get-StackOutput $StackInfra 'DatabaseUser'

Write-Host "`n[4/9] Compose DATABASE_URL into SSM"
$dbUrlParam = "$SsmPrefix/DATABASE_URL"
if (-not (Test-SsmParameter $dbUrlParam)) {
    $dbPassword = Get-SsmSecretValue "$SsmPrefix/RDS_MASTER_PASSWORD"
    $dbUrl = "postgresql+psycopg2://${dbUser}:${dbPassword}@${dbEndpoint}:5432/${dbName}"
    Invoke-Aws ssm put-parameter --name $dbUrlParam --type SecureString --value $dbUrl --region $Region | Out-Null
    Write-Host "  created: $dbUrlParam (from RDS endpoint + stored password)"
}
else {
    Write-Host "  exists: $dbUrlParam"
}

Write-Host "`n[5/9] Build and push image"
if (-not $SkipBuild) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & docker info 2>&1 | Out-Null
    $dockerOk = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = $prev
    if (-not $dockerOk) { throw "Docker is not running - start Docker Desktop and re-run." }
    & docker build -t "$EnvName-api:local" $RepoRoot
    if ($LASTEXITCODE -ne 0) { throw "docker build failed" }
}
$ecrHost = ($ecrUri -split '/')[0]
$login = Invoke-Aws ecr get-login-password --region $Region
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$login | & docker login --username AWS --password-stdin $ecrHost 2>&1 | Out-Null
$loginOk = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $prev
if (-not $loginOk) { throw "docker login to $ecrHost failed" }
$imageTag = Get-Date -Format 'yyyyMMddHHmmss'
$imageUri = "${ecrUri}:${imageTag}"
& docker tag "$EnvName-api:local" $imageUri
if ($LASTEXITCODE -ne 0) { throw "docker tag failed" }
& docker push $imageUri
if ($LASTEXITCODE -ne 0) { throw "docker push failed" }
Write-Host "  pushed: $imageUri"

Write-Host "`n[6/9] Deploy Stack B ($StackApp)"
Remove-RollbackStack $StackApp
$appArgs = @(
    'cloudformation', 'deploy',
    '--stack-name', $StackApp,
    '--template-file', (Join-Path $RepoRoot 'infra\sentinel-app.yml'),
    '--region', $Region,
    '--capabilities', 'CAPABILITY_NAMED_IAM',
    '--parameter-overrides',
    "EnvName=$EnvName",
    "VpcId=$vpcId",
    "PublicSubnetIds=$publicSubnets",
    "AlbSecurityGroupId=$albSg",
    "AppSecurityGroupId=$appSg",
    "EcrImageUri=$imageUri",
    "DatabaseUrlParameterName=$dbUrlParam",
    "SecretKeyParameterName=$SsmPrefix/SECRET_KEY",
    "DemoAdminPasswordParameterName=$SsmPrefix/DEMO_ADMIN_PASSWORD"
)
if ($AlarmEmail) { $appArgs += "AlarmEmail=$AlarmEmail" }
try {
    Invoke-Aws @appArgs | Out-Null
}
catch {
    Write-Host "`n  Stack B failed - diagnostics:" -ForegroundColor Yellow
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & aws iam get-role-policy --role-name "$EnvName-task-execution" --policy-name read-app-secrets --output json 2>&1 | ForEach-Object { "  $_" }
    $taskArns = & aws ecs list-tasks --cluster "$EnvName-cluster" --desired-status STOPPED --region $Region --query 'taskArns' --output text 2>&1
    $arnList = @(($taskArns -join ' ') -split '\s+' | Where-Object { $_ -like 'arn:*' })
    if ($arnList.Count -gt 0) {
        & aws ecs describe-tasks --cluster "$EnvName-cluster" --region $Region --tasks $arnList `
            --query 'sort_by(tasks,&stoppedAt)[-4:].{stopped:stoppedReason,code:stopCode}' --output json 2>&1 | ForEach-Object { "  $_" }
    }
    $ErrorActionPreference = $prev
    throw
}
Write-Host "  stack deployed"

$clusterName = Get-StackOutput $StackApp 'ClusterName'
$serviceName = Get-StackOutput $StackApp 'ServiceName'
$albUrl = Get-StackOutput $StackApp 'AlbUrl'

Write-Host "`n[7/9] Wait for service STABLE (timeout 15 min)"
$deadline = (Get-Date).AddMinutes(15)
$stable = $false
while ((Get-Date) -lt $deadline) {
    $svc = Invoke-Aws ecs describe-services --cluster $clusterName --services $serviceName --region $Region
    $state = ($svc | ConvertFrom-Json).services[0]
    $status = $state.status
    $running = $state.runningCount
    $desired = $state.desiredCount
    $primary = $state.deployments | Where-Object { $_.status -eq 'PRIMARY' } | Select-Object -First 1
    $rollout = if ($primary) { $primary.rolloutState } else { 'UNKNOWN' }
    if ($status -eq 'ACTIVE' -and $running -eq $desired -and $rollout -eq 'COMPLETED') {
        $stable = $true
        break
    }
    Write-Host "  status=$status running=$running/$desired rollout=$rollout"
    Start-Sleep -Seconds 15
}
if (-not $stable) {
    Write-Host "  service did not stabilize - recent events:" -ForegroundColor Yellow
    Invoke-Aws ecs describe-services --cluster $clusterName --services $serviceName --region $Region `
        --query 'services[0].{events:events[0:8]}' --output table
    throw "service $serviceName not stable after 15 minutes"
}
Write-Host "  service stable: $running/$desired tasks"

$smokeResults = @()
$smokeFailed = $false

if (-not $SkipSmoke) {
    Write-Host "`n[8/9] Smoke test $albUrl"
    $demoPassword = Get-SsmSecretValue "$SsmPrefix/DEMO_ADMIN_PASSWORD"

    function Add-Smoke {
        param([string]$Name, [bool]$Ok, [string]$Detail = '')
        $script:smokeResults += [pscustomobject]@{ Test = $Name; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Detail = $Detail }
        $color = if ($Ok) { 'Green' } else { 'Red' }
        Write-Host ("  [{0}] {1} {2}" -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $Name, $Detail) -ForegroundColor $color
        if (-not $Ok) { $script:smokeFailed = $true }
    }

    $readyOk = $false
    for ($i = 0; $i -lt 30 -and -not $readyOk; $i++) {
        try {
            $null = Invoke-Http GET "$albUrl/ready"
            $readyOk = $true
        }
        catch {
            Start-Sleep -Seconds 5
        }
    }
    Add-Smoke 'GET /ready' $readyOk 'first 200 within 2.5 min'
    if (-not $readyOk) { throw "API never became ready at $albUrl" }

    try { $null = Invoke-Http GET "$albUrl/health"; Add-Smoke 'GET /health' $true } catch { Add-Smoke 'GET /health' $false $_.Exception.Message }

    $token = $null
    try {
        $body = "username=admin&password=$([uri]::EscapeDataString($demoPassword))"
        $loginResp = Invoke-Http POST "$albUrl/auth/login" -Body $body -ContentType 'application/x-www-form-urlencoded'
        $token = $loginResp.access_token
        Add-Smoke 'POST /auth/login' ([bool]$token) 'JWT received'
    }
    catch { Add-Smoke 'POST /auth/login' $false $_.Exception.Message }

    if ($token) {
        try {
            $me = Invoke-Http GET "$albUrl/auth/me" -Headers @{ Authorization = "Bearer $token" }
            Add-Smoke 'GET /auth/me' ($me.username -eq 'admin') "user=$($me.username)"
        }
        catch { Add-Smoke 'GET /auth/me' $false $_.Exception.Message }
    }

    $itemId = $null
    try {
        $created = Invoke-Http POST "$albUrl/api/items" -ContentType 'application/json' `
            -Body '{"name":"phase6-smoke","description":"created by deploy script"}'
        $itemId = $created.id
        Add-Smoke 'POST /api/items' ([bool]$itemId) "id=$itemId"
    }
    catch { Add-Smoke 'POST /api/items' $false $_.Exception.Message }

    if ($itemId) {
        try {
            $listed = Invoke-Http GET "$albUrl/api/items"
            $found = @($listed | Where-Object { $_.id -eq $itemId }).Count -eq 1
            Add-Smoke 'GET /api/items' $found "count=$(@($listed).Count)"
        }
        catch { Add-Smoke 'GET /api/items' $false $_.Exception.Message }
        try {
            $got = Invoke-Http GET "$albUrl/api/items/$itemId"
            Add-Smoke "GET /api/items/$itemId" ($got.name -eq 'phase6-smoke') "name=$($got.name)"
        }
        catch { Add-Smoke "GET /api/items/$itemId" $false $_.Exception.Message }
        try {
            $updated = Invoke-Http PUT "$albUrl/api/items/$itemId" -ContentType 'application/json' `
                -Body '{"description":"updated by deploy script"}'
            Add-Smoke "PUT /api/items/$itemId" ($updated.description -eq 'updated by deploy script') ''
        }
        catch { Add-Smoke "PUT /api/items/$itemId" $false $_.Exception.Message }
        try {
            $prev = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            $code = (& curl.exe -s -o NUL -w "%{http_code}" -X DELETE "$albUrl/api/items/$itemId")
            $ErrorActionPreference = $prev
            Add-Smoke "DELETE /api/items/$itemId" ($code -eq '204') "status=$code"
        }
        catch { Add-Smoke "DELETE /api/items/$itemId" $false $_.Exception.Message }
    }

    try {
        $metrics = Invoke-Http GET "$albUrl/metrics"
        Add-Smoke 'GET /metrics' ($metrics -match 'sentinel_db_up') 'sentinel_db_up present'
    }
    catch { Add-Smoke 'GET /metrics' $false $_.Exception.Message }

    try {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $code = (& curl.exe -s -o NUL -w "%{http_code}" "$albUrl/debug/error")
        $ErrorActionPreference = $prev
        Add-Smoke 'DEBUG disabled (GET /debug/error -> 404)' ($code -eq '404') "status=$code"
    }
    catch { Add-Smoke 'DEBUG disabled' $false $_.Exception.Message }
}
else {
    Write-Host "`n[8/9] Smoke test skipped"
}

Write-Host "`n[9/9] Capture evidence"
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$evidenceDir = "docs/deploy/evidence/$stamp"
New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot $evidenceDir) | Out-Null

Save-Evidence "$evidenceDir/stack-infra.json" cloudformation describe-stacks --stack-name $StackInfra --region $Region
Save-Evidence "$evidenceDir/stack-app.json" cloudformation describe-stacks --stack-name $StackApp --region $Region
Save-Evidence "$evidenceDir/ecs-service.json" ecs describe-services --cluster $clusterName --services $serviceName --region $Region
Save-Evidence "$evidenceDir/ecs-cluster.json" ecs describe-clusters --clusters $clusterName --region $Region --include SETTINGS
$lbArn = Invoke-Aws elbv2 describe-load-balancers --names "$EnvName-alb" --region $Region --query 'LoadBalancers[0].LoadBalancerArn' --output text
Save-Evidence "$evidenceDir/target-group.json" elbv2 describe-target-groups --region $Region --load-balancer-arn $lbArn.Trim()
Save-Evidence "$evidenceDir/alarms.json" cloudwatch describe-alarms --region $Region `
    --alarm-names "$EnvName-unhealthy-hosts" "$EnvName-target-5xx" "$EnvName-latency-p95" "$EnvName-cpu-high" "$EnvName-memory-high"
Save-Evidence "$evidenceDir/ecs-task-definition.json" ecs describe-task-definition --region $Region `
    --task-definition "$EnvName-api"

$paramNames = Invoke-Aws ssm describe-parameters --region $Region `
    --filters "Key=Name,Values=$SsmPrefix" --query 'Parameters[].Name' --output text
Set-Content -Path (Join-Path $RepoRoot "$evidenceDir/ssm-parameter-names.txt") -Value $paramNames -Encoding UTF8

$summary = [pscustomobject]@{
    timestamp_utc       = (Get-Date).ToUniversalTime().ToString('o')
    region              = $Region
    env                 = $EnvName
    stack_infra         = $StackInfra
    stack_app           = $StackApp
    alb_url             = $albUrl
    image_uri           = $imageUri
    cluster             = $clusterName
    service             = $serviceName
    desired_count       = 2
    smoke_test_results  = $smokeResults
    smoke_test_passed   = (-not $smokeFailed)
}
$summary | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $RepoRoot "$evidenceDir/summary.json") -Encoding UTF8

Write-Host "`n=== Done ===" -ForegroundColor Cyan
Write-Host "API:      $albUrl"
Write-Host "Evidence: $evidenceDir/"
Write-Host "Cost:     ~`$46/mo while running - ./scripts/teardown.ps1 removes everything"
if ($smokeFailed) {
    Write-Host "SMOKE TESTS FAILED - see $evidenceDir/summary.json" -ForegroundColor Red
    exit 1
}
