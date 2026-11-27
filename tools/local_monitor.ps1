# Local primitive log for the Markowitz demo.
# Every run fetches the four public endpoints (exactly what the SPA fetches)
# and appends a timestamped, human-readable block to monitoring/log-YYYY-MM-DD.md,
# plus a raw JSON snapshot to monitoring/latest.json for exact diffing.
# Errors are recorded, never swallowed (AGENTS.md section 7).

$ErrorActionPreference = "Continue"
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$monitoringDir = Join-Path $repo "monitoring"
if (-not (Test-Path $monitoringDir)) {
    New-Item -ItemType Directory -Path $monitoringDir | Out-Null
}
$day = (Get-Date).ToString("yyyy-MM-dd")
$logPath = Join-Path $monitoringDir ("log-" + $day + ".md")
$latestPath = Join-Path $monitoringDir "latest.json"

# Credentials first: the AWS CLI calls below (endpoint resolution and the
# aws checks) need them, and the .env never leaves this machine.
$envFile = Join-Path $repo ".env"
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^(AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_REGION)=(.*)$') {
            $name = $Matches[1]; $value = $Matches[2].Trim()
            if ($value) { Set-Item -Path ("env:" + $name) -Value $value }
        }
    }
}

# The repo's web/config.js carries Terraform placeholders; the real endpoint
# only exists in the deployed file. Resolve it from the terraform output.
$stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
$apiEndpoint = $null
$configText = Get-Content (Join-Path $repo "web\config.js") -Raw
if ($configText -match 'apiEndpoint:\s*"([^"]+)"' -and $Matches[1] -notlike "*{{*") {
    $apiEndpoint = $Matches[1]
}
if (-not $apiEndpoint) {
    $terraformDir = Join-Path $repo "infra\envs\dev"
    if (Test-Path (Join-Path $terraformDir "backend.hcl")) {
        # Push-Location instead of -chdir: in a PS 5.1 script the
        # -chdir=$var token is passed through without interpolation.
        Push-Location $terraformDir
        $apiEndpoint = terraform output -raw api_endpoint 2>$null
        Pop-Location
    }
}
if (-not $apiEndpoint) {
    Add-Content -Path $logPath -Encoding utf8 -Value ("## {0} - ERROR: sin apiEndpoint (config.js tiene placeholder y no hay backend.hcl/credenciales)" -f $stamp)
    exit 1
}

$raw = @{}
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add(("## {0} - snapshot" -f $stamp))

foreach ($route in @("proposal", "monitor", "backtest", "prices")) {
    try {
        $response = Invoke-WebRequest -Uri ($apiEndpoint + "/" + $route) -UseBasicParsing -TimeoutSec 45
        $raw[$route] = $response.Content
        $lines.Add(("- {0}: HTTP 200" -f $route))
    }
    catch {
        $code = ""
        try { $code = $_.Exception.Response.StatusCode.value__ } catch { }
        $raw[$route] = $null
        $lines.Add(("- {0}: ERROR HTTP {1}" -f $route, $code))
    }
}

function Format-Age([string]$isoTimestamp) {
    if (-not $isoTimestamp) { return "n/a" }
    try {
        $value = [DateTime]::Parse($isoTimestamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $age = ((Get-Date) - $value.ToUniversalTime().ToLocalTime()).TotalMinutes
        return ("{0} (edad {1:N0} min)" -f $isoTimestamp, $age)
    }
    catch { return $isoTimestamp }
}

# --- propuesta -----------------------------------------------------------------
if ($raw["proposal"]) {
    $proposal = $raw["proposal"] | ConvertFrom-Json
    $lines.Add(("- propuesta: {0} | estado {1} | run {2} | drift_prop {3} | rebalance_required {4}" -f `
        $proposal.proposal_id, $proposal.status, $proposal.metadata.run_date, `
        $proposal.drift_l1, $proposal.rebalance_required))
}

# --- precios + portafolio demo ---------------------------------------------------
$demoDrift = $null
$portfolioValue = $null
if ($raw["prices"]) {
    $prices = $raw["prices"] | ConvertFrom-Json
    $age = Format-Age $prices.as_of
    $holdings = @{ AGG = 90; EEM = 120; EFA = 80; GLD = 60; IWM = 55; LQD = 70; QQQ = 40; SPY = 30; TLT = 75; VNQ = 85 }
    $total = 0.0
    foreach ($symbol in $holdings.Keys) {
        $total += $holdings[$symbol] * [double]$prices.prices.$symbol
    }
    $portfolioValue = ("{0:N2}" -f $total)
    $lines.Add(("- precios: as_of {0} | feed {1} | valor demo {2}" -f $age, $prices.feed, $portfolioValue))
}

# --- drift demo contra la propuesta ----------------------------------------------
if ($raw["prices"]) {
    $prices = $raw["prices"] | ConvertFrom-Json
    $proposal = $raw["proposal"] | ConvertFrom-Json
    if ($prices.prices -and $proposal.weights) {
        $weightsActual = @{ }
        $total = 0.0
        foreach ($symbol in $holdings.Keys) {
            $values = [double]($holdings[$symbol] * [double]$prices.prices.$symbol)
            $weightsActual[$symbol] = $values
            $total += $values
        }
        $drift = 0.0
        foreach ($symbol in $proposal.weights.PSObject.Properties.Name) {
            $target = [double]$proposal.weights.$symbol
            $actual = 0.0
            if ($weightsActual.ContainsKey($symbol)) { $actual = $weightsActual[$symbol] / $total }
            $drift += [Math]::Abs($target - $actual)
        }
        $demoDrift = $drift
        $verdict = if ($drift -gt 0.10) { "REBALANCEAR" } else { "mantener" }
        $lines.Add(("- veredicto demo: {0} (drift {1:P1} vs w*)" -f $verdict, $drift))
    }
}

# --- monitor ---------------------------------------------------------------------
if ($raw["monitor"]) {
    $monitor = $raw["monitor"] | ConvertFrom-Json
    $realDrift = $monitor.live_drift_l1
    if (-not $realDrift) { $realDrift = $monitor.drift_l1 }
    $lines.Add(("- monitor: actualizado {0} | drift_cuenta_real {1} | reconciliado {2}" -f `
        (Format-Age $monitor.monitor_updated_at), $realDrift, $monitor.reconciled_at))
}

# --- backtest --------------------------------------------------------------------
if ($raw["backtest"]) {
    $backtest = $raw["backtest"] | ConvertFrom-Json
    $lines.Add(("- backtest: generado {0}" -f (Format-Age $backtest.generated_at)))
}

# --- estado aws (usa las credenciales cargadas al inicio) ---------------------------
$awsOk = $false
try {
    $identity = aws sts get-caller-identity --output text --query 'UserId' 2>$null
    if ($LASTEXITCODE -eq 0 -and $identity) {
        $awsOk = $true
        $schedules = aws scheduler list-schedules --query 'Schedules[].{n:Name,e:State}' --output text 2>$null
        $lines.Add(("- aws schedules: {0}" -f ($schedules -join "; ")))
        $exec = aws stepfunctions list-executions --state-machine-arn "arn:aws:states:us-east-1:978557329166:stateMachine:portfolio-markowitz-aws-daily-dev" --max-results 1 --output json 2>$null | ConvertFrom-Json
        if ($exec.executions.Count -gt 0) {
            $last = $exec.executions[0]
            $lines.Add(("- aws ultima ejecucion daily: {0} | {1} | {2}" -f $last.name, $last.status, $last.startDate))
        } else {
            $lines.Add("- aws ultima ejecucion daily: ninguna")
        }
    }
}
catch {
    $lines.Add("- aws: sin credenciales o error de CLI (se omiten los checks de aws)")
}

Add-Content -Path $logPath -Encoding utf8 -Value ($lines -join [Environment]::NewLine)
Add-Content -Path $logPath -Encoding utf8 -Value ""

# Raw snapshot for exact diffing across runs (overwritten each cycle).
[System.IO.File]::WriteAllText($latestPath, ($raw | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
Write-Output ("snapshot registrado en " + $logPath)
