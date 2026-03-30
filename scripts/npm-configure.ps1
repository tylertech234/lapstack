# Quick NPM configuration - login, create cert, create proxy hosts
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

# Load config
$config = Get-Content "$root\config\services.json" -Raw | ConvertFrom-Json
$envVars = @{}
Get-Content "$root\.env" | ForEach-Object {
    if ($_ -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $envVars[$Matches[1]] = $Matches[2].Trim().Trim("'`"")
    }
}

$npmUrl = "http://192.168.88.13:81"
$duckdnsToken = $envVars["DUCKDNS_TOKEN"]
$baseDomain = "lapstack.duckdns.org"

Write-Host "=== NPM Login ===" -ForegroundColor Cyan
$loginBody = @{ identity = "admin@example.com"; secret = "changeme" } | ConvertTo-Json
try {
    $login = Invoke-RestMethod -Uri "$npmUrl/api/tokens" -Method POST -Body $loginBody -ContentType "application/json"
    $token = $login.token
    Write-Host "  OK - Logged in" -ForegroundColor Green
} catch {
    Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "  Response: $($_.ErrorDetails.Message)" -ForegroundColor Yellow
    exit 1
}

$headers = @{ Authorization = "Bearer $token"; "Content-Type" = "application/json" }

# Change default password to something secure
Write-Host "`n=== Updating admin account ===" -ForegroundColor Cyan
$newPassword = "Lapstack2026!"
$updateBody = @{
    name = "Administrator"
    nickname = "admin"
    email = "admin@lapstack.local"
    roles = @("admin")
    is_disabled = $false
} | ConvertTo-Json
try {
    # Get current user info
    $me = Invoke-RestMethod -Uri "$npmUrl/api/users/1" -Method GET -Headers $headers
    # Update user details
    Invoke-RestMethod -Uri "$npmUrl/api/users/1" -Method PUT -Headers $headers -Body $updateBody | Out-Null
    # Change password
    $pwBody = @{ type = "password"; current = "changeme"; secret = $newPassword } | ConvertTo-Json
    Invoke-RestMethod -Uri "$npmUrl/api/users/1/auth" -Method PUT -Headers $headers -Body $pwBody | Out-Null
    Write-Host "  OK - Password changed to: $newPassword" -ForegroundColor Green
    Write-Host "  OK - Email changed to: admin@lapstack.local" -ForegroundColor Green
} catch {
    Write-Host "  WARN: Could not update admin: $($_.ErrorDetails.Message)" -ForegroundColor Yellow
}

# Re-login with new credentials
$loginBody2 = @{ identity = "admin@lapstack.local"; secret = $newPassword } | ConvertTo-Json
try {
    $login2 = Invoke-RestMethod -Uri "$npmUrl/api/tokens" -Method POST -Body $loginBody2 -ContentType "application/json"
    $token = $login2.token
    $headers = @{ Authorization = "Bearer $token"; "Content-Type" = "application/json" }
    Write-Host "  OK - Re-authenticated with new creds" -ForegroundColor Green
} catch {
    Write-Host "  WARN: Re-login failed, continuing with original token" -ForegroundColor Yellow
}

# Create wildcard certificate
Write-Host "`n=== Creating Wildcard SSL Certificate ===" -ForegroundColor Cyan
Write-Host "  Domains: *.$baseDomain, $baseDomain" -ForegroundColor Gray
Write-Host "  This may take 1-3 minutes..." -ForegroundColor Gray

$certBody = @{
    domain_names = @("*.$baseDomain", $baseDomain)
    meta = @{
        letsencrypt_agree = $true
        letsencrypt_email = "admin@lapstack.local"
        dns_challenge = $true
        dns_provider = "dns-duckdns"
        dns_provider_credentials = "dns_duckdns_token=$duckdnsToken"
        propagation_seconds = 120
    }
    provider = "letsencrypt"
} | ConvertTo-Json -Depth 5

try {
    $cert = Invoke-RestMethod -Uri "$npmUrl/api/nginx/certificates" -Method POST -Headers $headers -Body $certBody -ContentType "application/json" -TimeoutSec 300
    $certId = $cert.id
    Write-Host "  OK - Certificate created (ID: $certId)" -ForegroundColor Green
} catch {
    Write-Host "  FAILED: $($_.ErrorDetails.Message)" -ForegroundColor Red
    Write-Host "`n  Checking existing certs..." -ForegroundColor Yellow
    $certs = Invoke-RestMethod -Uri "$npmUrl/api/nginx/certificates" -Method GET -Headers $headers
    $existing = $certs | Where-Object { $_.domain_names -contains "*.$baseDomain" }
    if ($existing) {
        $certId = $existing.id
        Write-Host "  OK - Using existing cert (ID: $certId)" -ForegroundColor Green
    } else {
        Write-Host "  ERROR - No certificate available. Check NPM logs: docker logs npm" -ForegroundColor Red
        exit 1
    }
}

# Create proxy hosts
Write-Host "`n=== Creating Proxy Hosts ===" -ForegroundColor Cyan

$existingHosts = Invoke-RestMethod -Uri "$npmUrl/api/nginx/proxy-hosts" -Method GET -Headers $headers
$existingDomains = @()
foreach ($h in $existingHosts) { $existingDomains += $h.domain_names }

$created = 0
foreach ($svc in $config.local) {
    $fqdn = "$($svc.subdomain).$baseDomain"

    if ($existingDomains -contains $fqdn) {
        Write-Host "  SKIP  $fqdn (exists)" -ForegroundColor Gray
        continue
    }

    $body = @{
        domain_names = @($fqdn)
        forward_scheme = "http"
        forward_host = $svc.container_name
        forward_port = [int]$svc.container_port
        certificate_id = [int]$certId
        ssl_forced = $true
        allow_websocket_upgrade = [bool]$svc.websocket
        block_exploits = $true
        access_list_id = 0
        meta = @{ letsencrypt_agree = $false; dns_challenge = $false }
        advanced_config = ""
        locations = @()
        hsts_enabled = $false
        hsts_subdomains = $false
        http2_support = $true
    } | ConvertTo-Json -Depth 5

    try {
        Invoke-RestMethod -Uri "$npmUrl/api/nginx/proxy-hosts" -Method POST -Headers $headers -Body $body -ContentType "application/json" | Out-Null
        Write-Host "  OK    https://$fqdn -> $($svc.container_name):$($svc.container_port)" -ForegroundColor Green
        $created++
    } catch {
        Write-Host "  FAIL  $fqdn : $($_.ErrorDetails.Message)" -ForegroundColor Red
    }

    # EmulatorJS management
    if ($svc.manage_subdomain) {
        $mgmtFqdn = "$($svc.manage_subdomain).$baseDomain"
        if ($existingDomains -contains $mgmtFqdn) {
            Write-Host "  SKIP  $mgmtFqdn (exists)" -ForegroundColor Gray
            continue
        }
        $mgmtBody = @{
            domain_names = @($mgmtFqdn)
            forward_scheme = "http"
            forward_host = $svc.container_name
            forward_port = [int]$svc.manage_container_port
            certificate_id = [int]$certId
            ssl_forced = $true
            allow_websocket_upgrade = $true
            block_exploits = $true
            access_list_id = 0
            meta = @{ letsencrypt_agree = $false; dns_challenge = $false }
            advanced_config = ""
            locations = @()
            hsts_enabled = $false
            hsts_subdomains = $false
            http2_support = $true
        } | ConvertTo-Json -Depth 5
        try {
            Invoke-RestMethod -Uri "$npmUrl/api/nginx/proxy-hosts" -Method POST -Headers $headers -Body $mgmtBody -ContentType "application/json" | Out-Null
            Write-Host "  OK    https://$mgmtFqdn -> $($svc.container_name):$($svc.manage_container_port)" -ForegroundColor Green
            $created++
        } catch {
            Write-Host "  FAIL  $mgmtFqdn : $($_.ErrorDetails.Message)" -ForegroundColor Red
        }
    }
}

Write-Host "`n=== Done ===" -ForegroundColor Cyan
Write-Host "  Created $created proxy hosts" -ForegroundColor Green
Write-Host "  NPM Admin: http://192.168.88.13:81" -ForegroundColor Green
Write-Host "  Login: admin@lapstack.local / $newPassword" -ForegroundColor Green
Write-Host ""
foreach ($svc in $config.local) {
    Write-Host "  https://$($svc.subdomain).$baseDomain" -ForegroundColor White
}
Write-Host ""
