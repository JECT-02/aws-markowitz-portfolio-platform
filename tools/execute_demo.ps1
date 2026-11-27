# Approves and executes the pending rebalance through the real API:
# obtains the Cognito JWT (ADMIN_USER_PASSWORD_AUTH) for the operator user
# in the executors group, then POSTs /rebalance with a deterministic
# Idempotency-Key. Requires a PENDING proposal and an open market; a
# market-closed rejection is the system working as designed (AGENTS.md 6.4).

$ErrorActionPreference = "Continue"
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)

Get-Content (Join-Path $repo ".env") | ForEach-Object {
    if ($_ -match '^(AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_REGION)=(.*)$') {
        $name = $Matches[1]; $value = $Matches[2].Trim()
        if ($value) { Set-Item -Path ("env:" + $name) -Value $value }
    }
}

$creds = @{}
Get-Content (Join-Path $repo "monitoring\demo-executor-credentials.txt") | ForEach-Object {
    $n, $v = $_ -split "=", 2
    $creds[$n] = $v
}

Push-Location (Join-Path $repo "infra\envs\dev")
$apiEndpoint = terraform output -raw api_endpoint
Pop-Location

# The proposal to approve is whatever /proposal serves (the newest run).
try {
    $proposal = (curl.exe -s ($apiEndpoint + "/proposal") -H "Origin: https://d1iwsj5wscim2u.cloudfront.net") -join "" | ConvertFrom-Json
    $proposalId = $proposal.proposal_id
} catch { $proposalId = $null }

$auth = aws cognito-idp admin-initiate-auth --user-pool-id $creds["user_pool_id"] --client-id $creds["client_id"] --auth-flow ADMIN_USER_PASSWORD_AUTH --auth-parameters ("USERNAME=" + $creds["username"] + ",PASSWORD=" + $creds["password"]) --output json | ConvertFrom-Json
$token = $auth.AuthenticationResult.AccessToken
if (-not $token) { Write-Output "ERROR: no se obtuvo JWT"; exit 1 }
Write-Output ("JWT obtenido (len " + $token.Length + ")")

$idempotencyKey = "demo-rebalance-" + (Get-Date).ToString("yyyy-MM-dd") + "-v1"
$tmp = [System.IO.Path]::GetTempFileName()
[System.IO.File]::WriteAllText($tmp, '{"proposal_id": "' + $proposalId + '"}', [System.Text.UTF8Encoding]::new($false))
$response = curl.exe -s -X POST -H "Authorization: Bearer $token" -H "Idempotency-Key: $idempotencyKey" -H "Content-Type: application/json" --data-binary "@$tmp" ($apiEndpoint + "/rebalance")
Remove-Item $tmp -ErrorAction SilentlyContinue
Write-Output ("POST /rebalance -> " + $response)
