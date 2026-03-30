<#
.SYNOPSIS
  Turnkey bootstrap for the Lapstack Docker Compose stack.
  Checks prerequisites, generates .env, starts containers, waits for health.

.DESCRIPTION
  Run from the repository root:  .\scripts\bootstrap.ps1

.NOTES
  Requires: Docker Desktop (WSL 2 backend), PowerShell 5.1+
#>

param(
    [switch]$SkipStart,
    [switch]$GpuEnabled,
    [switch]$ResetVolumes
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Push-Location $root

# ── Helpers ────────────────────────────────────────────────────────────────
function Write-Step  { param([string]$msg) Write-Host "`n=== $msg ===" -ForegroundColor Cyan }
function Write-OK    { param([string]$msg) Write-Host "  OK    $msg" -ForegroundColor Green }
function Write-Warn  { param([string]$msg) Write-Host "  WARN  $msg" -ForegroundColor Yellow }
function Write-Err   { param([string]$msg) Write-Host "  ERROR $msg" -ForegroundColor Red }

function New-Password([int]$len = 16) {
    $chars = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    -join ((1..$len) | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
}

function New-HexSecret([int]$bytes = 32) {
    -join ((1..$bytes) | ForEach-Object { '{0:x2}' -f (Get-Random -Maximum 256) })
}

Write-Host ""
Write-Host "  Lapstack Bootstrap" -ForegroundColor Cyan
Write-Host "  GTX 1650 Mobile / i5-10300H / 32 GB" -ForegroundColor Gray
Write-Host ""

# ── 1. Pre-flight: Docker ─────────────────────────────────────────────────
Write-Step "Checking prerequisites"

# Docker installed?
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Err "Docker not found."
    Write-Host ""
    Write-Host "  Install Docker Desktop for Windows:" -ForegroundColor Yellow
    Write-Host "  https://www.docker.com/products/docker-desktop/" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  Then enable the WSL 2 backend in Settings > General." -ForegroundColor Yellow
    Pop-Location; exit 1
}
Write-OK "Docker CLI found"

# Docker daemon running?
$dockerInfo = docker info 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Err "Docker daemon is not running."
    Write-Host "  Start Docker Desktop and try again." -ForegroundColor Yellow
    Pop-Location; exit 1
}
Write-OK "Docker daemon is running"

# Docker Compose V2?
$composeVer = docker compose version 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Err "Docker Compose V2 not available."
    Write-Host "  Update Docker Desktop to 4.25+ or install the compose plugin." -ForegroundColor Yellow
    Pop-Location; exit 1
}
Write-OK "Docker Compose V2 available ($($composeVer.Trim()))"

# WSL 2 backend?
$wslCheck = $dockerInfo | Select-String -Pattern "Operating System:" -SimpleMatch
if ($wslCheck -and $wslCheck -match "WSL|wsl|Docker Desktop") {
    Write-OK "WSL 2 backend detected"
} else {
    Write-Warn "Could not confirm WSL 2 backend — Docker may still work"
}

# ── 2. Pre-flight: NVIDIA GPU ─────────────────────────────────────────────
Write-Step "Checking GPU (optional)"

$gpuAvailable = $false
if (Get-Command "nvidia-smi" -ErrorAction SilentlyContinue) {
    $nvsmi = nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader 2>&1
    if ($LASTEXITCODE -eq 0) {
        $gpuAvailable = $true
        Write-OK "NVIDIA GPU detected: $($nvsmi.Trim())"

        # Check NVIDIA Container Toolkit by trying a quick runtime test
        $nctCheck = docker info 2>&1 | Select-String -Pattern "nvidia" -SimpleMatch
        if ($nctCheck) {
            Write-OK "NVIDIA Container Toolkit available"
        } else {
            Write-Warn "NVIDIA runtime not detected in Docker — GPU passthrough may not work"
            Write-Host "    Docker Desktop on Windows typically handles this via WSL 2." -ForegroundColor Gray
            Write-Host "    If GPU compose fails, ensure you have the latest NVIDIA driver." -ForegroundColor Gray
        }
    } else {
        Write-Warn "nvidia-smi found but failed — GPU may not be available"
    }
} else {
    Write-Warn "nvidia-smi not found — GPU passthrough will be skipped"
    Write-Host "    This is fine. Jellyfin will use CPU transcoding." -ForegroundColor Gray
}

if ($GpuEnabled -and -not $gpuAvailable) {
    Write-Warn "-GpuEnabled specified but no GPU detected — will attempt anyway"
}

# Auto-enable GPU if available and not explicitly disabled
if ($gpuAvailable -and -not $GpuEnabled) {
    Write-Host "  TIP: GPU detected. Use -GpuEnabled to enable NVENC + CUDA acceleration." -ForegroundColor Gray
}

# ── 3. Pre-flight: Repository ─────────────────────────────────────────────
Write-Step "Checking repository"

if (-not (Test-Path "docker-compose.yml")) {
    Write-Err "docker-compose.yml not found. Run this script from the lapstack repo root."
    Pop-Location; exit 1
}
Write-OK "Found docker-compose.yml"

if (-not (Test-Path ".env.example")) {
    Write-Err ".env.example not found."
    Pop-Location; exit 1
}
Write-OK "Found .env.example"

if ($GpuEnabled -and -not (Test-Path "docker-compose.gpu.yml")) {
    Write-Err "docker-compose.gpu.yml not found but -GpuEnabled was specified."
    Pop-Location; exit 1
}

# ── 4. Pre-flight: Disk space ─────────────────────────────────────────────
$drive = (Get-Item .).PSDrive
$freeGB = [math]::Round($drive.Free / 1GB, 1)
if ($freeGB -lt 30) {
    Write-Warn "Only $freeGB GB free on $($drive.Name): — recommend at least 50 GB"
} else {
    Write-OK "$freeGB GB free disk space"
}

# ── 5. Pre-flight: Ports ──────────────────────────────────────────────────
Write-Step "Checking port availability"

$portsToCheck = @{
    "Homarr"          = 7575
    "Portainer"       = 9000
    "Jellyfin"        = 8096
    "Immich"          = 2283
    "Syncthing GUI"   = 8384
    "Syncthing Sync"  = 22000
    "WireGuard"       = 51820
    "WireGuard UI"    = 51821
    "Code-server"     = 8443
    "IT Tools"        = 8083
    "Stirling PDF"    = 8084
    "Uptime Kuma"     = 3002
    "EmulatorJS Mgmt" = 3001
    "EmulatorJS Play" = 8085
    "RomM"            = 8082
    "NPM HTTP"        = 80
    "NPM HTTPS"       = 443
    "NPM Admin"       = 81
}

# Read any port overrides from .env or .env.example
if (Test-Path ".env") {
    $envContent = Get-Content ".env" -ErrorAction SilentlyContinue
    foreach ($line in $envContent) {
        if ($line -match '^\s*HOMARR_PORT\s*=\s*(\d+)') { $portsToCheck["Homarr"] = [int]$Matches[1] }
        if ($line -match '^\s*PORTAINER_PORT\s*=\s*(\d+)') { $portsToCheck["Portainer"] = [int]$Matches[1] }
        if ($line -match '^\s*JELLYFIN_PORT\s*=\s*(\d+)') { $portsToCheck["Jellyfin"] = [int]$Matches[1] }
        if ($line -match '^\s*IMMICH_PORT\s*=\s*(\d+)') { $portsToCheck["Immich"] = [int]$Matches[1] }
        if ($line -match '^\s*SYNCTHING_GUI_PORT\s*=\s*(\d+)') { $portsToCheck["Syncthing GUI"] = [int]$Matches[1] }
        if ($line -match '^\s*WG_PORT\s*=\s*(\d+)') { $portsToCheck["WireGuard"] = [int]$Matches[1] }
        if ($line -match '^\s*WG_UI_PORT\s*=\s*(\d+)') { $portsToCheck["WireGuard UI"] = [int]$Matches[1] }
        if ($line -match '^\s*CODE_SERVER_PORT\s*=\s*(\d+)') { $portsToCheck["Code-server"] = [int]$Matches[1] }
        if ($line -match '^\s*IT_TOOLS_PORT\s*=\s*(\d+)') { $portsToCheck["IT Tools"] = [int]$Matches[1] }
        if ($line -match '^\s*STIRLING_PDF_PORT\s*=\s*(\d+)') { $portsToCheck["Stirling PDF"] = [int]$Matches[1] }
        if ($line -match '^\s*UPTIME_KUMA_PORT\s*=\s*(\d+)') { $portsToCheck["Uptime Kuma"] = [int]$Matches[1] }
        if ($line -match '^\s*EMULATORJS_MANAGE_PORT\s*=\s*(\d+)') { $portsToCheck["EmulatorJS Mgmt"] = [int]$Matches[1] }
        if ($line -match '^\s*EMULATORJS_PLAY_PORT\s*=\s*(\d+)') { $portsToCheck["EmulatorJS Play"] = [int]$Matches[1] }
        if ($line -match '^\s*ROMM_PORT\s*=\s*(\d+)') { $portsToCheck["RomM"] = [int]$Matches[1] }
    }
}

$portConflicts = @()
foreach ($svc in $portsToCheck.GetEnumerator()) {
    $port = $svc.Value
    $listener = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    if ($listener) {
        $portConflicts += "  $($svc.Key) port $port is already in use (PID $($listener[0].OwningProcess))"
    }
}

# Also check UDP for WireGuard
$wgUdpPort = $portsToCheck["WireGuard"]
$udpListener = Get-NetUDPEndpoint -LocalPort $wgUdpPort -ErrorAction SilentlyContinue
if ($udpListener) {
    $portConflicts += "  WireGuard UDP port $wgUdpPort is already in use"
}

if ($portConflicts.Count -gt 0) {
    Write-Warn "Port conflicts detected:"
    $portConflicts | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    Write-Host "  Edit port numbers in .env to resolve conflicts." -ForegroundColor Gray
} else {
    Write-OK "All ports available"
}

# ── 6. Generate .env ──────────────────────────────────────────────────────
Write-Step "Environment file"

if (Test-Path ".env") {
    Write-Warn ".env already exists — keeping it. Delete .env and re-run to regenerate."
} else {
    $envText = Get-Content ".env.example" -Raw

    # Generate secure passwords and replace placeholders
    $immichDbPw     = New-Password
    $rommDbRootPw   = New-Password
    $rommDbPw       = New-Password
    $rommAuthSecret = New-HexSecret 32
    $codeServerPw   = New-Password
    $codeServerSudo = New-Password

    $envText = $envText `
        -replace 'IMMICH_DB_PASSWORD=changeme_immich_db',         "IMMICH_DB_PASSWORD=$immichDbPw" `
        -replace 'ROMM_DB_ROOT_PASSWORD=changeme_romm_root',     "ROMM_DB_ROOT_PASSWORD=$rommDbRootPw" `
        -replace 'ROMM_DB_PASSWORD=changeme_romm_db',             "ROMM_DB_PASSWORD=$rommDbPw" `
        -replace 'ROMM_AUTH_SECRET=changeme_romm_auth_secret',   "ROMM_AUTH_SECRET=$rommAuthSecret" `
        -replace 'CODE_SERVER_PASSWORD=changeme_code_server',     "CODE_SERVER_PASSWORD=$codeServerPw" `
        -replace 'CODE_SERVER_SUDO_PASSWORD=changeme_code_sudo',  "CODE_SERVER_SUDO_PASSWORD=$codeServerSudo"

    # Attempt to detect LAN IP for service URLs
    $lanIp = (Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias "Wi-Fi","Ethernet" -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -ne "127.0.0.1" } |
        Select-Object -First 1).IPAddress

    if ($lanIp) {
        $envText = $envText `
            -replace 'JELLYFIN_URL=http://localhost:8096',      "JELLYFIN_URL=http://${lanIp}:8096"
        Write-OK "Detected LAN IP: $lanIp (set in JELLYFIN_URL)"
    } else {
        Write-Warn "Could not detect LAN IP — edit JELLYFIN_URL in .env manually"
    }

    Set-Content -Path ".env" -Value $envText -NoNewline
    Write-OK "Generated .env with secure random passwords"
}

# ── 7. Create host-mount directories ──────────────────────────────────────
Write-Step "Creating data directories"

$dirs = @("media", "photos", "sync", "roms", "romm-library", "projects")
foreach ($d in $dirs) {
    if (-not (Test-Path $d)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Write-OK "Created $d/"
    } else {
        Write-OK "$d/ already exists"
    }
}

# ── 8. Optional volume reset ──────────────────────────────────────────────
if ($ResetVolumes) {
    Write-Step "Resetting volumes"
    Write-Warn "This will destroy ALL container data (databases, configs, uploads)."
    $confirm = Read-Host "  Type 'yes' to confirm"
    if ($confirm -eq 'yes') {
        docker compose down -v 2>&1 | Out-Null
        Write-OK "Volumes removed"
    } else {
        Write-Warn "Volume reset cancelled"
    }
}

if ($SkipStart) {
    Write-Step "Setup complete (-SkipStart)"
    Write-Host ""
    Write-Host "  To start the stack:" -ForegroundColor Gray
    Write-Host "    docker compose up -d" -ForegroundColor White
    Write-Host "    docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d  # with GPU" -ForegroundColor White
    Pop-Location; exit 0
}

# ── 9. Pull and start containers ──────────────────────────────────────────
Write-Step "Starting containers"

if ($GpuEnabled -or ($gpuAvailable -and -not $GpuEnabled)) {
    if ($gpuAvailable) {
        Write-Host "  Starting with GPU acceleration (Jellyfin NVENC)" -ForegroundColor Gray
        docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d 2>&1 | ForEach-Object { Write-Host "  $_" }
    } else {
        Write-Host "  Starting without GPU (CPU-only mode)" -ForegroundColor Gray
        docker compose up -d 2>&1 | ForEach-Object { Write-Host "  $_" }
    }
} else {
    Write-Host "  Starting without GPU (CPU-only mode)" -ForegroundColor Gray
    docker compose up -d 2>&1 | ForEach-Object { Write-Host "  $_" }
}

# ── 10. Wait for healthchecks ─────────────────────────────────────────────
Write-Step "Waiting for services to become healthy"

$services = @(
    "homarr", "portainer", "jellyfin",
    "immich-db", "immich-redis", "immich-server",
    "syncthing",
    "wireguard",
    "code-server", "it-tools", "stirling-pdf", "uptime-kuma",
    "npm",
    "emulatorjs",
    "romm-db", "romm"
)
$maxWait = 180  # seconds
$start = Get-Date

while ($true) {
    $elapsed = ((Get-Date) - $start).TotalSeconds
    if ($elapsed -gt $maxWait) {
        Write-Err "Timed out after ${maxWait}s. Some services may still be starting."
        Write-Host ""
        docker compose ps --format "table {{.Name}}\t{{.Status}}" 2>&1 | ForEach-Object { Write-Host "  $_" }
        Write-Host ""
        Write-Host "  Check logs: docker compose logs -f <service>" -ForegroundColor Yellow
        Pop-Location; exit 1
    }

    $allHealthy = $true
    $healthy = 0
    $total = $services.Count
    foreach ($svc in $services) {
        $health = (docker inspect --format '{{.State.Health.Status}}' $svc 2>$null)
        if ($health -eq "healthy") { $healthy++ } else { $allHealthy = $false }
    }

    if ($allHealthy) {
        Write-OK "All $total services healthy"
        break
    }

    $pct = [math]::Min(100, [int]($elapsed / $maxWait * 100))
    Write-Host "  [$pct%] $healthy/$total healthy (${([int]$elapsed)}s elapsed)..." -ForegroundColor Gray
    Start-Sleep -Seconds 10
}

# ── 11. Print summary ────────────────────────────────────────────────────
Write-Step "Lapstack is running!"

# Read ports from .env
$envLines = Get-Content ".env" -ErrorAction SilentlyContinue
function Get-EnvPort([string]$key, [int]$default) {
    $line = $envLines | Where-Object { $_ -match "^\s*$key\s*=" }
    if ($line -and $line -match '=\s*(\d+)') { return [int]$Matches[1] }
    return $default
}

$host_ip = "localhost"
$jellyfinLine = $envLines | Where-Object { $_ -match '^\s*JELLYFIN_URL\s*=' }
if ($jellyfinLine -and $jellyfinLine -match '//([^:]+):') {
    $detected = $Matches[1]
    if ($detected -ne "localhost") { $host_ip = $detected }
}

Write-Host ""
Write-Host "  Service URLs:" -ForegroundColor White
Write-Host "  ─────────────────────────────────────────────" -ForegroundColor Gray
Write-Host "  Homarr (Dashboard)    http://${host_ip}:$(Get-EnvPort 'HOMARR_PORT' 7575)" -ForegroundColor Green
Write-Host "  Portainer (Docker)    http://${host_ip}:$(Get-EnvPort 'PORTAINER_PORT' 9000)" -ForegroundColor Green
Write-Host "  Jellyfin (Media)      http://${host_ip}:$(Get-EnvPort 'JELLYFIN_PORT' 8096)" -ForegroundColor Green
Write-Host "  Immich (Photos)       http://${host_ip}:$(Get-EnvPort 'IMMICH_PORT' 2283)" -ForegroundColor Green
Write-Host "  Syncthing             http://${host_ip}:$(Get-EnvPort 'SYNCTHING_GUI_PORT' 8384)" -ForegroundColor Green
Write-Host "  WireGuard Admin       http://${host_ip}:$(Get-EnvPort 'WG_UI_PORT' 51821)" -ForegroundColor Green
Write-Host "  Code-server (VS Code) http://${host_ip}:$(Get-EnvPort 'CODE_SERVER_PORT' 8443)" -ForegroundColor Green
Write-Host "  IT Tools              http://${host_ip}:$(Get-EnvPort 'IT_TOOLS_PORT' 8083)" -ForegroundColor Green
Write-Host "  Stirling PDF          http://${host_ip}:$(Get-EnvPort 'STIRLING_PDF_PORT' 8084)" -ForegroundColor Green
Write-Host "  Uptime Kuma           http://${host_ip}:$(Get-EnvPort 'UPTIME_KUMA_PORT' 3002)" -ForegroundColor Green
Write-Host "  EmulatorJS (Manage)   http://${host_ip}:$(Get-EnvPort 'EMULATORJS_MANAGE_PORT' 3001)" -ForegroundColor Green
Write-Host "  EmulatorJS (Play)     http://${host_ip}:$(Get-EnvPort 'EMULATORJS_PLAY_PORT' 8085)" -ForegroundColor Green
Write-Host "  RomM (ROM Library)    http://${host_ip}:$(Get-EnvPort 'ROMM_PORT' 8082)" -ForegroundColor Green
Write-Host ""
Write-Host "  Next steps:" -ForegroundColor White
Write-Host "  1. Open Homarr and add service tiles" -ForegroundColor Gray
Write-Host "  2. Run Jellyfin setup wizard and enable NVENC transcoding" -ForegroundColor Gray
Write-Host "  3. Create Immich admin account and install mobile app" -ForegroundColor Gray
Write-Host "  4. Connect Syncthing to your desktop" -ForegroundColor Gray
Write-Host "  5. Add your desktop Docker endpoint in Portainer" -ForegroundColor Gray
Write-Host "  6. Open code-server and install your extensions" -ForegroundColor Gray
Write-Host "  7. Configure WireGuard (set WG_HOST, forward port 51820/udp)" -ForegroundColor Gray
Write-Host "  8. Add monitors in Uptime Kuma for all services" -ForegroundColor Gray
Write-Host "  9. Drop ROMs into ./roms/ and scan in EmulatorJS" -ForegroundColor Gray
Write-Host ""

Pop-Location
