<#
.SYNOPSIS
  Generates Uptime Kuma monitor definitions and prints setup instructions.

.DESCRIPTION
  Uptime Kuma doesn't have a simple REST API — it uses Socket.io internally.
  This script reads config/services.json and outputs:
    1. A copy‑paste–ready JSON backup you can import via the UI
    2. Step-by-step instructions for manual monitor creation

  Run AFTER:
    1. Starting the stack with docker compose up -d
    2. Creating your Uptime Kuma admin account at http://localhost:3002

  Usage:
    .\scripts\setup-uptime-kuma.ps1
    .\scripts\setup-uptime-kuma.ps1 -DesktopIp "192.168.88.50"
#>

param(
    [string]$DesktopIp
)

Set-StrictMode -Version Latest
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

# ── Load configuration ────────────────────────────────────────────────────
$config = Get-Content (Join-Path $root "config\services.json") -Raw | ConvertFrom-Json

$envVars = @{}
$envFile = Join-Path $root ".env"
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.+)$') {
            $envVars[$Matches[1]] = $Matches[2].Trim().Trim("'`"")
        }
    }
}

$lanIp = $config.lan_ip
if (-not $DesktopIp) { $DesktopIp = $config.desktop_ip }

function Get-Port([string]$envKey, [int]$default) {
    if ($envVars[$envKey]) { return [int]$envVars[$envKey] }
    return $default
}

# ── Build monitor list ────────────────────────────────────────────────────
$monitors = @()
$id = 1

foreach ($svc in $config.local) {
    $port = Get-Port $svc.port_env $svc.port_default
    $url = "http://${lanIp}:${port}$($svc.ping_path)"

    $monitors += [ordered]@{
        id                = $id
        name              = $svc.name
        url               = $url
        type              = "http"
        interval          = 60
        retryInterval     = 30
        maxretries        = 3
        accepted_statuscodes = @("200-299")
        tags              = @($svc.category, "Laptop")
    }
    $id++

    # EmulatorJS management port
    if ($svc.manage_port_env) {
        $mgmtPort = Get-Port $svc.manage_port_env $svc.manage_port_default
        $monitors += [ordered]@{
            id                = $id
            name              = "$($svc.name) (Manage)"
            url               = "http://${lanIp}:${mgmtPort}/"
            type              = "http"
            interval          = 60
            retryInterval     = 30
            maxretries        = 3
            accepted_statuscodes = @("200-299")
            tags              = @($svc.category, "Laptop")
        }
        $id++
    }
}

foreach ($svc in $config.desktop) {
    $url = "http://${DesktopIp}:$($svc.port)$($svc.ping_path)"

    $monitors += [ordered]@{
        id                = $id
        name              = $svc.name
        url               = $url
        type              = "http"
        interval          = 120
        retryInterval     = 60
        maxretries        = 3
        accepted_statuscodes = @("200-299")
        tags              = @($svc.category, "Desktop")
    }
    $id++
}

# ── Output ────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "  Uptime Kuma Monitor Setup" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────" -ForegroundColor Gray
Write-Host ""
Write-Host "  $($monitors.Count) monitors to create." -ForegroundColor Green
Write-Host ""

# Print as a table
Write-Host "  #   Name                          URL" -ForegroundColor White
Write-Host "  ─── ───────────────────────────── ─────────────────────────────────────" -ForegroundColor Gray
foreach ($m in $monitors) {
    $num = $m.id.ToString().PadLeft(3)
    $name = $m.name.PadRight(29)
    Write-Host "  $num $name $($m.url)" -ForegroundColor Gray
}

Write-Host ""
Write-Host "  ──────────────────────────────────────────────" -ForegroundColor Gray
Write-Host ""
Write-Host "  HOW TO ADD MONITORS:" -ForegroundColor White
Write-Host ""
$kumaPort = Get-Port "UPTIME_KUMA_PORT" 3002
Write-Host "  1. Open Uptime Kuma: http://${lanIp}:${kumaPort}" -ForegroundColor Gray
Write-Host "  2. Create your admin account on first visit" -ForegroundColor Gray
Write-Host "  3. For each monitor above:" -ForegroundColor Gray
Write-Host "     a. Click 'Add New Monitor'" -ForegroundColor Gray
Write-Host "     b. Monitor Type: HTTP(s)" -ForegroundColor Gray
Write-Host "     c. Friendly Name: (from Name column)" -ForegroundColor Gray
Write-Host "     d. URL: (from URL column)" -ForegroundColor Gray
Write-Host "     e. Heartbeat Interval: 60s (local) or 120s (desktop)" -ForegroundColor Gray
Write-Host "     f. Click 'Save'" -ForegroundColor Gray
Write-Host ""
Write-Host "  TIP: Desktop monitors will show 'Down' when the desktop is off." -ForegroundColor Yellow
Write-Host "       That's expected — it's not always-on like the laptop." -ForegroundColor Yellow
Write-Host ""

# Save the monitor list to a file for reference
$outputFile = Join-Path $root "config\uptime-kuma-monitors.json"
$monitors | ConvertTo-Json -Depth 5 | Set-Content $outputFile -Encoding UTF8
Write-Host "  Monitor definitions saved to: config\uptime-kuma-monitors.json" -ForegroundColor Green
Write-Host ""
