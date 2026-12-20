param(
    [string[]]$TargetServices = @()
)

$ErrorActionPreference = "Stop"

# ==============================================================================
# KONFIGURASI TARGET WINDOWS SERVICE & VAULT
# ==============================================================================
$AdUser            = ".\svc-database"   # Di produksi domain: "DOMAIN\svc-database"
$IsLocalLabAccount = $true              # Set $false jika Windows sudah domain-joined ke AD
$VaultCredPath     = "ldap-ad/static-cred/app-ldap-role"
$StateFile         = "C:\ProgramData\VaultSync\winservices.state"
$SkipTlsVerify     = $true              # Set $false di produksi dengan sertifikat CA valid

# ==============================================================================
# HELPER: RESOLVE ENVIRONMENT VARIABLE (Process -> User -> Machine)
# ==============================================================================
function Get-VaultEnvVar {
    param([Parameter(Mandatory=$true)][string]$Name)
    foreach ($scope in @("Process", "User", "Machine")) {
        $val = [Environment]::GetEnvironmentVariable($Name, $scope)
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            return $val.Trim()
        }
    }
    return $null
}

$VaultAddr = Get-VaultEnvVar -Name "VAULT_ADDR"
$VaultNs   = Get-VaultEnvVar -Name "VAULT_NAMESPACE"
$RoleId    = Get-VaultEnvVar -Name "VAULT_ROLE_ID"
$SecretId  = Get-VaultEnvVar -Name "VAULT_SECRET_ID"

if (-not $VaultAddr -or -not $RoleId -or -not $SecretId) {
    throw "Environment variables VAULT_ADDR, VAULT_ROLE_ID, atau VAULT_SECRET_ID tidak ditemukan di scope Process, User, maupun Machine."
}

# ==============================================================================
# HELPER: AUTO-DISCOVER & STATUS WINDOWS SERVICE
# ==============================================================================
function Resolve-TargetServices {
    param(
        [string[]]$ConfiguredServices,
        [string]$UserIdentity
    )

    # Normalisasi jika argumen dikirim dipisah koma dalam satu string
    $normalized = @()
    foreach ($item in $ConfiguredServices) {
        if (-not [string]::IsNullOrWhiteSpace($item)) {
            $normalized += ($item -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
        }
    }

    if ($normalized.Count -gt 0) {
        return $normalized
    }

    # Auto-detect semua Windows Service yang StartName-nya cocok dengan $UserIdentity
    $matched = Get-CimInstance -ClassName Win32_Service |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_.StartName) -and $_.StartName -ieq $UserIdentity } |
        Select-Object -ExpandProperty Name

    return @($matched)
}

function Ensure-ServiceRunning {
    param(
        [string]$SvcName,
        [bool]$CredentialUpdated
    )

    $svc = Get-Service -Name $SvcName -ErrorAction Stop

    if ($svc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
        Write-Output "  -> Service '$SvcName' dalam kondisi Stopped. Menyalakan (Start-Service)..."
        Start-Service -Name $SvcName
        Write-Output "  -> Service '$SvcName' berhasil dinyalakan (Running)."
    }
    elseif ($CredentialUpdated) {
        Write-Output "  -> Service '$SvcName' dalam kondisi $($svc.Status). Melakukan restart..."
        Restart-Service -Name $SvcName -Force
        Write-Output "  -> Service '$SvcName' berhasil di-restart."
    }
    else {
        Write-Output "  -> Service '$SvcName' sudah berjalan ($($svc.Status)) dan password terkini."
    }
}

# ==============================================================================
# DUKUNGAN TLS 1.2 & BYPASS SELF-SIGNED CERT (KHUSUS LAB)
# ==============================================================================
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

# ==============================================================================
# 1. LOGIN APPROLE & AMBIL METADATA ROTASI DARI VAULT
# ==============================================================================
$BaseHeaders = @{}
if (-not [string]::IsNullOrWhiteSpace($VaultNs)) {
    $BaseHeaders["X-Vault-Namespace"] = $VaultNs
}

$LoginBody = @{
    role_id   = $RoleId
    secret_id = $SecretId
} | ConvertTo-Json -Compress

$LoginResp = Invoke-RestMethod -Method Post `
    -Uri "$VaultAddr/v1/auth/approle/login" `
    -Headers $BaseHeaders `
    -ContentType "application/json" `
    -Body $LoginBody

$AuthHeaders = $BaseHeaders.Clone()
$AuthHeaders["X-Vault-Token"] = $LoginResp.auth.client_token

$CredResp = Invoke-RestMethod -Method Get `
    -Uri "$VaultAddr/v1/$VaultCredPath" `
    -Headers $AuthHeaders

$NewPassword  = $CredResp.data.password
$LastRotation = [string]$CredResp.data.last_vault_rotation

# ==============================================================================
# 2. TENTUKAN DAFTAR TARGET WINDOWS SERVICE
# ==============================================================================
$ServicesToManage = Resolve-TargetServices -ConfiguredServices $TargetServices -UserIdentity $AdUser
if (-not $ServicesToManage -or $ServicesToManage.Count -eq 0) {
    Write-Output "Tidak ada Windows Service yang ditargetkan atau memakai identity '$AdUser'. Selesai."
    exit 0
}

Write-Output "Target Windows Services ($($ServicesToManage.Count)): $($ServicesToManage -join ', ')"

# ==============================================================================
# 3. CEK APAKAH ADA ROTASI BARU DARI VAULT
# ==============================================================================
$StateDir = Split-Path -Parent $StateFile
if (-not (Test-Path $StateDir)) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
}

$SavedRotation = if (Test-Path $StateFile) { (Get-Content -Path $StateFile -Raw).Trim() } else { "" }
$HasNewRotation = ($LastRotation -ne $SavedRotation -or [string]::IsNullOrWhiteSpace($SavedRotation))

if (-not $HasNewRotation) {
    Write-Output "Tidak ada rotasi baru (last_vault_rotation: $LastRotation). Memeriksa kesehatan status service..."
    foreach ($svcName in $ServicesToManage) {
        Ensure-ServiceRunning -SvcName $svcName -CredentialUpdated $false
    }
    exit 0
}

# ==============================================================================
# 4. ROTASI TERDETEKSI -> UPDATE AKUN LOKAL (JIKA LAB) & SEMUA TARGET SERVICE
# ==============================================================================
Write-Output "Rotasi baru terdeteksi ($LastRotation). Memperbarui kredensial..."

if ($IsLocalLabAccount) {
    $localUserName = ($AdUser -split '\\')[-1]
    & net user "$localUserName" "$NewPassword" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Gagal memperbarui password akun lokal '$localUserName'."
    }
    Write-Output "  -> Password akun lokal '$localUserName' berhasil disinkronkan."
}

$allSucceeded = $true
foreach ($svcName in $ServicesToManage) {
    try {
        Write-Output "Memproses Service '$svcName'..."
        $scOutput = & sc.exe config "$svcName" obj= "$AdUser" password= "$NewPassword"
        if ($LASTEXITCODE -ne 0) {
            throw "Gagal sc.exe config pada '$svcName': $scOutput"
        }

        Ensure-ServiceRunning -SvcName $svcName -CredentialUpdated $true
    }
    catch {
        $allSucceeded = $false
        Write-Error "Error pada Service '$svcName': $_"
    }
}

# Simpan state HANYA jika seluruh Service berhasil diperbarui
if ($allSucceeded) {
    Set-Content -Path $StateFile -Value $LastRotation -NoNewline
    Write-Output "Seluruh Windows Service ($($ServicesToManage.Count)) berhasil diperbarui dan state disimpan."
}
else {
    throw "Sebagian Windows Service gagal diperbarui. File state tidak diperbarui agar dicoba ulang pada siklus berikutnya."
}
