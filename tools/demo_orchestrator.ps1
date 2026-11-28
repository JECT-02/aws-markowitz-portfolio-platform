# Automatic demo orchestrator: runs every 15 minutes and drives the full
# execution loop with precondition checks, so each step happens exactly when
# it is possible and every cycle is a safe no-op otherwise:
#   1. market open? (Alpaca clock)            -> else log and exit
#   2. seed orders filled? (>=5 positions)    -> else wait for the next cycle
#   3. STATE/CURRENT reconciled today?        -> else bootstrap from positions
#   4. today's proposal exists and is fresh?  -> else trigger the pipeline
#   5. PENDING proposal with drift>threshold? -> else nothing to do
#   6. approve: JWT + POST /rebalance (idempotent key per proposal)
# Every decision and every error is appended to monitoring/log-<day>.md.

$ErrorActionPreference = "Continue"
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$monitoringDir = Join-Path $repo "monitoring"
if (-not (Test-Path $monitoringDir)) { New-Item -ItemType Directory -Path $monitoringDir | Out-Null }
$day = (Get-Date).ToString("yyyy-MM-dd")
$logPath = Join-Path $monitoringDir ("log-" + $day + ".md")
$stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add(("### orquestador {0}" -f $stamp))

function Add-Line([string]$text) {
    $script:lines.Add("- " + $text)
    Write-Output $text
}

# --- credenciales ---------------------------------------------------------------
Get-Content (Join-Path $repo ".env") | ForEach-Object {
    if ($_ -match '^(AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_REGION)=(.*)$') {
        $name = $Matches[1]; $value = $Matches[2].Trim()
        if ($value) { Set-Item -Path ("env:" + $name) -Value $value }
    }
}
$apiKey = (aws ssm get-parameter --name /portfolio-markowitz/dev/alpaca/api-key --with-decryption --query 'Parameter.Value' --output text).Trim()
$secret = (aws ssm get-parameter --name /portfolio-markowitz/dev/alpaca/secret-key --with-decryption --query 'Parameter.Value' --output text).Trim()

# --- endpoint: desde el config.js desplegado (sin depender de terraform) ----------
$configJs = (curl.exe -s "https://d1iwsj5wscim2u.cloudfront.net/config.js") -join ""
$apiEndpoint = $null
if ($configJs -match 'apiEndpoint:\s*"([^"]+)"') { $apiEndpoint = $Matches[1] }
if (-not $apiEndpoint) { Add-Line "ERROR: no se resolvio el endpoint desde config.js desplegado"; Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine); exit 1 }

function Invoke-Api([string]$route) {
    $out = curl.exe -s ($apiEndpoint + $route) -H "Origin: https://d1iwsj5wscim2u.cloudfront.net"
    return (($out -join "") | ConvertFrom-Json)
}

# --- 1. mercado abierto -----------------------------------------------------------
$clock = ((curl.exe -s -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" "https://api.alpaca.markets/v2/clock") -join "") | ConvertFrom-Json
if (-not $clock.is_open) {
    Add-Line ("mercado cerrado (abre {0}); sin acciones" -f $clock.next_open)
    Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
    exit 0
}
Add-Line "mercado abierto"

# --- 2. ordenes seed llenadas -------------------------------------------------------
$positions = ((curl.exe -s -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" "https://paper-api.alpaca.markets/v2/positions") -join "") | ConvertFrom-Json
$positionCount = 0
if ($positions) { $positionCount = $positions.Count }
if ($positionCount -lt 5) {
    Add-Line ("ordenes seed sin llenar ({0} posiciones); esperando el siguiente ciclo" -f $positionCount)
    Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
    exit 0
}
Add-Line ("posiciones reales: {0}" -f $positionCount)

# --- 3. STATE/CURRENT del dia --------------------------------------------------------
$table = aws dynamodb list-tables --query 'TableNames[?contains(@, `portfolio-state`)]|[0]' --output text
$state = (aws dynamodb get-item --table-name $table --key '{"pk":{"S":"STATE"},"sk":{"S":"CURRENT"}}' --region $env:AWS_REGION --output json) -join "" | ConvertFrom-Json
$reconciledToday = $false
if ($state.Item -and $state.Item.reconciled_at.S -and $state.Item.reconciled_at.S.StartsWith($day)) {
    $reconciledToday = $true
    Add-Line ("STATE/CURRENT ya reconciliado hoy ({0})" -f $state.Item.reconciled_at.S)
}
if (-not $reconciledToday) {
    $bootstrap = powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo "tools\bootstrap_state.ps1") 2>&1
    Add-Line ("bootstrap STATE/CURRENT ejecutado: " + (($bootstrap | Select-Object -Last 1) -join " "))
}

# --- 4. propuesta del dia -------------------------------------------------------------
$proposal = Invoke-Api "/proposal"
if (-not $proposal.proposal_id) {
    Add-Line "sin propuesta en la API; disparando el pipeline"
} elseif ($proposal.metadata.run_date -ne $day) {
    Add-Line ("la propuesta es del {0}; disparando el pipeline para {1}" -f $proposal.metadata.run_date, $day)
    $proposal = $null
} elseif ($proposal.status -eq "EXECUTED" -or $proposal.status -eq "PARTIAL") {
    Add-Line ("propuesta de hoy ya ejecutada ({0}); nada que hacer" -f $proposal.status)
    Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
    exit 0
}

if (-not $proposal -or $proposal.metadata.run_date -ne $day) {
    $execName = "auto-demo-" + $day
    $account = aws sts get-caller-identity --query 'Account' --output text
    $arn = "arn:aws:states:us-east-1:{0}:stateMachine:portfolio-markowitz-aws-daily-dev" -f $account
    $result = aws stepfunctions start-execution --state-machine-arn $arn --name $execName --output text 2>&1
    if ($LASTEXITCODE -ne 0 -and $result -match "Duplicate") {
        Add-Line ("pipeline de hoy ya disparado ({0}); esperando que termine" -f $execName)
    } elseif ($LASTEXITCODE -ne 0) {
        Add-Line ("ERROR al disparar el pipeline: " + $result)
    } else {
        Add-Line ("pipeline disparado ({0}); la propuesta aparecera en el proximo ciclo" -f $execName)
    }
    Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
    exit 0
}

# --- 5. veredicto y 6. aprobacion -------------------------------------------------------
if ($proposal.status -eq "NO_REBALANCE") {
    Add-Line "propuesta del dia sin rebalanceo requerido; nada que hacer"
    Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
    exit 0
}
if ($proposal.status -ne "PENDING") {
    Add-Line ("propuesta del dia en estado inesperado {0}; sin acciones" -f $proposal.status)
    Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
    exit 0
}

$creds = @{}
Get-Content (Join-Path $repo "monitoring\demo-executor-credentials.txt") | ForEach-Object {
    $n, $v = $_ -split "=", 2
    $creds[$n] = $v
}
$auth = aws cognito-idp admin-initiate-auth --user-pool-id $creds["user_pool_id"] --client-id $creds["client_id"] --auth-flow ADMIN_USER_PASSWORD_AUTH --auth-parameters ("USERNAME=" + $creds["username"] + ",PASSWORD=" + $creds["password"]) --output json | ConvertFrom-Json
$token = $auth.AuthenticationResult.AccessToken
if (-not $token) { Add-Line "ERROR: no se obtuvo JWT"; }
else {
    $idempotencyKey = "auto-" + $proposal.proposal_id
    $tmp = [System.IO.Path]::GetTempFileName()
    [System.IO.File]::WriteAllText($tmp, ('{"proposal_id": "' + $proposal.proposal_id + '"}'), [System.Text.UTF8Encoding]::new($false))
    $response = curl.exe -s -X POST -H "Authorization: Bearer $token" -H "Idempotency-Key: $idempotencyKey" -H "Content-Type: application/json" --data-binary "@$tmp" ($apiEndpoint + "/rebalance")
    Remove-Item $tmp -ErrorAction SilentlyContinue
    Add-Line ("POST /rebalance ({0}): {1}" -f $idempotencyKey, (($response -join "").Substring(0, [Math]::Min(400, ($response -join "").Length))))
}
Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
