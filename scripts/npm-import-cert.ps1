<#
.SYNOPSIS
  Imports the existing wildcard cert from the NPM container into NPM's cert database,
  then creates all HTTPS proxy hosts.
#>

param(
    [string]$NpmEmail    = "admin@lapstack.local",
    [string]$NpmPassword = "Lapstack2026!",
    [string]$NpmUrl      = "http://192.168.88.13:81",
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$config = Get-Content "$root\config\services.json" -Raw | ConvertFrom-Json
$baseDomain = $config.domain

function Write-Step { param([string]$msg) Write-Host "`n=== $msg ===" -ForegroundColor Cyan }
function Write-OK   { param([string]$msg) Write-Host "  OK    $msg" -ForegroundColor Green }
function Write-Warn { param([string]$msg) Write-Host "  WARN  $msg" -ForegroundColor Yellow }
function Write-Err  { param([string]$msg) Write-Host "  ERROR $msg" -ForegroundColor Red }

# ── 1. Login ──────────────────────────────────────────────────────────────
Write-Step "Logging in to NPM"
$loginResp = Invoke-RestMethod -Uri "$NpmUrl/api/tokens" -Method POST `
    -Body (@{ identity = $NpmEmail; secret = $NpmPassword } | ConvertTo-Json) `
    -ContentType "application/json"
$token = $loginResp.token
$h = @{ Authorization = "Bearer $token"; "Content-Type" = "application/json" }
Write-OK "Authenticated"

# ── 2. Check for existing cert ────────────────────────────────────────────
Write-Step "Checking existing certificates"
$certs = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/certificates" -Method GET -Headers $h
$existing = $certs | Where-Object { $_.domain_names -contains "*.$baseDomain" }
if ($existing -and -not $Force) {
    Write-OK "Cert already registered in NPM (ID: $($existing.id)). Use -Force to re-import."
    $certId = $existing.id
} else {

    # ── 3. Read cert files from container ─────────────────────────────────────
    Write-Step "Reading cert files from NPM container"
    $certPath = "/etc/letsencrypt/live/$baseDomain"

    $ErrorActionPreference = "Continue"
    $fullchain = docker exec npm sh -c "cat $certPath/fullchain.pem" 2>&1
    $privkey   = docker exec npm sh -c "cat $certPath/privkey.pem"   2>&1
    $ErrorActionPreference = "Stop"

    if (-not $fullchain -or $fullchain -match "No such file") {
        Write-Err "Cert not found at $certPath in NPM container"
        Write-Host "  Run certbot first:" -ForegroundColor Yellow
        Write-Host "    docker exec npm certbot certonly --dns-duckdns ..." -ForegroundColor Gray
        exit 1
    }
    Write-OK "Read fullchain.pem and privkey.pem"

    # Save to temp files with LF (not CRLF) line endings - required by openssl
    $certFile = [System.IO.Path]::GetTempFileName() + ".pem"
    $keyFile  = [System.IO.Path]::GetTempFileName() + ".pem"
    [System.IO.File]::WriteAllText($certFile, ($fullchain -join "`n") + "`n", [System.Text.Encoding]::ASCII)
    [System.IO.File]::WriteAllText($keyFile,  ($privkey   -join "`n") + "`n", [System.Text.Encoding]::ASCII)

    # ── 4. Create custom cert entry in NPM ────────────────────────────────────
    Write-Step "Creating custom certificate entry in NPM"
    $createBody = @{
        provider     = "other"
        nice_name    = "Wildcard *.$baseDomain"
        domain_names = @("*.$baseDomain", $baseDomain)
    } | ConvertTo-Json
    $certEntry = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/certificates" -Method POST `
        -Headers $h -Body $createBody
    $certId = $certEntry.id
    Write-OK "Cert entry created (ID: $certId)"

    # ── 5. Upload cert files via curl multipart ────────────────────────────────
    Write-Step "Uploading cert and key files"
    $authHeader = "Bearer $token"
    $uploadResult = curl.exe -s -X POST "$NpmUrl/api/nginx/certificates/$certId/upload" `
        -H "Authorization: $authHeader" `
        -F "certificate=@$certFile;type=application/x-pem-file" `
        -F "certificate_key=@$keyFile;type=application/x-pem-file"
    Write-Host "  Upload response: $uploadResult" -ForegroundColor Gray

    # Cleanup temp files
    Remove-Item $certFile, $keyFile -ErrorAction SilentlyContinue

    # Verify cert is now valid in NPM
    Start-Sleep -Seconds 2
    $certs2 = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/certificates" -Method GET -Headers $h
    $uploadedCert = $certs2 | Where-Object { $_.id -eq $certId }
    if ($uploadedCert) {
        Write-OK "Certificate imported successfully (ID: $certId)"
    } else {
        Write-Warn "Could not verify cert upload. Check NPM UI."
    }
}

# ── 6. Create proxy hosts ─────────────────────────────────────────────────
Write-Step "Creating proxy hosts"

$existing = Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts" -Method GET -Headers $h
$existingDomains = $existing | ForEach-Object { $_.domain_names } | Select-Object -Unique

$created = 0
foreach ($svc in $config.local) {
    $fqdn = "$($svc.subdomain).$baseDomain"
    if ($existingDomains -contains $fqdn -and -not $Force) {
        Write-Host "  SKIP  $fqdn" -ForegroundColor Gray
        continue
    }
    $body = @{
        domain_names            = @($fqdn)
        forward_scheme          = "http"
        forward_host            = $svc.container_name
        forward_port            = [int]$svc.container_port
        certificate_id          = [int]$certId
        ssl_forced              = $true
        allow_websocket_upgrade = [bool]$svc.websocket
        block_exploits          = $true
        access_list_id          = 0
        meta                    = @{ letsencrypt_agree = $false; dns_challenge = $false }
        advanced_config         = ""
        locations               = @()
        hsts_enabled            = $false
        hsts_subdomains         = $false
        http2_support           = $true
    } | ConvertTo-Json -Depth 5
    try {
        Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts" -Method POST -Headers $h -Body $body | Out-Null
        Write-OK "$($svc.name) -> https://$fqdn"
        $created++
    } catch {
        $detail = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        Write-Warn "Failed $fqdn : $detail"
    }

    # EmulatorJS management port
    if (($svc.PSObject.Properties.Name -contains 'manage_subdomain') -and $svc.manage_subdomain) {
        $mgmtFqdn = "$($svc.manage_subdomain).$baseDomain"
        if ($existingDomains -contains $mgmtFqdn -and -not $Force) {
            Write-Host "  SKIP  $mgmtFqdn" -ForegroundColor Gray
            continue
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
            meta                    = @{ letsencrypt_agree = $false; dns_challenge = $false }
            advanced_config         = ""
            locations               = @()
            hsts_enabled            = $false
            hsts_subdomains         = $false
            http2_support           = $true
        } | ConvertTo-Json -Depth 5
        try {
            Invoke-RestMethod -Uri "$NpmUrl/api/nginx/proxy-hosts" -Method POST -Headers $h -Body $mgmtBody | Out-Null
            Write-OK "EmulatorJS (Manage) -> https://$mgmtFqdn"
            $created++
        } catch {
            $detail = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            Write-Warn "Failed $mgmtFqdn : $detail"
        }
    }
}

Write-Host ""
Write-Host "  Done. Created $created proxy hosts using cert ID $certId." -ForegroundColor Green
Write-Host "  Test: https://romm.$baseDomain" -ForegroundColor Cyan
Write-Host ""
