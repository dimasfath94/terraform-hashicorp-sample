param(
    [string[]]$TargetAppPools = @()
)

$ErrorActionPreference = "Stop"

# ==============================================================================
# KONFIGURASI TARGET IIS & VAULT
# ==============================================================================
$AdUser            = ".\svc-database"   # Di produksi domain: "DOMAIN\svc-database"
$IsLocalLabAccount = $true              # Set $false jika Windows sudah domain-joined ke AD
$VaultCredPath     = "ldap-ad/static-cred/app-ldap-role"
$StateFile         = "C:\ProgramData\VaultSync\iis_pools.state"
$LogFile           = "C:\ProgramData\VaultSync\logs\sync-vault-iis.log"
$MaxLogSizeMB      = 5
$AppCmdPath        = "$env:SystemRoot\System32\inetsrv\appcmd.exe"
$SkipTlsVerify     = $true              # Set $false di produksi dengan sertifikat CA valid

# ==============================================================================
# HELPER: FILE & CONSOLE LOGGER
# ==============================================================================
function Write-Log {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")][string]$Level = "INFO"
    )

    $logDir = Split-Path -Parent $LogFile
    if (-not (Test-Path $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }

    # Rotate log jika ukuran melebihi $MaxLogSizeMB
    if (Test-Path $LogFile) {
        $sizeMB = (Get-Item $LogFile).Length / 1MB
        if ($sizeMB -ge $MaxLogSizeMB) {
            Move-Item -Path $LogFile -Destination "$LogFile.old" -Force
        }
    }

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$timestamp] [$Level] $Message"
    Add-Content -Path $LogFile -Value $line -Encoding UTF8

    if ($Level -eq "ERROR") {
        Write-Error $Message -ErrorAction Continue
    }
    else {
        Write-Output $line
    }
}

try {
    Write-Log "=== Memulai sinkronisasi IIS AppPool (User: $AdUser) ==="

    if (-not (Test-Path $AppCmdPath)) {
        throw "appcmd.exe tidak ditemukan di $AppCmdPath. Pastikan fitur IIS sudah terpasang."
    }

    # ==========================================================================
    # HELPER: RESOLVE ENVIRONMENT VARIABLE (Process -> User -> Machine)
    # ==========================================================================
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

    # ==========================================================================
    # HELPER: AUTO-DISCOVER & STATUS IIS APPLICATION POOL
    # ==========================================================================
    function Resolve-TargetAppPools {
        param(
            [string[]]$ConfiguredPools,
            [string]$UserIdentity
        )

        # Normalisasi jika user mengirim string dipisah koma dalam satu argumen
        $normalized = @()
        foreach ($item in $ConfiguredPools) {
            if (-not [string]::IsNullOrWhiteSpace($item)) {
                $normalized += ($item -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
            }
        }

        if ($normalized.Count -gt 0) {
            return $normalized
        }

        # Auto-detect semua AppPool yang sudah memakai userName=$UserIdentity
        [xml]$poolsXml = & $AppCmdPath list apppool /xml
        $matched = @()
        foreach ($pool in $poolsXml.appcmd.APPPOOL) {
            $uName = $pool.add.processModel.userName
            if (-not [string]::IsNullOrWhiteSpace($uName) -and $uName -ieq $UserIdentity) {
                $matched += $pool.'APPPOOL.NAME'
            }
        }
        return $matched
    }

    function Get-AppPoolState {
        param([string]$PoolName)
        $state = (& $AppCmdPath list apppool "$PoolName" /text:state 2>$null)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($state)) {
            throw "Application Pool '$PoolName' tidak ditemukan di IIS."
        }
        return $state.Trim()
    }

    function Ensure-AppPoolRunning {
        param(
            [string]$PoolName,
            [bool]$CredentialUpdated
        )

        $currentState = Get-AppPoolState -PoolName $PoolName

        if ($currentState -ieq "Stopped") {
            Write-Log "  -> AppPool '$PoolName' dalam kondisi Stopped. Menyalakan (start)..."
            $startOut = & $AppCmdPath start apppool /apppool.name:"$PoolName"
            if ($LASTEXITCODE -ne 0) {
                throw "Gagal menyalakan AppPool '$PoolName': $startOut"
            }
            Write-Log "  -> AppPool '$PoolName' berhasil dinyalakan (Started)."
        }
        elseif ($CredentialUpdated) {
            Write-Log "  -> AppPool '$PoolName' dalam kondisi $currentState. Melakukan recycle..."
            $recycleOut = & $AppCmdPath recycle apppool /apppool.name:"$PoolName"
            if ($LASTEXITCODE -ne 0) {
                throw "Gagal me-recycle AppPool '$PoolName': $recycleOut"
            }
            Write-Log "  -> AppPool '$PoolName' berhasil di-recycle."
        }
        else {
            Write-Log "  -> AppPool '$PoolName' sudah berjalan ($currentState) dan password terkini."
        }
    }

    # ==========================================================================
    # DUKUNGAN TLS 1.2 & BYPASS SELF-SIGNED CERT (KHUSUS LAB)
    # ==========================================================================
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

    # ==========================================================================
    # 1. LOGIN APPROLE & AMBIL METADATA ROTASI DARI VAULT
    # ==========================================================================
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

    # ==========================================================================
    # 2. TENTUKAN DAFTAR TARGET APPLICATION POOL
    # ==========================================================================
    $PoolsToManage = Resolve-TargetAppPools -ConfiguredPools $TargetAppPools -UserIdentity $AdUser
    if (-not $PoolsToManage -or $PoolsToManage.Count -eq 0) {
        Write-Log "Tidak ada IIS Application Pool yang ditargetkan atau memakai identity '$AdUser'. Selesai."
        exit 0
    }

    Write-Log "Target IIS Application Pools ($($PoolsToManage.Count)): $($PoolsToManage -join ', ')"

    # ==========================================================================
    # 3. CEK APAKAH ADA ROTASI BARU DARI VAULT
    # ==========================================================================
    $StateDir = Split-Path -Parent $StateFile
    if (-not (Test-Path $StateDir)) {
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    }

    $SavedRotation = if (Test-Path $StateFile) { (Get-Content -Path $StateFile -Raw).Trim() } else { "" }
    $HasNewRotation = ($LastRotation -ne $SavedRotation -or [string]::IsNullOrWhiteSpace($SavedRotation))

    if (-not $HasNewRotation) {
        Write-Log "Tidak ada rotasi baru (last_vault_rotation: $LastRotation). Memeriksa kesehatan status AppPool..."
        foreach ($pool in $PoolsToManage) {
            Ensure-AppPoolRunning -PoolName $pool -CredentialUpdated $false
        }
        exit 0
    }

    # ==========================================================================
    # 4. ROTASI TERDETEKSI -> UPDATE AKUN LOKAL (JIKA LAB) & SEMUA TARGET APPPOOL
    # ==========================================================================
    Write-Log "Rotasi baru terdeteksi ($LastRotation). Memperbarui kredensial..."

    if ($IsLocalLabAccount) {
        $localUserName = ($AdUser -split '\\')[-1]
        $netOut = & net user "$localUserName" "$NewPassword" 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Gagal memperbarui password akun lokal '$localUserName': $netOut"
        }
        Write-Log "  -> Password akun lokal '$localUserName' berhasil disinkronkan."
    }

    $allSucceeded = $true
    foreach ($pool in $PoolsToManage) {
        try {
            Write-Log "Memproses AppPool '$pool'..."
            $setOut = & $AppCmdPath set config /section:applicationPools `
                "/[name='$pool'].processModel.identityType:SpecificUser" `
                "/[name='$pool'].processModel.userName:$AdUser" `
                "/[name='$pool'].processModel.password:$NewPassword" 2>&1

            if ($LASTEXITCODE -ne 0) {
                throw "Gagal appcmd set config pada '$pool': $setOut"
            }

            Ensure-AppPoolRunning -PoolName $pool -CredentialUpdated $true
        }
        catch {
            $allSucceeded = $false
            Write-Log "Error pada AppPool '$pool': $($_.Exception.Message)" -Level "ERROR"
        }
    }

    # Simpan state HANYA jika seluruh AppPool berhasil diperbarui
    if ($allSucceeded) {
        Set-Content -Path $StateFile -Value $LastRotation -NoNewline
        Write-Log "Seluruh IIS Application Pool ($($PoolsToManage.Count)) berhasil diperbarui dan state disimpan."
    }
    else {
        throw "Sebagian IIS Application Pool gagal diperbarui. File state tidak diperbarui agar dicoba ulang pada siklus berikutnya."
    }
}
catch {
    $errMsg = $_.Exception.Message
    $errLine = $_.InvocationInfo.ScriptLineNumber
    Write-Log "FATAL ERROR pada baris ${errLine}: $errMsg" -Level "ERROR"
    exit 1
}
