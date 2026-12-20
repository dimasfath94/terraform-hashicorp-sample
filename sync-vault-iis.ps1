$ErrorActionPreference = "Stop"

# --- Konfigurasi Target IIS Application Pool ---
$AppPoolName   = "DefaultAppPool"
$AdUser        = "DOMAIN\svc-database"
$VaultCredPath = "ldap/static-cred/app-ldap-role"
$StateFile     = "C:\ProgramData\VaultSync\iis_$AppPoolName.state"
$AppCmdPath    = "$env:SystemRoot\System32\inetsrv\appcmd.exe"
$SkipTlsVerify = $true                   # Set $false di produksi dengan CA valid

if (-not (Test-Path $AppCmdPath)) {
    throw "appcmd.exe tidak ditemukan di $AppCmdPath. Pastikan fitur IIS sudah terpasang."
}

# --- Ambil Konfigurasi dari Environment Variables ---
$VaultAddr  = [Environment]::GetEnvironmentVariable("VAULT_ADDR", "Machine")
$VaultNs    = [Environment]::GetEnvironmentVariable("VAULT_NAMESPACE", "Machine")
$RoleId     = [Environment]::GetEnvironmentVariable("VAULT_ROLE_ID", "Machine")
$SecretId   = [Environment]::GetEnvironmentVariable("VAULT_SECRET_ID", "Machine")

if (-not $VaultAddr -or -not $RoleId -or -not $SecretId) {
    throw "Environment variables VAULT_ADDR, VAULT_ROLE_ID, atau VAULT_SECRET_ID belum di-set."
}

# --- Dukungan TLS 1.2 & Bypass Self-Signed Cert (Khusus Lab) ---
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if ($SkipTlsVerify) {
    add-type @"
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class TrustAllCertsPolicy : ICertificatePolicy {
    public bool CheckValidationResult(ServicePoint srvPoint, X509Certificate certificate, WebRequest request, int certificateProblem) { return true; }
}
"@ -ErrorAction SilentlyContinue
    [System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy
}

# --- Header Dasar (Sertakan Namespace Jika Ada) ---
$BaseHeaders = @{}
if (-not [string]::IsNullOrWhiteSpace($VaultNs)) {
    $BaseHeaders["X-Vault-Namespace"] = $VaultNs
}

# --- 1. Login AppRole -> Ambil Client Token ---
$LoginBody = @{
    role_id   = $RoleId
    secret_id = $SecretId
} | ConvertTo-Json -Compress

$LoginResp = Invoke-RestMethod -Method Post `
    -Uri "$VaultAddr/v1/auth/approle/login" `
    -Headers $BaseHeaders `
    -ContentType "application/json" `
    -Body $LoginBody

$ClientToken = $LoginResp.auth.client_token

# --- 2. Ambil Password & Timestamp Rotasi dari Vault ---
$AuthHeaders = $BaseHeaders.Clone()
$AuthHeaders["X-Vault-Token"] = $ClientToken

$CredResp = Invoke-RestMethod -Method Get `
    -Uri "$VaultAddr/v1/$VaultCredPath" `
    -Headers $AuthHeaders

$NewPassword  = $CredResp.data.password
$LastRotation = [string]$CredResp.data.last_vault_rotation

# --- 3. Cek Apakah Password Sudah Berubah Sejak Sync Terakhir ---
$StateDir = Split-Path -Parent $StateFile
if (-not (Test-Path $StateDir)) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
}

$SavedRotation = if (Test-Path $StateFile) { (Get-Content -Path $StateFile -Raw).Trim() } else { "" }

if ($LastRotation -eq $SavedRotation -and -not [string]::IsNullOrWhiteSpace($SavedRotation)) {
    Write-Output "Tidak ada rotasi baru (last_vault_rotation: $LastRotation). Selesai."
    exit 0
}

# --- 4. Update Identity IIS App Pool via appcmd.exe & Recycle ---
Write-Output "Rotasi terdeteksi ($LastRotation). Memperbarui IIS App Pool '$AppPoolName'..."

$setOut = & $AppCmdPath set config /section:applicationPools `
    "/[name='$AppPoolName'].processModel.identityType:SpecificUser" `
    "/[name='$AppPoolName'].processModel.userName:$AdUser" `
    "/[name='$AppPoolName'].processModel.password:$NewPassword"

if ($LASTEXITCODE -ne 0) {
    throw "Gagal memperbarui IIS App Pool: $setOut"
}

$recycleOut = & $AppCmdPath recycle apppool /apppool.name:"$AppPoolName"
if ($LASTEXITCODE -ne 0) {
    throw "Gagal me-recycle IIS App Pool: $recycleOut"
}

# Simpan timestamp rotasi terbaru (jangan pernah simpan password ke file!)
Set-Content -Path $StateFile -Value $LastRotation -NoNewline
Write-Output "IIS App Pool '$AppPoolName' berhasil diperbarui dan di-recycle."
