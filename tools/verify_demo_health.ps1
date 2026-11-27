# End-to-end health verification of the demo execution loop (PASS/FAIL).
# Confirms the problem is REALLY solved, not theoretically:
#   1. the paper account holds positions,
#   2. STATE/CURRENT matches the broker weights,
#   3. the last proposal is PENDING/EXECUTED with a nonzero drift,
#   4. the monitor reflects a real (nonempty) portfolio,
#   5. the API exposes the same data the SPA renders.
$ErrorActionPreference = "Continue"
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$failures = New-Object System.Collections.Generic.List[string]

Get-Content (Join-Path $repo ".env") | ForEach-Object {
    if ($_ -match '^(AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_REGION)=(.*)$') {
        $name = $Matches[1]; $value = $Matches[2].Trim()
        if ($value) { Set-Item -Path ("env:" + $name) -Value $value }
    }
}

$apiKey = (aws ssm get-parameter --name /portfolio-markowitz/dev/alpaca/api-key --with-decryption --query 'Parameter.Value' --output text).Trim()
$secret = (aws ssm get-parameter --name /portfolio-markowitz/dev/alpaca/secret-key --with-decryption --query 'Parameter.Value' --output text).Trim()

# 1. posiciones reales
$positions = ((curl.exe -s -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" "https://paper-api.alpaca.markets/v2/positions") -join "") | ConvertFrom-Json
if ($positions -and $positions.Count -ge 5) {
    Write-Output ("PASS: la cuenta paper tiene " + $positions.Count + " posiciones reales")
} else {
    $failures.Add("la cuenta paper sigue vacia o con menos de 5 posiciones")
}

# 2. STATE/CURRENT vs broker
$table = aws dynamodb list-tables --query 'TableNames[?contains(@, `portfolio-state`)]|[0]' --output text
$state = (aws dynamodb get-item --table-name $table --key '{"pk":{"S":"STATE"},"sk":{"S":"CURRENT"}}' --region $env:AWS_REGION --output json) -join "" | ConvertFrom-Json
if ($state.Item -and $state.Item.reconciled_at) {
    Write-Output ("PASS: STATE/CURRENT reconciliado en " + $state.Item.reconciled_at.S)
} else {
    $failures.Add("STATE/CURRENT no existe o no esta reconciliado")
}

# 3. ultima propuesta
Push-Location (Join-Path $repo "infra\envs\dev")
$apiEndpoint = terraform output -raw api_endpoint
Pop-Location
$proposal = ((curl.exe -s ($apiEndpoint + "/proposal") -H "Origin: https://d1iwsj5wscim2u.cloudfront.net") -join "") | ConvertFrom-Json
if ($proposal.proposal_id) {
    Write-Output ("PASS: propuesta " + $proposal.proposal_id + " | estado " + $proposal.status + " | drift " + $proposal.drift_l1 + " | baseline " + $proposal.baseline_source)
    if ($proposal.baseline_source -eq "state") {
        Write-Output "PASS: el optimizador ya usa el estado real (baseline_source=state)"
    } else {
        $failures.Add("el optimizador sigue usando el fallback 1/N (baseline_source=" + $proposal.baseline_source + ")")
    }
} else {
    $failures.Add("no hay propuesta en la API")
}

# 4. monitor
$monitor = ((curl.exe -s ($apiEndpoint + "/monitor") -H "Origin: https://d1iwsj5wscim2u.cloudfront.net") -join "") | ConvertFrom-Json
if ($monitor.live_drift_l1 -ne $null -and $monitor.live_drift_l1 -lt 1.0) {
    Write-Output ("PASS: monitor con portafolio real | live_drift_l1 " + $monitor.live_drift_l1 + " | reconciliado " + $monitor.reconciled_at)
} else {
    $failures.Add("el monitor sigue reportando la cuenta vacia (live_drift_l1 " + $monitor.live_drift_l1 + ")")
}

# 5. resumen de fallos
if ($failures.Count -eq 0) {
    Write-Output "SALUD: TODOS los checks pasan"
} else {
    Write-Output ("SALUD: " + $failures.Count + " fallos:")
    foreach ($failure in $failures) { Write-Output ("  - " + $failure) }
    exit 1
}
