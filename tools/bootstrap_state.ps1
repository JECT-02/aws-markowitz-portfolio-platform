# Bootstrap the optimizer state: read the REAL paper-account positions and
# write them to DynamoDB STATE/CURRENT so the next optimizer run measures the
# drift against the actual portfolio instead of the 1/N fallback.
# Run AFTER the seed orders have filled (a market day after
# tools/seed_paper_portfolio.ps1, ~10:00 ET). Uses Decimal-encoded numbers
# (AGENTS.md section 7.2) and overwrites the current state intentionally:
# this is the one-time initial-state bootstrap of the demo.

$ErrorActionPreference = "Continue"
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)

Get-Content (Join-Path $repo ".env") | ForEach-Object {
    if ($_ -match '^(AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_REGION)=(.*)$') {
        $name = $Matches[1]; $value = $Matches[2].Trim()
        if ($value) { Set-Item -Path ("env:" + $name) -Value $value }
    }
}

$apiKey = (aws ssm get-parameter --name /portfolio-markowitz/dev/alpaca/api-key --with-decryption --query 'Parameter.Value' --output text).Trim()
$secret = (aws ssm get-parameter --name /portfolio-markowitz/dev/alpaca/secret-key --with-decryption --query 'Parameter.Value' --output text).Trim()
$region = $env:AWS_REGION
$table = aws dynamodb list-tables --query 'TableNames[?contains(@, `portfolio-state`)]|[0]' --output text

$out = curl.exe -s -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" "https://paper-api.alpaca.markets/v2/positions"
$positions = ($out -join "") | ConvertFrom-Json
if (-not $positions -or $positions.Count -lt 5) {
    Write-Output "ERROR: menos de 5 posiciones en la cuenta paper; las ordenes seed aun no se llenan"
    exit 1
}

$account = (curl.exe -s -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" "https://paper-api.alpaca.markets/v2/account") -join "" | ConvertFrom-Json
$equity = [double]$account.equity
Write-Output ("cuenta paper: equity $" + [Math]::Round($equity, 2) + " | posiciones " + $positions.Count)

$weights = @{}
$valueBySymbol = @{}
$totalValue = 0.0
foreach ($p in $positions) {
    $value = [double]$p.market_value
    $valueBySymbol[$p.symbol] = $value
    $totalValue += $value
}
foreach ($symbol in $valueBySymbol.Keys) {
    $weights[$symbol] = [Math]::Round($valueBySymbol[$symbol] / $totalValue, 6)
}
# DynamoDB numbers are Decimal strings inside an M map of AttributeValues.
$m = @{}
foreach ($symbol in $weights.Keys) { $m[$symbol] = @{ N = [string]$weights[$symbol] } }

$now = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
$item = @{
    pk            = @{ S = "STATE" }
    sk            = @{ S = "CURRENT" }
    weights       = @{ M = $m }
    reconciled_at = @{ S = $now }
    account_value = @{ N = [string]$equity }
}

$itemJson = $item | ConvertTo-Json -Depth 6 -Compress
$tmp = [System.IO.Path]::GetTempFileName()
[System.IO.File]::WriteAllText($tmp, $itemJson, [System.Text.UTF8Encoding]::new($false))
$null = aws dynamodb put-item --table-name $table --item "file://$($tmp -replace '\\','/')" --region $region
Remove-Item $tmp -ErrorAction SilentlyContinue
if ($LASTEXITCODE -eq 0) {
    Write-Output "STATE/CURRENT escrito con las posiciones reales:"
    foreach ($symbol in $weights.Keys) { Write-Output ("  " + $symbol + ": " + $weights[$symbol]) }
    Write-Output ("account_value: " + $equity)
} else {
    Write-Output "ERROR: put-item fallo"
    exit 1
}
