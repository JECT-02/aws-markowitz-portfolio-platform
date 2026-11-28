# Persistent demo automation: runs the orchestrator every 15 minutes in an
# endless loop. Launched detached (Start-Process) or from the Startup folder;
# every cycle appends its decisions to monitoring/log-<day>.md and exits are
# never fatal: the loop always continues to the next cycle.

$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$orchestrator = Join-Path $repo "tools\demo_orchestrator.ps1"
$monitor = Join-Path $repo "tools\local_monitor.ps1"
$log = Join-Path $repo "monitoring\loop.txt"
# One loop at a time: the Startup shortcut and a manual launch must not both
# drive cycles (the orchestrator itself is idempotent, but avoid the waste).
$mutex = New-Object System.Threading.Mutex($false, "MarkowitzDemoLoop")
$acquired = $false
try {
    $acquired = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    # El dueño anterior murió: la propiedad se transfiere a este proceso.
    $acquired = $true
}
if (-not $acquired) {
    Add-Content -Path $log -Encoding utf8 -Value ("{0} ya existe otro bucle; saliendo" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"))
    exit 0
}
while ($true) {
    # Hidden windows: neither the orchestrator nor the monitor may flash a
    # console in the user's session.
    try {
        powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $orchestrator 2>&1 | Out-Null
        powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $monitor 2>&1 | Out-Null
        ("{0} ciclo completado exit {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $LASTEXITCODE) |
            Add-Content -Path $log -Encoding utf8
    } catch {
        ("{0} ciclo con excepcion: {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $_.Exception.Message) |
            Add-Content -Path $log -Encoding utf8
    }
    Start-Sleep -Seconds 900
}
