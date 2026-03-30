<#
.SYNOPSIS
  Configures Nginx Proxy Manager with a wildcard DuckDNS certificate
  and proxy hosts for all Lapstack services.

.DESCRIPTION
  This script:
    1. Installs the certbot-dns-duckdns plugin in the NPM container
    2. Logs in to the NPM API
    3. Creates a wildcard SSL cert for *.lapstack.duckdns.org (DNS-01 challenge)
    4. Creates HTTPS proxy hosts for every service in config/services.json

  Run AFTER:
    - docker compose up -d
    - NPM is healthy and accessible at http://192.168.88.13:81
    - You've completed NPM first-boot setup (changed default admin password)

  Usage:
    .\scripts\setup-npm.ps1 -NpmEmail "admin@example.com" -NpmPassword "your_npm_password"

.NOTES
  Requires: PowerShell 5.1+, Docker, NPM running.
  The DuckDNS token is read from .env (DUCKDNS_TOKEN).
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$NpmEmail,

    [Parameter(Mandatory = $true)]
    [string]$NpmPassword,

    [string]$LetsEncryptEmail,
    [string]$NpmUrl,
    [switch]$SkipCert,
    [switch]$Force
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

Write-Host ""
Write-Host "  Nginx Proxy Manager + DuckDNS Setup" -ForegroundColor Cyan
Write-Host "  Wildcard HTTPS for *.lapstack.duckdns.org" -ForegroundColor Gray
Write-Host ""

# ── 1. Load configuration ────────────────────────────────────────────────
Write-Step "Loading configuration"

$servicesFile = Join-Path $root "config\services.json"
if (-not (Test-Path $servicesFile)) {
    Write-Err "config\services.json not found. Run from the lapstack repo root."
    Pop-Location; exit 1
}
$config = Get-Content $servicesFile -Raw | ConvertFrom-Json
Write-OK "Loaded services.json ($($config.local.Count) local services)"

# Load .env
$envFile = Join-Path $root ".env"
$envVars = @{}
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $envVars[$Matches[1]] = $Matches[2].Trim().Trim("'`"")
        }
    }
}

$duckdnsToken = $envVars["DUCKDNS_TOKEN"]
$duckdnsDomain = if ($envVars["DUCKDNS_DOMAIN"]) { $envVars["DUCKDNS_DOMAIN"] } else { "lapstack" }
$baseDomain = "$duckdnsDomain.duckdns.org"

if (-not $duckdnsToken -or $duckdnsToken -eq "changeme_paste_your_duckdns_token") {
    Write-Err "DUCKDNS_TOKEN not set in .env"
    Write-Host "  Add your DuckDNS token to .env:" -ForegroundColor Yellow
    Write-Host "  DUCKDNS_TOKEN=your-token-here" -ForegroundColor Yellow
    Pop-Location; exit 1
}
Write-OK "DuckDNS token loaded (domain: $baseDomain)"

if (-not $LetsEncryptEmail) { $LetsEncryptEmail = $NpmEmail }

$lanIp = $config.lan_ip
if (-not $NpmUrl) {
    $npmPort = if ($envVars["NPM_ADMIN_PORT"]) { $envVars["NPM_ADMIN_PORT"] } else { "81" }
    $NpmUrl = "http://${lanIp}:${npmPort}"
}

Write-OK "NPM URL: $NpmUrl"

# ── 2. Verify NPM is running ─────────────────────────────────────────────
Write-Step "Checking NPM container"

$npmHealth = docker inspect --format '{{.State.Health.Status}}' npm 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Err "NPM container not found. Run: docker compose up -d"
    Pop-Location; exit 1
}
if ($npmHealth -ne "healthy") {
    Write-Warn "NPM container status: $npmHealth (expected: healthy)"
    Write-Host "  Waiting up to 60s for NPM to become healthy..." -ForegroundColor Gray
    $waitStart = Get-Date
    while (((Get-Date) - $waitStart).TotalSeconds -lt 60) {
        Start-Sleep -Seconds 5
        $npmHealth = docker inspect --format '{{.State.Health.Status}}' npm 2>$null
        if ($npmHealth -eq "healthy") { break }
    }
    if ($npmHealth -ne "healthy") {
        Write-Err "NPM did not become healthy. Check: docker compose logs npm"
        Pop-Location; exit 1
    }
}
Write-OK "NPM container is healthy"

# ── 3. Install certbot-dns-duckdns plugin ────────────────────────────────
Write-Step "Installing certbot-dns-duckdns plugin"

Write-Host "  Running pip install inside NPM container..." -ForegroundColor Gray
$prevEA = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$pipResult = docker exec npm pip3 install certbot-dns-duckdns 2>&1
$pipExit = $LASTEXITCODE
if ($pipExit -ne 0) {
    $pipResult = docker exec npm pip install certbot-dns-duckdns 2>&1
    $pipExit = $LASTEXITCODE
}
$ErrorActionPreference = $prevEA

if ($pipExit -ne 0) {
    # Check if already installed
    $ErrorActionPreference = "Continue"
    $checkResult = docker exec npm pip3 show certbot-dns-duckdns 2>&1
    $ErrorActionPreference = $prevEA
    if ($LASTEXITCODE -ne 0) {
        Write-Err "certbot-dns-duckdns not installed and pip failed"
        Write-Host "  Try manually: docker exec npm pip3 install certbot-dns-duckdns" -ForegroundColor Yellow
        Pop-Location; exit 1
    }
    Write-OK "certbot-dns-duckdns plugin already installed"
} else {
    Write-OK "certbot-dns-duckdns plugin installed"
}

# ── 4. Login to NPM API ──────────────────────────────────────────────────
Write-Step "Logging in to NPM API"

$loginBody = @{
    identity = $NpmEmail
    secret   = $NpmPassword
} | ConvertTo-Json

try {
    $loginResp = Invoke-RestMethod -Uri "$NpmUrl/api/tokens" -Method POST `
        -Body $loginBody -ContentType "application/json"
    $npmToken = $loginResp.token
    Write-OK "Authenticated as $NpmEmail"
}
catch {
    $status = $_.Exception.Response.StatusCode.value__
    Write-Err "Login failed (HTTP $status)"
    if ($status -eq 401) {
        Write-Host "  Invalid credentials. If this is first boot, use:" -ForegroundColor Yellow
        Write-Host "    -NpmEmail 'admin@example.com' -NpmPassword 'changeit'" -ForegroundColor White
        Write-Host "  Then change the password in the NPM UI." -ForegroundColor Yellow
    }
    else {
        Write-Host "  Cannot reach NPM API at $NpmUrl" -ForegroundColor Yellow
        Write-Host "  Make sure NPM is running and accessible." -ForegroundColor Yellow
    }
    Pop-Location; exit 1
}

$npmHeaders = @{
    "Authorization" = "Bearer $npmToken"
    "Content-Type"  = "application/json"
}

# ── 5. Check for existing certificate ────────────────────────────────────
Write-Step "Checking for existing certificates"

$existingCerts = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/certificates" -Method GET -Headers $npmHeaders
$wildcardCert = $existingCerts | Where-Object {
    $_.domain_names -contains "*.$baseDomain" -or $_.domain_names -contains $baseDomain
}

$certId = $null

if ($wildcardCert -and -not $Force) {
    $certId = $wildcardCert.id
    Write-OK "Wildcard certificate already exists (ID: $certId)"
    Write-Host "  Use -Force to re-create it." -ForegroundColor Gray
}

# ── 6. Create wildcard SSL certificate ───────────────────────────────────
if (-not $certId -and -not $SkipCert) {
    Write-Step "Creating wildcard SSL certificate"

    Write-Host "  Domains: *.$baseDomain, $baseDomain" -ForegroundColor Gray
    Write-Host "  Provider: Let's Encrypt (DNS-01 via DuckDNS)" -ForegroundColor Gray
    Write-Host "  This may take 1-3 minutes..." -ForegroundColor Gray

    $certBody = @{
        domain_names = @("*.$baseDomain", $baseDomain)
        meta         = @{
            letsencrypt_agree      = $true
            letsencrypt_email      = $LetsEncryptEmail
            dns_challenge          = $true
            dns_provider           = "dns-duckdns"
            dns_provider_credentials = "dns_duckdns_token=$duckdnsToken"
            propagation_seconds    = 120
        }
        provider     = "letsencrypt"
    } | ConvertTo-Json -Depth 5

    try {
        $certResp = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/certificates" -Method POST `
            -Headers $npmHeaders -Body $certBody -ContentType "application/json" `
            -TimeoutSec 300
        $certId = $certResp.id
        Write-OK "Certificate created (ID: $certId)"
    }
    catch {
        $errDetail = $_.ErrorDetails.Message
        $status = $_.Exception.Response.StatusCode.value__
        Write-Err "Certificate creation failed (HTTP $status)"

        if ($errDetail) {
            try {
                $errObj = $errDetail | ConvertFrom-Json
                if ($errObj.error) { Write-Host "  $($errObj.error.message)" -ForegroundColor Yellow }
            }
            catch { Write-Host "  $errDetail" -ForegroundColor Yellow }
        }

        Write-Host ""
        Write-Host "  Troubleshooting:" -ForegroundColor White
        Write-Host "  1. Verify DuckDNS token: curl 'https://www.duckdns.org/update?domains=$duckdnsDomain&token=$duckdnsToken&txt=test'" -ForegroundColor Gray
        Write-Host "  2. Check NPM logs: docker compose logs npm --tail 50" -ForegroundColor Gray
        Write-Host "  3. Verify plugin: docker exec npm pip3 show certbot-dns-duckdns" -ForegroundColor Gray
        Write-Host "  4. Try creating the cert manually in NPM UI (SSL Certificates > Add > DNS Challenge)" -ForegroundColor Gray
        Write-Host ""
        Write-Host "  After fixing, re-run this script or use -SkipCert if cert exists." -ForegroundColor Gray
        Pop-Location; exit 1
    }
}

if (-not $certId) {
    if ($SkipCert) {
        Write-Warn "-SkipCert specified. Looking for existing cert..."
        $existingCerts = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/certificates" -Method GET -Headers $npmHeaders
        $wildcardCert = $existingCerts | Where-Object {
            $_.domain_names -contains "*.$baseDomain"
        }
        if ($wildcardCert) {
            $certId = $wildcardCert.id
            Write-OK "Found existing cert (ID: $certId)"
        }
        else {
            Write-Err "No wildcard certificate found for *.$baseDomain"
            Pop-Location; exit 1
        }
    }
    else {
        Write-Err "No certificate ID available. Cannot create proxy hosts."
        Pop-Location; exit 1
    }
}

# ── 7. Check existing proxy hosts ────────────────────────────────────────
Write-Step "Checking existing proxy hosts"

$existingHosts = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts" -Method GET -Headers $npmHeaders
$existingDomains = @()
foreach ($h in $existingHosts) {
    $existingDomains += $h.domain_names
}

if ($existingDomains.Count -gt 0 -and -not $Force) {
    Write-Warn "$($existingHosts.Count) proxy hosts already exist"
    Write-Host "  Use -Force to recreate them." -ForegroundColor Gray
}

# ── 8. Create proxy hosts for all services ───────────────────────────────
Write-Step "Creating proxy hosts"

$createdCount = 0
$skippedCount = 0

foreach ($svc in $config.local) {
    $fqdn = "$($svc.subdomain).$baseDomain"

    # Skip if already exists (unless -Force)
    if ($existingDomains -contains $fqdn -and -not $Force) {
        Write-Host "  SKIP  $fqdn (already exists)" -ForegroundColor Gray
        $skippedCount++
        continue
    }

    # Delete existing if -Force
    if ($existingDomains -contains $fqdn -and $Force) {
        $existingHost = $existingHosts | Where-Object { $_.domain_names -contains $fqdn }
        if ($existingHost) {
            try {
                Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts/$($existingHost.id)" -Method DELETE -Headers $npmHeaders | Out-Null
                Write-Host "  DEL   $fqdn (recreating)" -ForegroundColor Yellow
            }
            catch {
                Write-Warn "Could not delete existing host for $fqdn"
            }
        }
    }

    $proxyBody = @{
        domain_names            = @($fqdn)
        forward_scheme          = "http"
        forward_host            = $svc.container_name
        forward_port            = [int]$svc.container_port
        certificate_id          = [int]$certId
        ssl_forced              = $true
        allow_websocket_upgrade = [bool]$svc.websocket
        block_exploits          = $true
        access_list_id          = 0
        meta                    = @{
            letsencrypt_agree = $false
            dns_challenge     = $false
        }
        advanced_config         = ""
        locations               = @()
        hsts_enabled            = $false
        hsts_subdomains         = $false
        http2_support           = $true
    } | ConvertTo-Json -Depth 5

    try {
        $hostResp = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts" -Method POST `
            -Headers $npmHeaders -Body $proxyBody -ContentType "application/json"
        Write-OK "$($svc.name) -> https://$fqdn -> $($svc.container_name):$($svc.container_port)"
        $createdCount++
    }
    catch {
        $errDetail = $_.ErrorDetails.Message
        Write-Err "Failed to create proxy host for $fqdn"
        if ($errDetail) { Write-Host "    $errDetail" -ForegroundColor Yellow }
    }

    # Handle EmulatorJS management port
    if ($svc.manage_subdomain) {
        $mgmtFqdn = "$($svc.manage_subdomain).$baseDomain"

        if ($existingDomains -contains $mgmtFqdn -and -not $Force) {
            Write-Host "  SKIP  $mgmtFqdn (already exists)" -ForegroundColor Gray
            $skippedCount++
            continue
        }

        if ($existingDomains -contains $mgmtFqdn -and $Force) {
            $existingMgmt = $existingHosts | Where-Object { $_.domain_names -contains $mgmtFqdn }
            if ($existingMgmt) {
                try {
                    Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts/$($existingMgmt.id)" -Method DELETE -Headers $npmHeaders | Out-Null
                }
                catch {}
            }
        }

        $mgmtBody = @{
            domain_names            = @($mgmtFqdn)
            forward_scheme          = "http"
            forward_host            = $svc.container_name
            forward_port            = [int]$svc.manage_container_port
            certificate_id          = [int]$certId
            ssl_forced              = $true
            allow_websocket_upgrade = $true
            block_exploits          = $true
            access_list_id          = 0
            meta                    = @{
                letsencrypt_agree = $false
                dns_challenge     = $false
            }
            advanced_config         = ""
            locations               = @()
            hsts_enabled            = $false
            hsts_subdomains         = $false
            http2_support           = $true
        } | ConvertTo-Json -Depth 5

        try {
            $mgmtResp = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts" -Method POST `
                -Headers $npmHeaders -Body $mgmtBody -ContentType "application/json"
            Write-OK "EmulatorJS (Manage) -> https://$mgmtFqdn -> $($svc.container_name):$($svc.manage_container_port)"
            $createdCount++
        }
        catch {
            $errDetail = $_.ErrorDetails.Message
            Write-Err "Failed to create proxy host for $mgmtFqdn"
            if ($errDetail) { Write-Host "    $errDetail" -ForegroundColor Yellow }
        }
    }
}

# ── 9. Summary ───────────────────────────────────────────────────────────
Write-Step "Setup complete!"

Write-Host ""
Write-Host "  Certificate: *.$baseDomain (ID: $certId)" -ForegroundColor Green
Write-Host "  Proxy hosts created: $createdCount" -ForegroundColor Green
if ($skippedCount -gt 0) {
    Write-Host "  Proxy hosts skipped: $skippedCount (already existed)" -ForegroundColor Gray
}
Write-Host ""
Write-Host "  Your HTTPS service URLs:" -ForegroundColor White
Write-Host "  ---------------------------------------------" -ForegroundColor Gray

foreach ($svc in $config.local) {
    $fqdn = "$($svc.subdomain).$baseDomain"
    $pad = ($svc.name).PadRight(20)
    Write-Host "  $pad https://$fqdn" -ForegroundColor Green
}

Write-Host ""
Write-Host "  NPM Admin:         $NpmUrl" -ForegroundColor Green
Write-Host ""
Write-Host "  DNS resolution note:" -ForegroundColor White
Write-Host "  All *.lapstack.duckdns.org subdomains resolve to $lanIp" -ForegroundColor Gray
Write-Host "  This works because:" -ForegroundColor Gray
Write-Host "    1. DuckDNS points lapstack.duckdns.org -> $lanIp" -ForegroundColor Gray
Write-Host "    2. NPM on $($lanIp):443 terminates TLS and routes by hostname" -ForegroundColor Gray
Write-Host "    3. The wildcard cert covers all *.lapstack.duckdns.org" -ForegroundColor Gray
Write-Host ""
Write-Host "  Important: For subdomains to work, you need DNS resolution." -ForegroundColor Yellow
Write-Host "  Option A: Use your router's DNS to point *.lapstack.duckdns.org -> $lanIp" -ForegroundColor Gray
Write-Host "  Option B: Add entries to your hosts file (C:\Windows\System32\drivers\etc\hosts):" -ForegroundColor Gray
Write-Host ""

foreach ($svc in $config.local) {
    Write-Host "    $lanIp $($svc.subdomain).$baseDomain" -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "  Option C: Use the generate-hosts.ps1 script (coming soon)" -ForegroundColor Gray
Write-Host ""
Write-Host "  To update Homarr dashboard with HTTPS URLs:" -ForegroundColor White
Write-Host "    .\scripts\setup-homarr.ps1 -ApiKey YOUR_API_KEY -UseHttps" -ForegroundColor White
Write-Host ""

Pop-Location
