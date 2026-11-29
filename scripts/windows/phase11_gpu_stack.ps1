# Phase 11 (Phases 3 & 5): Safe offline injection of GPU _DEP drivers, qcpep8250, ktz8866,
# boot-start pipagpu + a650_zap.{mdt,b00..b02}, pipa_test_cert trust, and Xiaomi-repackaged
# qcdx8250_pipa into tablet Windows (the 'win' GPT partition) while in UEFI Mass Storage mode.
# Uses pipa_disk_lib.ps1 for 128 GB / 256 GB / 512 GB 4K-sector GPT discovery, full System32\config
# snapshot, CrashControl, SeRestorePrivilege Enum ConfigFlags=0x20 re-enumeration, and guaranteed reg unload cleanup.
param(
  [ValidateSet('Deps', 'Gpu')]
  [string]$Stage = 'Deps',
  [ValidateSet(0, 1)]
  [int]$DisplayKeepOn = 1,
  [switch]$NoPipaGpu,
  [ValidateSet(0, 1)]
  [int]$ForceGxOn = 0,
  [string]$WorkspaceRoot = '',
  [string]$ArtifactsDir = '',
  [string]$StagedDriversDir = '',
  [string]$CertCer = '',
  [string]$CertPfx = ''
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
  Start-Transcript -Path (Join-Path $logsDir "phase11_${Stage}_$stamp.log") -Force | Out-Null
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

function Invoke-RegAddExpandSz([string]$KeyPath, [string]$ValueName, [string]$ValueData) {
  & reg.exe add $KeyPath /v $ValueName /t REG_EXPAND_SZ /d $ValueData /f | Out-Null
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

function Find-DriverArtifactDir([string]$PkgName) {
  $cands = @()
  if ($ArtifactsDir) {
    $cands += (Join-Path $ArtifactsDir $PkgName)
    $cands += (Join-Path $ArtifactsDir "pipa-drivers-arm64\$PkgName")
  }
  $cands += @(
    (Join-Path $woaRoot "artifacts\pipa-drivers-arm64\$PkgName"),
    (Join-Path $woaRoot "ci_artifacts\pipa-drivers-arm64\$PkgName"),
    (Join-Path $repoRoot "artifacts\pipa-drivers-arm64\$PkgName"),
    (Join-Path $repoRoot "ci_artifacts\pipa-drivers-arm64\$PkgName"),
    (Join-Path $woaRoot "pipa-drivers-arm64\$PkgName"),
    (Join-Path $root "pipa-drivers-arm64\$PkgName"),
    (Join-Path $woaRoot $PkgName),
    (Join-Path $root $PkgName)
  )
  return (Find-FirstExistingDir $cands)
}

function Find-StagedSubDir([string]$SubName) {
  $cands = @()
  if ($StagedDriversDir) {
    $cands += (Join-Path $StagedDriversDir $SubName)
  }
  $cands += @(
    (Join-Path $woaRoot "staged_drivers\$SubName"),
    (Join-Path $root "staged_drivers\$SubName"),
    (Join-Path $repoRoot "..\staged_drivers\$SubName")
  )
  return (Find-FirstExistingDir $cands)
}

function Find-GpuZapFwDir {
  $cands = @()
  $stagedZap = Find-StagedSubDir 'gpu_zap_fw'
  if ($stagedZap) { $cands += $stagedZap }
  $cands += @(
    (Join-Path $woaRoot 'pipa_firmware\gpu'),
    (Join-Path $repoRoot 'pipa_firmware\gpu'),
    (Join-Path $root 'pipa_firmware\gpu')
  )
  $reqFiles = @('a650_zap.mdt', 'a650_zap.b00', 'a650_zap.b01', 'a650_zap.b02')
  foreach ($dir in $cands) {
    if (-not $dir -or -not (Test-Path $dir -PathType Container)) { continue }
    $allOk = $true
    foreach ($rf in $reqFiles) {
      if (-not (Test-Path (Join-Path $dir $rf) -PathType Leaf)) {
        $allOk = $false
        break
      }
    }
    if ($allOk) { return (Resolve-Path $dir).Path }
  }
  return ''
}

function Find-CertPath([string]$Extension, [string]$ExplicitPath) {
  $fileName = "pipa_test_cert.$Extension"
  $cands = @()
  if ($ExplicitPath) { $cands += $ExplicitPath }
  if ($ArtifactsDir) {
    $cands += (Join-Path $ArtifactsDir $fileName)
    $cands += (Join-Path $ArtifactsDir "pipa-drivers-arm64\$fileName")
  }
  $cands += @(
    (Join-Path $woaRoot "artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $woaRoot "ci_artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $repoRoot "artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $repoRoot "ci_artifacts\pipa-drivers-arm64\$fileName"),
    (Join-Path $woaRoot "pipa-drivers-arm64\$fileName"),
    (Join-Path $root "pipa-drivers-arm64\$fileName"),
    (Join-Path $repoRoot $fileName),
    (Join-Path $woaRoot $fileName),
    (Join-Path $root $fileName)
  )
  return (Find-FirstExistingFile $cands)
}

function Ensure-PipaNativeHelpers {
  if (-not ('PipaReg' -as [type])) {
    Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PipaReg {
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegOpenKeyEx(UIntPtr h, string sub, int opt, int sam, out UIntPtr res);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegSetValueEx(UIntPtr h, string name, int r, int type, byte[] data, int len);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegEnumKeyEx(UIntPtr h, int idx, StringBuilder name, ref int len, IntPtr r, IntPtr cls, IntPtr clen, IntPtr ft);
  [DllImport("advapi32.dll")]
  static extern int RegCloseKey(UIntPtr h);
  [DllImport("advapi32.dll", SetLastError=true)]
  static extern bool OpenProcessToken(IntPtr p, int acc, out IntPtr t);
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern bool LookupPrivilegeValue(string s, string n, out long luid);
  [DllImport("advapi32.dll", SetLastError=true)]
  static extern bool AdjustTokenPrivileges(IntPtr t, bool d, ref TP n, int l, IntPtr p, IntPtr r);
  [DllImport("kernel32.dll")]
  static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")]
  static extern bool CloseHandle(IntPtr h);

  [StructLayout(LayoutKind.Sequential, Pack=4)]
  struct TP { public int Count; public long Luid; public int Attr; }

  public static void Priv(string n) {
    IntPtr t;
    if (!OpenProcessToken(GetCurrentProcess(), 0x28, out t)) return;
    try {
      TP tp = new TP();
      tp.Count = 1;
      tp.Attr = 2;
      if (LookupPrivilegeValue(null, n, out tp.Luid)) {
        AdjustTokenPrivileges(t, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
      }
    } finally {
      CloseHandle(t);
    }
  }

  public static string[] GetSubKeys(string sub) {
    List<string> list = new List<string>();
    UIntPtr h;
    int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4 /*REG_OPTION_BACKUP_RESTORE*/, 0x20019 /*KEY_READ*/, out h);
    if (rc != 0) return list.ToArray();
    try {
      for (int i = 0; ; i++) {
        StringBuilder sb = new StringBuilder(256);
        int len = sb.Capacity;
        int erc = RegEnumKeyEx(h, i, sb, ref len, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (erc == 259 /*ERROR_NO_MORE_ITEMS*/ || erc != 0) break;
        list.Add(sb.ToString());
      }
    } finally {
      RegCloseKey(h);
    }
    return list.ToArray();
  }

  public static int SetDword(string sub, string name, int val) {
    UIntPtr h;
    int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4 /*REG_OPTION_BACKUP_RESTORE*/, 0x20006 /*KEY_WRITE*/, out h);
    if (rc != 0) return rc;
    try {
      return RegSetValueEx(h, name, 0, 4, BitConverter.GetBytes(val), 4);
    } finally {
      RegCloseKey(h);
    }
  }
}
"@
  }

  if (-not ('PipaCert' -as [type])) {
    Add-Type @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class PipaCert {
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

function Set-AcpiDevicesReinstall([string[]]$DevIds) {
  [PipaReg]::Priv('SeRestorePrivilege')
  [PipaReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  $allDevKeys = [PipaReg]::GetSubKeys($acpiRoot)
  foreach ($id in $DevIds) {
    $devHex = if ($id -match '^QCOM([0-9A-Fa-f]{4})$') { $Matches[1] } else { '' }
    $matchedKeys = @($allDevKeys | Where-Object {
      ($_ -ieq $id) -or ($_ -like "*$id*") -or ($devHex -and ($_ -like "*VEN_QCOM&DEV_$devHex*"))
    })
    if ($matchedKeys.Count -eq 0) {
      Write-Host "Reinstall flag on $id : not yet enumerated in Enum\ACPI (will bind automatically)" -ForegroundColor Yellow
      continue
    }
    foreach ($dk in $matchedKeys) {
      $instances = [PipaReg]::GetSubKeys("$acpiRoot\$dk")
      if ($instances.Count -eq 0) {
        Write-Host "Reinstall flag on ACPI\${dk} : no instance subkey found" -ForegroundColor Yellow
        continue
      }
      foreach ($inst in $instances) {
        $rel = "ACPI\$dk\$inst"
        $rc = [PipaReg]::SetDword("$acpiRoot\$dk\$inst", 'ConfigFlags', 0x20)
        if ($rc -eq 0) {
          Write-Host "Reinstall flag on $rel : OK (ConfigFlags=0x20)" -ForegroundColor Green
        } else {
          Write-Host "Reinstall flag on $rel : FAILED rc=$rc" -ForegroundColor Red
        }
      }
    }
  }
}

function Import-OfflineCert([string]$CerPath) {
  $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($CerPath)
  $thumb = $cert.Thumbprint.ToUpperInvariant()
  $blob = [PipaCert]::SerializeCert($cert.RawData)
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
  Invoke-RegAddDword $cc 'AutoReboot' 0
  Invoke-RegAddDword $cc 'CrashDumpEnabled' 3
  Invoke-RegAddDword $cc 'DisplayParameters' 1
}

function Set-DisplayKeepOnOffline([int]$KeepOnValue) {
  foreach ($svc in @('qcpep', 'qcpep_8480')) {
    $paramKey = "HKLM\PIPA_SYS\ControlSet001\Services\$svc\Parameters"
    Invoke-RegAddDword $paramKey 'GpuDisplayKeepOn' $KeepOnValue
  }
  Write-Host "Set GpuDisplayKeepOn=$KeepOnValue under qcpep & qcpep_8480 Parameters" -ForegroundColor Cyan
}

function Copy-PipaGpuPayloadOffline([string]$WinDriveLetter) {
  $pipagpuDir = Find-DriverArtifactDir 'pipagpu'
  $pipagpuSys = if ($pipagpuDir) { Join-Path $pipagpuDir 'pipagpu.sys' } else { '' }
  if (-not $pipagpuSys -or -not (Test-Path $pipagpuSys -PathType Leaf)) {
    Fail 'pipagpu.sys not found. Download CI artifact pipa-drivers-arm64 (pipagpu\pipagpu.sys) or pass -NoPipaGpu.'
  }

  $zapDir = Find-GpuZapFwDir
  if (-not $zapDir) {
    Fail 'a650_zap.{mdt,b00,b01,b02} not found under staged_drivers\gpu_zap_fw or pipa_firmware\gpu. Run prepare_pipa_gpu_driver.py or pass -NoPipaGpu.'
  }

  $drvDst = "${WinDriveLetter}:\Windows\System32\drivers"
  New-Item -ItemType Directory -Force $drvDst | Out-Null
  Copy-Item -Path $pipagpuSys -Destination (Join-Path $drvDst 'pipagpu.sys') -Force
  foreach ($zf in @('a650_zap.mdt', 'a650_zap.b00', 'a650_zap.b01', 'a650_zap.b02')) {
    Copy-Item -Path (Join-Path $zapDir $zf) -Destination (Join-Path $drvDst $zf) -Force
  }
  Write-Host "Staged pipagpu.sys ($pipagpuDir) + a650_zap.{mdt,b00..b02} ($zapDir) -> Windows\System32\drivers\" -ForegroundColor Green
}

function Set-PipaGpuServiceOffline([int]$ForceGxOnVal) {
  $svcKey = 'HKLM\PIPA_SYS\ControlSet001\Services\pipagpu'
  Invoke-RegAddDword $svcKey 'Type' 1
  Invoke-RegAddDword $svcKey 'Start' 0
  Invoke-RegAddDword $svcKey 'ErrorControl' 1
  Invoke-RegAddExpandSz $svcKey 'ImagePath' '\SystemRoot\System32\drivers\pipagpu.sys'
  Invoke-RegAddDword $svcKey 'ForceGxOn' $ForceGxOnVal
  Write-Host "Registered boot-start Services\pipagpu (Start=0, ForceGxOn=$ForceGxOnVal)" -ForegroundColor Cyan
}

function Install-DumpGpuCmd([string]$WinDriveLetter) {
  $logsOutDir = "${WinDriveLetter}:\pipa-logs"
  New-Item -ItemType Directory -Force $logsOutDir | Out-Null
  $dumpGpuCmd = @(
    '@echo off',
    'if not exist C:\pipa-logs mkdir C:\pipa-logs',
    'echo ===== PIPA GPU DIAGNOSTICS %date% %time% ===== > C:\pipa-logs\gpu-last-run.txt',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\pipagpu" /s > C:\pipa-logs\gpu-pipagpu-reg.txt 2>&1',
    'sc query pipagpu > C:\pipa-logs\gpu-pipagpu-sc.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\qcpep_8480\Parameters" /s > C:\pipa-logs\gpu-pep-reg.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\QCDX" /s >> C:\pipa-logs\gpu-pep-reg.txt 2>&1',
    'pnputil /enum-devices /class Display /drivers > C:\pipa-logs\gpu-display-devices.txt 2>&1',
    'pnputil /enum-devices /problem > C:\pipa-logs\gpu-problem-devices.txt 2>&1',
    'pnputil /enum-devices /drivers > C:\pipa-logs\gpu-all-devices.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''Display'' or @Name=''DXGKrnl'' or @Name=''Microsoft-Windows-Kernel-PnP''] and (Level=1 or Level=2 or Level=3)]]" /c:80 /f:text > C:\pipa-logs\gpu-events.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''DXGKrnl'']]]" /c:50 /f:text > C:\pipa-logs\gpu-dxgkrnl-events.txt 2>&1',
    'dxdiag /t C:\pipa-logs\dxdiag.txt',
    'echo %date% %time% >> C:\pipa-logs\gpu-last-run.txt'
  ) -join "`r`n"
  Set-Content -Encoding ASCII (Join-Path $logsOutDir 'dump_gpu.cmd') ($dumpGpuCmd + "`r`n")
  Write-Host 'Installed upgraded C:\pipa-logs\dump_gpu.cmd' -ForegroundColor Green
}

function Invoke-DismAddDriver([string]$ImageRoot, [string]$TargetPath, [string]$Label) {
  Write-Host "`n### Add-Driver $Label ($TargetPath)" -ForegroundColor Cyan
  $isDir = Test-Path $TargetPath -PathType Container
  $out = if ($isDir) {
    & dism.exe /English /Image:"$ImageRoot" /Add-Driver /Driver:"$TargetPath" /Recurse /ForceUnsigned
  } else {
    & dism.exe /English /Image:"$ImageRoot" /Add-Driver /Driver:"$TargetPath" /ForceUnsigned
  }
  $rc = $LASTEXITCODE
  $out | Select-String -Pattern 'Installing|successfully|Error|error|failed|Found' | ForEach-Object { Write-Host $_ }
  if ($rc -ne 0) {
    $out | ForEach-Object { Write-Host $_ }
    Fail "DISM /Add-Driver failed for $Label (exit $rc)"
  }
}

function Find-WdkTool([string]$ToolName, [string]$ArchPattern) {
  $kitsRoots = @()
  $pf86 = ${env:ProgramFiles(x86)}
  if ($pf86) { $kitsRoots += (Join-Path $pf86 'Windows Kits\10\bin') }
  if ($env:ProgramFiles) { $kitsRoots += (Join-Path $env:ProgramFiles 'Windows Kits\10\bin') }
  foreach ($binDir in $kitsRoots) {
    if (-not (Test-Path $binDir)) { continue }
    $hit = Get-ChildItem $binDir -Recurse -File -Filter $ToolName -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -match $ArchPattern } | Sort-Object FullName | Select-Object -Last 1
    if ($hit) { return $hit.FullName }
    $anyHit = Get-ChildItem $binDir -Recurse -File -Filter $ToolName -ErrorAction SilentlyContinue |
      Sort-Object FullName | Select-Object -Last 1
    if ($anyHit) { return $anyHit.FullName }
  }
  return ''
}

try {
  Ensure-PipaNativeHelpers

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

  # Preserve existing tablet pipa-logs before modifying anything
  Copy-Item "${W}:\pipa-logs" (Join-Path $root "pipa_logs_$stamp") -Recurse -Force -ErrorAction SilentlyContinue

  # 1. Full System32\config snapshot (hives + .LOG1/.LOG2 + TxR) so RUN_PHASE5_UNDO2.bat stays consistent
  $cfg = "${W}:\Windows\System32\config"
  $bk = Join-Path $root "config_snapshot_$stamp"
  New-Item -ItemType Directory -Force $bk | Out-Null
  & robocopy.exe $cfg $bk /MIR /B /R:1 /W:1 /NFL /NDL /NP | Out-Null
  if ($LASTEXITCODE -ge 8) { Fail "robocopy registry snapshot failed (exit $LASTEXITCODE)" }
  Write-Host "Snapshot: $bk ($((Get-ChildItem $bk -Recurse -Force | Measure-Object Length -Sum).Sum) bytes)"
  Set-Content (Join-Path $root 'LAST_CONFIG_SNAPSHOT.txt') $bk

  $cerPath = Find-CertPath 'cer' $CertCer
  $pfxPath = Find-CertPath 'pfx' $CertPfx

  if ($Stage -eq 'Deps') {
    Write-Host "`n=== Phase 11 Stage 3: GPU _DEP Drivers + qcpep8250 + ktz8866 ===" -ForegroundColor Cyan

    $batchFile = Join-Path $root 'batch_gpu_deps.txt'
    if (-not (Test-Path $batchFile)) { Fail "Missing $batchFile" }
    $depList = @(Get-Content $batchFile | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    if ($depList.Count -eq 0) { Fail 'batch_gpu_deps.txt is empty' }

    $stagedDepsRoot = Find-StagedSubDir 'gpu_deps_pipa'
    $konaDriversRoot = Find-FirstExistingDir @(
      (Join-Path $woaRoot 'kona_bsp\Drivers'),
      (Join-Path $root 'kona_bsp\Drivers')
    )
    if (-not $stagedDepsRoot -and -not $konaDriversRoot) {
      Fail 'Neither staged_drivers\gpu_deps_pipa nor kona_bsp\Drivers was found. Run prepare_pipa_gpu_driver.py first.'
    }

    $qcpepDir = Find-DriverArtifactDir 'qcpep8250'
    $ktzDir = Find-DriverArtifactDir 'ktz8866'
    if (-not $qcpepDir -or -not (Test-Path (Join-Path $qcpepDir 'qcpep8250.inf'))) {
      Fail 'Signed qcpep8250 package not found. Download CI artifact pipa-drivers-arm64 first.'
    }
    if (-not $ktzDir -or -not (Test-Path (Join-Path $ktzDir 'ktz8866.inf'))) {
      Fail 'Signed ktz8866 package not found. Download CI artifact pipa-drivers-arm64 first.'
    }

    # Import pipa_test_cert.cer offline (so qcpep8250, ktz8866 & pipagpu load at boot) and install dump_gpu.cmd autorun
    Install-DumpGpuCmd $W
    Mount-OfflineHive 'PIPA_SW' "$cfg\SOFTWARE"
    if ($cerPath) {
      Import-OfflineCert $cerPath
    } else {
      Write-Host 'WARNING: pipa_test_cert.cer not found; ensure test cert is already trusted in offline SOFTWARE hive.' -ForegroundColor Yellow
    }
    Invoke-RegAddSz 'HKLM\PIPA_SW\Microsoft\Windows\CurrentVersion\Run' 'PipaGpuLogs' 'cmd /c C:\pipa-logs\dump_gpu.cmd'
    Dismount-OfflineHive 'PIPA_SW'

    # Inject Phase 3 _DEP Kona driver packages
    foreach ($rel in $depList) {
      $dir = ''
      if ($stagedDepsRoot -and (Test-Path (Join-Path $stagedDepsRoot $rel))) {
        $dir = Join-Path $stagedDepsRoot $rel
      } elseif ($konaDriversRoot -and (Test-Path (Join-Path $konaDriversRoot $rel))) {
        $dir = Join-Path $konaDriversRoot $rel
      } else {
        Fail "Missing _DEP driver folder: $rel"
      }
      Invoke-DismAddDriver "${W}:\" $dir $rel
    }

    # Inject signed qcpep8250 and ktz8866
    Invoke-DismAddDriver "${W}:\" $qcpepDir 'qcpep8250'
    Invoke-DismAddDriver "${W}:\" $ktzDir 'ktz8866'

    if (-not $NoPipaGpu) {
      Copy-PipaGpuPayloadOffline $W
    } else {
      Write-Host 'NOTE: -NoPipaGpu specified; skipping pipagpu.sys + a650_zap.* staging.' -ForegroundColor Yellow
    }

    # Configure CrashControl, GpuDisplayKeepOn, optional pipagpu service, and ConfigFlags=0x20 re-enumeration
    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Set-CrashControlOffline
    Set-DisplayKeepOnOffline $DisplayKeepOn
    if (-not $NoPipaGpu) {
      Set-PipaGpuServiceOffline $ForceGxOn
    }
    Set-AcpiDevicesReinstall @('QCOM2576', 'QCOM258C', 'QCOM251B', 'QCOM2509', 'QCOM259B', 'QCOM2519', 'PIPA8866')
    Dismount-OfflineHive 'PIPA_SYS'
  }
  elseif ($Stage -eq 'Gpu') {
    Write-Host "`n=== Phase 11 Stage 4/5: qcdx8250_pipa GPU Stack (DisplayKeepOn=$DisplayKeepOn, ForceGxOn=$ForceGxOn) ===" -ForegroundColor Cyan

    $qcdxDir = Find-StagedSubDir 'qcdx8250_pipa'
    if (-not $qcdxDir) {
      Fail 'staged_drivers\qcdx8250_pipa not found. Run prepare_pipa_gpu_driver.py first.'
    }
    $qcdxInf = Join-Path $qcdxDir 'qcdx8250.inf'
    $qcdxCat = Join-Path $qcdxDir 'qcdx8250.cat'
    $resignScript = Join-Path $qcdxDir 'resign_qcdx8250_win.ps1'
    $handoffReg = Join-Path $qcdxDir 'pipa_panel_gop_handoff.reg'
    foreach ($req in @($qcdxInf, $qcdxCat, (Join-Path $qcdxDir 'qcdxkmsuc8250.mbn'), (Join-Path $qcdxDir 'qcvss8250.mbn'))) {
      if (-not (Test-Path $req)) { Fail "Missing required GPU package file: $req" }
    }
    if (-not $cerPath) {
      Fail 'pipa_test_cert.cer not found. Download CI artifact pipa-drivers-arm64 (contains pipa_test_cert.cer & .pfx) or pass -CertCer.'
    }

    # Verify qcdx8250.cat has been regenerated & re-signed after Xiaomi .mbn replacement
    $cerObj = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($cerPath)
    $catSig = Get-AuthenticodeSignature $qcdxCat
    $needsResign = $false
    if (-not $catSig.SignerCertificate) {
      $needsResign = $true
    } elseif ($catSig.SignerCertificate.Subject -match 'Microsoft|Qualcomm') {
      $needsResign = $true
    } elseif ($catSig.SignerCertificate.Thumbprint -ne $cerObj.Thumbprint) {
      Write-Host "Catalog signer thumbprint ($($catSig.SignerCertificate.Thumbprint)) != pipa_test_cert.cer ($($cerObj.Thumbprint)); re-signing." -ForegroundColor Yellow
      $needsResign = $true
    }

    if ($needsResign) {
      Write-Host 'qcdx8250.cat still has original/mismatched catalog signature; checking for WDK to run resign_qcdx8250_win.ps1...' -ForegroundColor Yellow
      $inf2catExe = Find-WdkTool 'Inf2Cat.exe' '\\x86\\'
      $signtoolExe = Find-WdkTool 'signtool.exe' '\\x64\\'
      if (-not $inf2catExe -or -not $signtoolExe -or -not (Test-Path $resignScript) -or -not $pfxPath) {
        Fail "qcdx8250.cat is NOT re-signed and WDK/resign prerequisites were not found. Install Windows WDK and run $resignScript with pipa_test_cert.pfx first."
      }
      & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $resignScript -CertPfx $pfxPath -DriverDir $qcdxDir
      if ($LASTEXITCODE -ne 0) { Fail "resign_qcdx8250_win.ps1 failed (exit $LASTEXITCODE)" }
      $catSig = Get-AuthenticodeSignature $qcdxCat
      if (-not $catSig.SignerCertificate -or ($catSig.SignerCertificate.Subject -match 'Microsoft|Qualcomm')) {
        Fail 'qcdx8250.cat re-signing check still failed after running resign_qcdx8250_win.ps1'
      }
    } else {
      Write-Host "Verified re-signed qcdx8250.cat (Thumbprint=$($catSig.SignerCertificate.Thumbprint))" -ForegroundColor Green
    }

    # Import pipa_test_cert.cer into offline ROOT/AuthRoot/TrustedPublisher and install dump_gpu.cmd autorun
    Install-DumpGpuCmd $W

    Mount-OfflineHive 'PIPA_SW' "$cfg\SOFTWARE"
    Import-OfflineCert $cerPath
    Invoke-RegAddSz 'HKLM\PIPA_SW\Microsoft\Windows\CurrentVersion\Run' 'PipaGpuLogs' 'cmd /c C:\pipa-logs\dump_gpu.cmd'
    Dismount-OfflineHive 'PIPA_SW'
    Write-Host 'Installed C:\pipa-logs\dump_gpu.cmd autorun and offline certificate trust' -ForegroundColor Green

    if (-not $NoPipaGpu) {
      Copy-PipaGpuPayloadOffline $W
    } else {
      Write-Host 'NOTE: -NoPipaGpu specified; skipping pipagpu.sys + a650_zap.* staging.' -ForegroundColor Yellow
    }

    # Configure CrashControl, panel/GOP handoff registry, GpuDisplayKeepOn, optional pipagpu service, and QCOM253A reinstall
    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Set-CrashControlOffline

    if (Test-Path $handoffReg) {
      $tmpReg = Join-Path $env:TEMP "pipa_panel_gop_handoff_offline_$stamp.reg"
      try {
        $regText = [IO.File]::ReadAllText($handoffReg)
        $offlineText = $regText -replace 'HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet\\', 'HKEY_LOCAL_MACHINE\PIPA_SYS\ControlSet001\'
        [IO.File]::WriteAllText($tmpReg, $offlineText, [System.Text.Encoding]::ASCII)
        & reg.exe import $tmpReg | Out-Null
        if ($LASTEXITCODE -ne 0) { Fail "reg import failed on $handoffReg (exit $LASTEXITCODE)" }
        Write-Host "Imported $handoffReg into offline PIPA_SYS" -ForegroundColor Green
      } finally {
        if (Test-Path $tmpReg) { Remove-Item $tmpReg -Force -ErrorAction SilentlyContinue }
      }
    }

    Set-DisplayKeepOnOffline $DisplayKeepOn
    if (-not $NoPipaGpu) {
      Set-PipaGpuServiceOffline $ForceGxOn
    }
    Set-AcpiDevicesReinstall @('QCOM253A')
    Dismount-OfflineHive 'PIPA_SYS'

    # Inject staged qcdx8250_pipa INF
    Invoke-DismAddDriver "${W}:\" $qcdxInf 'qcdx8250_pipa'
  }

  & dism.exe /English /Image:"${W}:\" /Get-Drivers /Format:Table |
    Out-File (Join-Path $logsDir "drivers_after_${Stage}_$stamp.txt")

  Write-Host "`nPHASE 11 ($Stage) DONE. Hive backup: $bk" -ForegroundColor Green
  Write-Host 'Remember: Use fastboot boot (never flash) and check WinDbg / C:\pipa-logs.' -ForegroundColor Cyan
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

Read-Host 'Press Enter to close'
