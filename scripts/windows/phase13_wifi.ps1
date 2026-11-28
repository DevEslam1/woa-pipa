# Phase 13: Offline deployment, PEP rail/clock parameter configuration, and diagnostics for QCA6390 Wi-Fi (PCIe0) on Xiaomi Pad 6 (pipa).
# Runs while the tablet is in UEFI Mass Storage mode (hold Vol Down at Silicium screen or AutoMassStorageDxe).
# Uses pipa_disk_lib.ps1 for dynamic 128 GB / 256 GB / 512 GB 4K-sector GPT discovery, System32\config snapshots,
# offline ROOT/AuthRoot/TrustedPublisher cert import, qcpep/qcpep_8480 PcieKeepOn=1 & WcnVoteLdo16a=1 configuration,
# ARM64 QCA6390 (VEN_17CB&DEV_1101) INF validation/injection, and Windows PipaPcieStatus diagnostic capture.
param(
  [ValidateSet('StageAll', 'DriverOnly', 'RegAndDiagOnly', 'Dump')]
  [string]$Mode = 'StageAll',
  [ValidateSet(0, 1)]
  [int]$PcieKeepOn = 1,
  [ValidateSet(0, 1)]
  [int]$WcnVoteLdo16a = 1,
  [string]$WorkspaceRoot = '',
  [string]$WifiDriverDir = '',
  [string]$WifiFirmwareDir = '',
  [string]$CertCer = '',
  [switch]$SkipSnapshot,
  [switch]$AutoReboot,
  [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$repoRoot = (Resolve-Path (Join-Path $root '..\..')).Path
$woaRoot = if ($WorkspaceRoot) { $WorkspaceRoot } else { (Resolve-Path (Join-Path $repoRoot '..')).Path }
$stamp = Get-Date -Format 'yyyyMMdd_HHmm'
$logsDir = Join-Path $root 'logs'
New-Item -ItemType Directory -Force $logsDir | Out-Null
$transcriptStarted = $false
try {
  Start-Transcript -Path (Join-Path $logsDir "phase13_${Mode}_$stamp.log") -Force | Out-Null
  $transcriptStarted = $true
} catch {
  Write-Host "WARNING: Could not start transcript: $_" -ForegroundColor Yellow
}

$diskLib = Join-Path $root 'pipa_disk_lib.ps1'
if (-not (Test-Path $diskLib)) {
  throw "Missing shared disk library: $diskLib"
}
. $diskLib

$script:LoadedHives = @{}
$script:WinDrive = ''
$script:WinDiskNumber = -1
$script:WinPartNumber = -1
$script:AddedAccessPath = $false

function Fail([string]$Message) {
  throw $Message
}

function Mount-OfflineHive([string]$HiveName, [string]$HivePath) {
  if ($script:LoadedHives.ContainsKey($HiveName)) { return }
  if (-not (Test-Path $HivePath)) { Fail "Registry hive missing: $HivePath" }
  & reg.exe query "HKLM\$HiveName" >$null 2>&1
  if ($LASTEXITCODE -eq 0) {
    [gc]::Collect()
    [gc]::WaitForPendingFinalizers()
    Start-Sleep 1
    & reg.exe unload "HKLM\$HiveName" >$null 2>&1
  }
  & reg.exe load "HKLM\$HiveName" $HivePath | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "reg load HKLM\$HiveName failed (exit $LASTEXITCODE)" }
  $script:LoadedHives[$HiveName] = $true
}

function Dismount-OfflineHive([string]$HiveName) {
  if (-not $script:LoadedHives.ContainsKey($HiveName)) { return }
  [gc]::Collect()
  [gc]::WaitForPendingFinalizers()
  Start-Sleep 2
  & reg.exe unload "HKLM\$HiveName" | Out-Null
  if ($LASTEXITCODE -ne 0) {
    Start-Sleep 2
    [gc]::Collect()
    [gc]::WaitForPendingFinalizers()
    & reg.exe unload "HKLM\$HiveName" | Out-Null
  }
  if ($LASTEXITCODE -eq 0) {
    $script:LoadedHives.Remove($HiveName)
  } else {
    Write-Host "WARNING: reg unload HKLM\$HiveName returned $LASTEXITCODE" -ForegroundColor Yellow
  }
}

function Dismount-AllHives {
  foreach ($h in @($script:LoadedHives.Keys)) {
    Dismount-OfflineHive $h
  }
}

function Invoke-RegAddDword([string]$KeyPath, [string]$ValueName, [int]$ValueData) {
  & reg.exe add $KeyPath /v $ValueName /t REG_DWORD /d $ValueData /f | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "reg add failed on $KeyPath\$ValueName (exit $LASTEXITCODE)" }
}

function Invoke-RegAddSz([string]$KeyPath, [string]$ValueName, [string]$ValueData) {
  & reg.exe add $KeyPath /v $ValueName /t REG_SZ /d $ValueData /f | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "reg add failed on $KeyPath\$ValueName (exit $LASTEXITCODE)" }
}

function Find-FirstExistingDir([string[]]$Candidates) {
  foreach ($c in $Candidates) {
    if ($c -and (Test-Path $c -PathType Container)) {
      return (Resolve-Path $c).Path
    }
  }
  return ''
}

function Find-FirstExistingFile([string[]]$Candidates) {
  foreach ($c in $Candidates) {
    if ($c -and (Test-Path $c -PathType Leaf)) {
      return (Resolve-Path $c).Path
    }
  }
  return ''
}

function Ensure-PipaWifiNativeHelpers {
  if (-not ('PipaWifiCert' -as [type])) {
    Add-Type @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class PipaWifiCert {
  [DllImport("crypt32.dll", SetLastError=true)]
  static extern IntPtr CertCreateCertificateContext(int enc, byte[] data, int len);
  [DllImport("crypt32.dll", SetLastError=true)]
  static extern bool CertSerializeCertificateStoreElement(IntPtr ctx, int flags, byte[] buf, ref int len);
  [DllImport("crypt32.dll")]
  static extern bool CertFreeCertificateContext(IntPtr ctx);

  public static byte[] SerializeCert(byte[] raw) {
    IntPtr ctx = CertCreateCertificateContext(0x00010001 /*X509_ASN_ENCODING|PKCS_7_ASN_ENCODING*/, raw, raw.Length);
    if (ctx == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
    try {
      int len = 0;
      CertSerializeCertificateStoreElement(ctx, 0, null, ref len);
      if (len <= 0) throw new Win32Exception(Marshal.GetLastWin32Error());
      byte[] buf = new byte[len];
      if (!CertSerializeCertificateStoreElement(ctx, 0, buf, ref len)) {
        throw new Win32Exception(Marshal.GetLastWin32Error());
      }
      return buf;
    } finally {
      CertFreeCertificateContext(ctx);
    }
  }
}
"@
  }
}

function Find-CertPath {
  $fileName = 'pipa_test_cert.cer'
  $cands = @()
  if ($CertCer) { $cands += $CertCer }
  $cands += @(
    (Join-Path $woaRoot "ci_artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $woaRoot "artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $repoRoot "artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $woaRoot "pipa-drivers-arm64\$fileName"),
    (Join-Path $root "pipa-drivers-arm64\$fileName"),
    (Join-Path $repoRoot $fileName),
    (Join-Path $woaRoot $fileName),
    (Join-Path $root $fileName)
  )
  return (Find-FirstExistingFile $cands)
}

function Find-WifiDriverDir {
  if ($WifiDriverDir) {
    if (Test-Path $WifiDriverDir -PathType Container) {
      return (Resolve-Path $WifiDriverDir).Path
    }
    Fail "Specified -WifiDriverDir does not exist: $WifiDriverDir"
  }
  $cands = @(
    (Join-Path $woaRoot 'staged_drivers\qca6390_wifi_arm64'),
    (Join-Path $woaRoot 'staged_drivers\qca639x_arm64'),
    (Join-Path $woaRoot 'staged_drivers\wifi_qca6390')
  )
  return (Find-FirstExistingDir $cands)
}

function Test-WifiDriverPackage([string]$DirPath) {
  $infs = @(Get-ChildItem -Path $DirPath -Recurse -Filter '*.inf' -ErrorAction SilentlyContinue)
  if ($infs.Count -eq 0) {
    Fail "No .inf files found under Wi-Fi driver directory: $DirPath"
  }

  $has17cb1101 = $false
  $has17cb = $false
  $hasArm64 = $false
  $hasAmd64 = $false

  foreach ($inf in $infs) {
    if ($inf.Name -imatch 'qcwlan8250') {
      Fail "Refusing unsafe Wi-Fi INF '$($inf.FullName)': qcwlan8250 is for SNOC WCN399x (not pipa PCIe QCA6390)."
    }
    $raw = Get-Content -Path $inf.FullName -Raw -ErrorAction SilentlyContinue
    if ($null -eq $raw) { $raw = '' }
    if ($raw -match 'qcwlan8250') {
      Fail "Refusing unsafe Wi-Fi INF '$($inf.FullName)': references qcwlan8250 (SNOC WCN399x)."
    }
    if ($raw -match 'VEN_17CB&DEV_1101') { $has17cb1101 = $true }
    if ($raw -match 'VEN_17CB') { $has17cb = $true }
    if ($raw -match 'NTARM64') { $hasArm64 = $true }
    if ($raw -match 'NTAMD64') { $hasAmd64 = $true }
  }

  if (-not $hasArm64) {
    if ($hasAmd64) {
      Fail "Refusing Wi-Fi driver directory '$DirPath': INF only targets NTAMD64 (x64), not NTARM64."
    }
    Write-Host "WARNING: Wi-Fi INF(s) in '$DirPath' do not explicitly declare NTARM64. Double-check target architecture." -ForegroundColor Yellow
  }

  if (-not $has17cb1101) {
    if ($has17cb) {
      Write-Host "WARNING: Wi-Fi INF(s) in '$DirPath' reference VEN_17CB but not VEN_17CB&DEV_1101 (QCA6390). Verify HWID match." -ForegroundColor Yellow
    } else {
      Write-Host "WARNING: Wi-Fi INF(s) in '$DirPath' do not mention VEN_17CB at all. Verify this is actually a Qualcomm QCA6390 package." -ForegroundColor Yellow
    }
  } else {
    Write-Host "Verified QCA6390 ARM64 driver package: found VEN_17CB&DEV_1101 + NTARM64 in $DirPath" -ForegroundColor Green
  }
}

function Import-OfflineCert([string]$CerPath) {
  $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($CerPath)
  $thumb = $cert.Thumbprint.ToUpperInvariant()
  $blob = [PipaWifiCert]::SerializeCert($cert.RawData)
  foreach ($store in @('ROOT', 'AuthRoot', 'TrustedPublisher')) {
    $subPath = "PIPA_SW\Microsoft\SystemCertificates\$store\Certificates\$thumb"
    $k = $null
    try {
      $k = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($subPath)
      if (-not $k) { Fail "Failed to create offline certificate key HKLM\$subPath" }
      $k.SetValue('Blob', $blob, [Microsoft.Win32.RegistryValueKind]::Binary)
      Write-Host "Imported cert $thumb into offline ${store}" -ForegroundColor Green
    } finally {
      if ($k) { $k.Dispose() }
    }
  }
}

function Set-CrashControlOffline {
  $cc = 'HKLM\PIPA_SYS\ControlSet001\Control\CrashControl'
  $ar = if ($AutoReboot) { 1 } else { 0 }
  Invoke-RegAddDword $cc 'AutoReboot' $ar
  Invoke-RegAddDword $cc 'CrashDumpEnabled' 3
  Invoke-RegAddDword $cc 'DisplayParameters' 1
}

function Set-WifiRegistryOffline([int]$PcieKeepOnVal, [int]$WcnVoteLdo16aVal) {
  foreach ($svc in @('qcpep', 'qcpep_8480')) {
    $key = "HKLM\PIPA_SYS\ControlSet001\Services\$svc\Parameters"
    Invoke-RegAddDword $key 'PcieKeepOn' $PcieKeepOnVal
    Invoke-RegAddDword $key 'WcnVoteLdo16a' $WcnVoteLdo16aVal
  }
  Write-Host "Configured offline defaults: PcieKeepOn=$PcieKeepOnVal, WcnVoteLdo16a=$WcnVoteLdo16aVal" -ForegroundColor Cyan
}

function Stage-WifiDiagnostics([string]$WinDriveLetter) {
  $checkDir = "${WinDriveLetter}:\woa_pipa_check"
  New-Item -ItemType Directory -Force $checkDir | Out-Null

  $readerSrc = Join-Path $root 'read_pcie_status.ps1'
  if (-not (Test-Path $readerSrc -PathType Leaf)) {
    Fail "Missing read_pcie_status.ps1 alongside phase13_wifi.ps1: $readerSrc"
  }
  Copy-Item -Path $readerSrc -Destination (Join-Path $checkDir 'read_pcie_status.ps1') -Force

  $cmdLines = @(
    '@echo off',
    'if not exist C:\woa_pipa_check mkdir C:\woa_pipa_check',
    'echo ===== PIPA WI-FI / PCIe0 DIAGNOSTICS %date% %time% ===== > C:\woa_pipa_check\wifi_last_run.txt',
    'powershell -NoProfile -ExecutionPolicy Bypass -File C:\woa_pipa_check\read_pcie_status.ps1 -OutFile C:\woa_pipa_check\wifi_pcie_status.txt >> C:\woa_pipa_check\wifi_last_run.txt 2>&1',
    'pnputil /enum-devices /class Net /drivers > C:\woa_pipa_check\wifi_pnp_net.txt 2>&1',
    'pnputil /enum-devices /problem > C:\woa_pipa_check\wifi_problem_devices.txt 2>&1',
    'netsh wlan show drivers > C:\woa_pipa_check\wifi_netsh_drivers.txt 2>&1',
    'netsh wlan show interfaces > C:\woa_pipa_check\wifi_netsh_interfaces.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\PCI" /s > C:\woa_pipa_check\wifi_reg_pci.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\PNP0A08" /s > C:\woa_pipa_check\wifi_reg_pci0.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\qcpep_8480\Parameters" /s > C:\woa_pipa_check\wifi_reg_pep.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''Microsoft-Windows-Kernel-PnP''] and (Level=1 or Level=2 or Level=3)]]" /c:50 /f:text > C:\woa_pipa_check\wifi_pnp_events.txt 2>&1',
    'echo %date% %time% >> C:\woa_pipa_check\wifi_last_run.txt',
    'echo Done. Check C:\woa_pipa_check\wifi_pcie_status.txt, wifi_pnp_net.txt, wifi_netsh_drivers.txt, wifi_problem_devices.txt'
  ) -join "`r`n"

  Set-Content -Encoding ASCII (Join-Path $checkDir 'dump_wifi.cmd') ($cmdLines + "`r`n")
  Write-Host "Staged C:\woa_pipa_check\read_pcie_status.ps1 and dump_wifi.cmd" -ForegroundColor Green
}

function Invoke-DismAddDriver([string]$ImageRoot, [string]$TargetPath, [string]$Label) {
  Write-Host "`n### Add-Driver $Label ($TargetPath)" -ForegroundColor Cyan
  $isDir = Test-Path $TargetPath -PathType Container
  $out = if ($isDir) {
    & dism.exe /English /Image:"$ImageRoot" /Add-Driver /Driver:"$TargetPath" /Recurse
  } else {
    & dism.exe /English /Image:"$ImageRoot" /Add-Driver /Driver:"$TargetPath"
  }
  $rc = $LASTEXITCODE
  $out | Select-String -Pattern 'Installing|successfully|Error|error|failed|Found' | ForEach-Object { Write-Host $_ }
  if ($rc -ne 0) {
    $out | ForEach-Object { Write-Host $_ }
    Fail "DISM /Add-Driver failed for $Label (exit $rc)"
  }
}

function Dump-OfflineWifiState([string]$WinDriveLetter) {
  Write-Host "`n--- Inspecting offline PCI / PCI0 / PEP registry ---" -ForegroundColor Cyan
  foreach ($key in @(
    'HKLM\PIPA_SYS\ControlSet001\Services\qcpep_8480\Parameters',
    'HKLM\PIPA_SYS\ControlSet001\Services\qcpep\Parameters',
    'HKLM\PIPA_SYS\ControlSet001\Enum\ACPI\PNP0A08',
    'HKLM\PIPA_SYS\ControlSet001\Enum\PCI'
  )) {
    & reg.exe query $key /s 2>&1 | Select-Object -First 40 | ForEach-Object { Write-Host $_ }
  }

  $outCopy = Join-Path $logsDir "wifi_dump_$stamp"
  $checkDir = "${WinDriveLetter}:\woa_pipa_check"
  if (Test-Path $checkDir) {
    $hits = @(Get-ChildItem -Path $checkDir -ErrorAction SilentlyContinue | Where-Object {
      $_.Name -like '*wifi*' -or $_.Name -like '*pcie*'
    })
    if ($hits.Count -gt 0) {
      New-Item -ItemType Directory -Force $outCopy | Out-Null
      foreach ($h in $hits) {
        Copy-Item -Path $h.FullName -Destination $outCopy -Force
      }
      Write-Host "Copied $($hits.Count) Wi-Fi/PCIe log(s) from C:\woa_pipa_check\ -> $outCopy" -ForegroundColor Green
    } else {
      Write-Host 'No *wifi* or *pcie* logs in C:\woa_pipa_check\ yet (boot Windows with Mu-pipa-pcie-dbg.img and run dump_wifi.cmd).' -ForegroundColor Yellow
    }
  } else {
    Write-Host 'C:\woa_pipa_check\ does not exist on tablet yet.' -ForegroundColor Yellow
  }
}

try {
  Ensure-PipaWifiNativeHelpers

  $pipaDisk = Find-PipaDisk
  if (-not $pipaDisk) {
    Fail 'Tablet disk not found as 4K-sector pipa GPT (is Mass Storage active?). Never initialize.'
  }
  Write-Host ("Detected tablet disk {0} ({1}, {2:N2} GiB)" -f $pipaDisk.DiskNumber, $pipaDisk.Variant, ($pipaDisk.Size / [double]1GB)) -ForegroundColor Cyan

  $parts = Resolve-PipaPartitions -PipaDisk $pipaDisk -RequireWin
  $winPart = $parts.WinPartition
  $script:WinDiskNumber = $pipaDisk.DiskNumber
  $script:WinPartNumber = [int]$winPart.PartitionNumber

  $mountInfo = Mount-PipaPartitionAccessPath -DiskNumber $pipaDisk.DiskNumber -Partition $winPart -PreferredLetters @('W', 'V', 'U', 'R', 'Q', 'P')
  $W = $mountInfo.DriveLetter
  $script:WinDrive = $W
  $script:AddedAccessPath = $mountInfo.AddedByScript

  if (-not (Test-Path "${W}:\Windows\System32\config\SYSTEM")) {
    Fail "Windows not found on partition $($script:WinPartNumber) ('$($parts.WinEntry.Name)')"
  }

  $cfg = "${W}:\Windows\System32\config"
  $bk = ''
  if ($Mode -ne 'Dump' -and -not $SkipSnapshot) {
    $bk = Join-Path $root "config_snapshot_$stamp"
    New-Item -ItemType Directory -Force $bk | Out-Null
    & robocopy.exe $cfg $bk /MIR /B /R:1 /W:1 /NFL /NDL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { Fail "robocopy registry snapshot failed (exit $LASTEXITCODE)" }
    Write-Host "Snapshot: $bk ($((Get-ChildItem $bk -Recurse -Force | Measure-Object Length -Sum).Sum) bytes)"
    Set-Content (Join-Path $root 'LAST_CONFIG_SNAPSHOT.txt') $bk
  }

  if ($Mode -in @('StageAll', 'DriverOnly')) {
    $resolvedWifiDir = Find-WifiDriverDir
    if (-not $resolvedWifiDir) {
      $msg = "No QCA6390 ARM64 driver directory found under '$woaRoot\staged_drivers\qca6390_wifi_arm64' (or pass -WifiDriverDir)."
      if ($Mode -eq 'DriverOnly') {
        Fail $msg
      }
      Write-Host "WARNING: $msg Continuing with registry and diagnostics only." -ForegroundColor Yellow
    } else {
      Test-WifiDriverPackage $resolvedWifiDir
      Invoke-DismAddDriver "${W}:\" $resolvedWifiDir 'QCA6390 ARM64 Wi-Fi'
    }

    if ($WifiFirmwareDir) {
      if (-not (Test-Path $WifiFirmwareDir -PathType Container)) {
        Fail "Specified -WifiFirmwareDir does not exist: $WifiFirmwareDir"
      }
      $fwDst = "${W}:\Windows\System32\drivers"
      $fwFiles = @(Get-ChildItem -Path $WifiFirmwareDir -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Extension -in @('.bin', '.tlv', '.msc')
      })
      foreach ($f in $fwFiles) {
        Copy-Item -Path $f.FullName -Destination (Join-Path $fwDst $f.Name) -Force
        Write-Host "Copied Wi-Fi firmware $($f.Name) -> Windows\System32\drivers\" -ForegroundColor Green
      }
    }
  }

  if ($Mode -ne 'Dump') {
    Stage-WifiDiagnostics $W

    $cerPath = Find-CertPath
    Mount-OfflineHive 'PIPA_SW' "$cfg\SOFTWARE"
    if ($cerPath) {
      Import-OfflineCert $cerPath
    } else {
      Write-Host 'NOTE: pipa_test_cert.cer not found; skipping offline test cert import.' -ForegroundColor Yellow
    }
    Invoke-RegAddSz 'HKLM\PIPA_SW\Microsoft\Windows\CurrentVersion\Run' 'PipaWifiLogs' 'cmd /c C:\woa_pipa_check\dump_wifi.cmd'
    Dismount-OfflineHive 'PIPA_SW'

    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Set-CrashControlOffline
    Set-WifiRegistryOffline $PcieKeepOn $WcnVoteLdo16a
    Dismount-OfflineHive 'PIPA_SYS'
  } else {
    Stage-WifiDiagnostics $W
    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Dump-OfflineWifiState $W
    Dismount-OfflineHive 'PIPA_SYS'
  }

  & dism.exe /English /Image:"${W}:\" /Get-Drivers /Format:Table |
    Out-File (Join-Path $logsDir "drivers_after_phase13_${Mode}_$stamp.txt")

  Write-Host "`nPHASE 13 WI-FI ($Mode) DONE." -ForegroundColor Green
  if ($bk) { Write-Host "Hive backup: $bk" -ForegroundColor Cyan }
  Write-Host 'Next: fastboot boot Mu-pipa-pcie-dbg.img (or Mu-pipa-qpep8250.img), then inspect C:\woa_pipa_check\wifi_pcie_status.txt.' -ForegroundColor Cyan
}
catch {
  Write-Host "`nERROR: $_" -ForegroundColor Red
  throw
}
finally {
  Dismount-AllHives
  Dismount-PipaPartitionAccessPath -DiskNumber $script:WinDiskNumber -PartitionNumber $script:WinPartNumber -DriveLetter $script:WinDrive -AddedByScript $script:AddedAccessPath
  if ($transcriptStarted) {
    try { Stop-Transcript | Out-Null } catch {}
  }
}

if (-not $NoPause) {
  Read-Host 'Press Enter to close'
}
