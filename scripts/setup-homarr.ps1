<#
.SYNOPSIS
  Seeds the Homarr dashboard with apps for all local and desktop services.

.DESCRIPTION
  Run AFTER:
    1. Starting the stack: docker compose up -d
    2. Creating your Homarr admin account at http://localhost:7575
    3. Creating an API key: Management > Tools > API > Create API key

  Usage:
    .\scripts\setup-homarr.ps1 -ApiKey "abc123.xyz789token"
    .\scripts\setup-homarr.ps1 -ApiKey "abc123.xyz789token" -DesktopIp "192.168.88.50"

.NOTES
  Requires: PowerShell 5.1+, Homarr running and accessible.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$ApiKey,

    [string]$DesktopIp,
    [string]$HomarrUrl,
    [string]$BoardName = "lapstack"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

# ── Load configuration ────────────────────────────────────────────────────
$servicesFile = Join-Path $root "config\services.json"
if (-not (Test-Path $servicesFile)) {
    Write-Error "config\services.json not found. Run from the lapstack repo root."
    exit 1
}
$config = Get-Content $servicesFile -Raw | ConvertFrom-Json

# Load .env for port overrides
$envFile = Join-Path $root ".env"
$envVars = @{}
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.+)$') {
            $envVars[$Matches[1]] = $Matches[2].Trim().Trim("'`"")
        }
    }
}

$lanIp = $config.lan_ip
if (-not $HomarrUrl) {
    $homarrPort = if ($envVars["HOMARR_PORT"]) { $envVars["HOMARR_PORT"] } else { "7575" }
    $HomarrUrl = "http://${lanIp}:${homarrPort}"
}
if (-not $DesktopIp) {
    $DesktopIp = $config.desktop_ip
}

$headers = @{
    "ApiKey"       = $ApiKey
    "Content-Type" = "application/json"
}

# ── Helpers ───────────────────────────────────────────────────────────────
function Write-Step  { param([string]$msg) Write-Host "`n=== $msg ===" -ForegroundColor Cyan }
function Write-OK    { param([string]$msg) Write-Host "  OK    $msg" -ForegroundColor Green }
function Write-Warn  { param([string]$msg) Write-Host "  WARN  $msg" -ForegroundColor Yellow }
function Write-Err   { param([string]$msg) Write-Host "  ERROR $msg" -ForegroundColor Red }

function Get-Port([string]$envKey, [int]$default) {
    if ($envVars[$envKey]) { return [int]$envVars[$envKey] }
    return $default
}

function Invoke-Homarr {
    param(
        [string]$Endpoint,
        [string]$Method = "POST",
        [hashtable]$Body
    )
    $uri = "$HomarrUrl/api/trpc/$Endpoint"
    $jsonBody = @{ json = $Body } | ConvertTo-Json -Depth 10 -Compress
    try {
        $response = Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers -Body $jsonBody -ContentType "application/json"
        return $response
    }
    catch {
        $status = $_.Exception.Response.StatusCode.value__
        $detail = $_.ErrorDetails.Message
        Write-Err "API call to $Endpoint failed (HTTP $status): $detail"
        return $null
    }
}

Write-Host ""
Write-Host "  Homarr Dashboard Setup" -ForegroundColor Cyan
Write-Host "  LAN: $lanIp | Desktop: $DesktopIp" -ForegroundColor Gray
Write-Host ""

# ── 1. Verify connectivity ───────────────────────────────────────────────
Write-Step "Checking Homarr API"

try {
    $healthCheck = Invoke-RestMethod -Uri "$HomarrUrl/api/trpc/app.all" -Method GET -Headers $headers -ContentType "application/json"
    Write-OK "Connected to Homarr at $HomarrUrl"
}
catch {
    Write-Err "Cannot reach Homarr API at $HomarrUrl"
    Write-Host "    Make sure:" -ForegroundColor Yellow
    Write-Host "    1. Homarr is running: docker compose ps homarr" -ForegroundColor Yellow
    Write-Host "    2. You've created an admin account at $HomarrUrl" -ForegroundColor Yellow
    Write-Host "    3. Your API key is valid (Management > Tools > API)" -ForegroundColor Yellow
    exit 1
}

# Check which apps already exist
$existingApps = @()
if ($healthCheck.result -and $healthCheck.result.data -and $healthCheck.result.data.json) {
    $existingApps = $healthCheck.result.data.json | ForEach-Object { $_.name }
    if ($existingApps.Count -gt 0) {
        Write-Warn "$($existingApps.Count) apps already exist. Skipping duplicates."
    }
}

# ── 2. Create apps for LOCAL services ────────────────────────────────────
Write-Step "Creating local service apps"

$createdCount = 0
foreach ($svc in $config.local) {
    if ($existingApps -contains $svc.name) {
        Write-Host "  SKIP  $($svc.name) (already exists)" -ForegroundColor Gray
        continue
    }

    $port = Get-Port $svc.port_env $svc.port_default
    $url = "http://${lanIp}:${port}"
    $pingUrl = "http://${lanIp}:${port}$($svc.ping_path)"

    $appData = @{
        name        = $svc.name
        iconUrl     = $svc.icon
        url         = $url
        description = $svc.description
    }
    # Add pingUrl if different from main URL
    if ($svc.ping_path -and $svc.ping_path -ne "/") {
        $appData["pingUrl"] = $pingUrl
    }

    $result = Invoke-Homarr -Endpoint "app.create" -Body $appData
    if ($result) {
        Write-OK "$($svc.name) → $url"
        $createdCount++
    }

    # Create separate management entry for EmulatorJS
    if ($svc.name -eq "EmulatorJS" -and $svc.manage_port_env) {
        $mgmtName = "EmulatorJS (Manage)"
        if ($existingApps -contains $mgmtName) {
            Write-Host "  SKIP  $mgmtName (already exists)" -ForegroundColor Gray
        }
        else {
            $mgmtPort = Get-Port $svc.manage_port_env $svc.manage_port_default
            $mgmtResult = Invoke-Homarr -Endpoint "app.create" -Body @{
                name        = $mgmtName
                iconUrl     = $svc.icon
                url         = "http://${lanIp}:${mgmtPort}"
                description = "EmulatorJS ROM management panel"
            }
            if ($mgmtResult) {
                Write-OK "$mgmtName → http://${lanIp}:${mgmtPort}"
                $createdCount++
            }
        }
    }
}

# ── 3. Create apps for DESKTOP services ──────────────────────────────────
Write-Step "Creating desktop service apps"

foreach ($svc in $config.desktop) {
    if ($existingApps -contains $svc.name) {
        Write-Host "  SKIP  $($svc.name) (already exists)" -ForegroundColor Gray
        continue
    }

    $url = "http://${DesktopIp}:$($svc.port)"
    $appData = @{
        name        = $svc.name
        iconUrl     = $svc.icon
        url         = $url
        description = $svc.description
    }

    $result = Invoke-Homarr -Endpoint "app.create" -Body $appData
    if ($result) {
        Write-OK "$($svc.name) → $url"
        $createdCount++
    }
}

# ── 4. Create the board ──────────────────────────────────────────────────
Write-Step "Creating dashboard board"

$boardResult = Invoke-Homarr -Endpoint "board.create" -Body @{
    name       = $BoardName
    columnCount = 4
    isPublic   = $false
}
if ($boardResult) {
    Write-OK "Created board '$BoardName'"
    Write-Host ""
    Write-Host "  Board created, but widgets need to be placed via drag-and-drop." -ForegroundColor Gray
    Write-Host "  Open: $HomarrUrl/boards/$BoardName" -ForegroundColor Gray
    Write-Host "  Click the pencil icon (edit mode) and add app widgets for each service." -ForegroundColor Gray
}
else {
    Write-Warn "Board creation failed — it may already exist. Check $HomarrUrl/boards"
}

# ── 5. Summary ───────────────────────────────────────────────────────────
Write-Step "Setup complete"

Write-Host ""
Write-Host "  Created $createdCount apps in Homarr." -ForegroundColor Green
Write-Host ""
Write-Host "  Remaining manual steps:" -ForegroundColor White
Write-Host "  1. Open $HomarrUrl/boards/$BoardName" -ForegroundColor Gray
Write-Host "  2. Enter edit mode (pencil icon top-right)" -ForegroundColor Gray
Write-Host "  3. Add 'App' widgets for each service" -ForegroundColor Gray
Write-Host "  4. Optionally add widgets: Clock, Weather, System Info" -ForegroundColor Gray
Write-Host "  5. Organize the grid layout as you prefer" -ForegroundColor Gray
Write-Host "  6. Set as your home board (three-dot menu > Set as home board)" -ForegroundColor Gray
Write-Host ""
