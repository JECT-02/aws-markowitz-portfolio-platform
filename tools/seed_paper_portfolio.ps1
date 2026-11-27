# Seeds the Alpaca paper account with the demo portfolio (one-time bootstrap).
# Places integer-share GTC market BUY orders scaled to ~$95,000 total so the
# account never uses margin; each order carries a deterministic
# client_order_id (seed-<symbol>-v1) and is skipped if it already exists, so
# re-running the script is safe (AGENTS.md section 6.9 idempotency).
# Orders placed while the market is closed are queued by Alpaca and fill at
# the next open. Uses curl.exe: Invoke-RestMethod in PS 5.1 throws a
# NullReferenceException against the Alpaca data API (verified 2026-11-27).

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
if (-not $apiKey -or -not $secret) { throw "no se pudieron leer las credenciales de Alpaca desde SSM" }

function Invoke-Alpaca([string]$method, [string]$url, [string]$body = "") {
    $tmp = [System.IO.Path]::GetTempFileName()
    if ($body) {
        [System.IO.File]::WriteAllText($tmp, $body, [System.Text.UTF8Encoding]::new($false))
        $out = curl.exe -s -X $method -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" -H "Content-Type: application/json" --data-binary "@$tmp" $url
    } else {
        $out = curl.exe -s -X $method -H "APCA-API-KEY-ID: $apiKey" -H "APCA-API-SECRET-KEY: $secret" $url
    }
    Remove-Item $tmp -ErrorAction SilentlyContinue
    return ($out -join "") | ConvertFrom-Json
}

$symbols = @("AGG", "EEM", "EFA", "GLD", "IWM", "LQD", "QQQ", "SPY", "TLT", "VNQ")
$symbolsParam = [string]::Join(",", $symbols)
$trades = Invoke-Alpaca "GET" ("https://data.alpaca.markets/v2/stocks/trades/latest?symbols=" + $symbolsParam + "&feed=iex")

$budgetPerAsset = 95000.0 / $symbols.Count
$estimatedTotal = 0.0
$quantities = @{}
foreach ($symbol in $symbols) {
    $price = [double]$trades.trades.$symbol.p
    if ($price -le 0) { throw ("precio invalido para " + $symbol) }
    $quantity = [Math]::Floor($budgetPerAsset / $price)
    $clientOrderId = "seed-" + $symbol.ToLower() + "-v1"

    $existing = $null
    try { $existing = Invoke-Alpaca "GET" ("https://paper-api.alpaca.markets/v2/orders/" + $clientOrderId + ":by_client_order_id") } catch { }
    if ($existing -and $existing.client_order_id -eq $clientOrderId) {
        Write-Output ($symbol + ": ya sembrado (estado " + $existing.status + ", id " + $existing.id + ")")
        $quantities[$symbol] = $quantity
        $estimatedTotal += $quantity * $price
        continue
    }

    $body = @{
        symbol          = $symbol
        qty             = $quantity
        side            = "buy"
        type            = "market"
        time_in_force   = "gtc"
        client_order_id = $clientOrderId
    } | ConvertTo-Json -Compress
    $order = Invoke-Alpaca "POST" "https://paper-api.alpaca.markets/v2/orders" $body
    if ($order.message) {
        Write-Output ($symbol + ": ERROR " + $order.message)
        continue
    }
    Write-Output ($symbol + ": ORDEN CREADA qty=" + $quantity + " (~$" + [Math]::Round($quantity * $price, 2) + ") client_order_id=" + $clientOrderId + " status=" + $order.status)
    $quantities[$symbol] = $quantity
    $estimatedTotal += $quantity * $price
}

Write-Output ("total estimado del portafolio sembrado: $" + [Math]::Round($estimatedTotal, 2))
Write-Output ("cantidades definitivas del demo (pegar en DEMO_HOLDINGS del SPA):")
foreach ($symbol in $symbols) { Write-Output ("  " + $symbol + ": " + $quantities[$symbol]) }
