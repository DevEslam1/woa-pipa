# Phase 12: Offline deployment, genpass.inf cleanup, and diagnostics for Type-C & Battery on Xiaomi Pad 6 (pipa).
# Runs while the tablet is in UEFI Mass Storage mode (hold Vol Down at Silicium screen or AutoMassStorageDxe).
# Uses pipa_disk_lib.ps1 for dynamic 128 GB / 256 GB / 512 GB 4K-sector GPT discovery, full System32\config
# hive snapshot, offline ROOT/AuthRoot/TrustedPublisher cert import, genpass cleanup on QCOM257D/QCOM250D,
# safe UsbTypecKeepOn=1 / EnableFastChargePump=0 defaults, and guaranteed reg unload + access-path cleanup.
param(
  [ValidateSet('StageAll', 'DepsOnly', 'CustomOnly', 'CleanupGenpass', 'Dump')]
  [string]$Mode = 'StageAll',
  [ValidateSet('pipafg', 'kona', 'both')]
  [string]$BatteryDriver = 'pipafg',
  [ValidateSet(0, 1)]
  [int]$UsbTypecKeepOn = 1,
  [ValidateSet(0, 1)]
  [int]$EnableFastChargePump = 0,
  [string]$WorkspaceRoot = '',
  [string]$KonaBspDir = '',
  [string]$DriverDir = '',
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
  Start-Transcript -Path (Join-Path $logsDir "phase12_${Mode}_$stamp.log") -Force | Out-Null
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

function Find-KonaBspRoot {
  $cands = @()
  if ($KonaBspDir) {
    $cands += $KonaBspDir
    $parent = Split-Path $KonaBspDir -Parent
    if ($parent) { $cands += $parent }
  }
  $cands += @(
    (Join-Path $woaRoot 'kona_bsp'),
    (Join-Path $repoRoot 'kona_bsp'),
    (Join-Path $root 'kona_bsp')
  )
  foreach ($c in $cands) {
    if ($c -and (Test-Path (Join-Path $c 'Drivers') -PathType Container)) {
      return (Resolve-Path $c).Path
    }
  }
  return ''
}

function Find-DriverArtifactDir([string]$PkgName) {
  $cands = @()
  if ($DriverDir) {
    $cands += (Join-Path $DriverDir $PkgName)
    $cands += (Join-Path $DriverDir "pipa-drivers-arm64\$PkgName")
  }
  $cands += @(
    (Join-Path $woaRoot "artifacts\pipa-drivers-arm64\$PkgName"),
    (Join-Path $repoRoot "artifacts\pipa-drivers-arm64\$PkgName"),
    (Join-Path $woaRoot "pipa-drivers-arm64\$PkgName"),
    (Join-Path $root "pipa-drivers-arm64\$PkgName"),
    (Join-Path $woaRoot $PkgName),
    (Join-Path $root $PkgName)
  )
  return (Find-FirstExistingDir $cands)
}

function Find-CertPath {
  $fileName = 'pipa_test_cert.cer'
  $cands = @()
  if ($CertCer) { $cands += $CertCer }
  if ($DriverDir) {
    $cands += (Join-Path $DriverDir $fileName)
    $cands += (Join-Path $DriverDir "pipa-drivers-arm64\$fileName")
  }
  $cands += @(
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

function Ensure-PipaTypecNativeHelpers {
  if (-not ('PipaTypecReg' -as [type])) {
    Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PipaTypecReg {
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegOpenKeyEx(UIntPtr h, string sub, int opt, int sam, out UIntPtr res);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegCreateKeyEx(UIntPtr h, string sub, int r, string cls, int opt, int sam, IntPtr sa, out UIntPtr res, out int disp);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegQueryValueEx(UIntPtr h, string name, IntPtr r, out int type, byte[] data, ref int len);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegSetValueEx(UIntPtr h, string name, int r, int type, byte[] data, int len);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegDeleteValue(UIntPtr h, string name);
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

  public static string GetString(string sub, string name) {
    UIntPtr h;
    int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4, 0x20019, out h);
    if (rc != 0) return null;
    try {
      int type = 0;
      int len = 0;
      int qrc = RegQueryValueEx(h, name, IntPtr.Zero, out type, null, ref len);
      if (qrc != 0 || len <= 0) return null;
      byte[] buf = new byte[len];
      qrc = RegQueryValueEx(h, name, IntPtr.Zero, out type, buf, ref len);
      if (qrc != 0) return null;
      if (type == 1 || type == 2) {
        return Encoding.Unicode.GetString(buf, 0, len).TrimEnd('\0');
      }
      return null;
    } finally {
      RegCloseKey(h);
    }
  }

  public static int GetDword(string sub, string name, int fallbackVal) {
    UIntPtr h;
    int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4, 0x20019, out h);
    if (rc != 0) return fallbackVal;
    try {
      int type = 0;
      int len = 4;
      byte[] buf = new byte[4];
      int qrc = RegQueryValueEx(h, name, IntPtr.Zero, out type, buf, ref len);
      if (qrc != 0 || type != 4 || len < 4) return fallbackVal;
      return BitConverter.ToInt32(buf, 0);
    } finally {
      RegCloseKey(h);
    }
  }

  public static int SetDword(string sub, string name, int val) {
    UIntPtr h;
    int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4, 0x20006 /*KEY_WRITE*/, out h);
    if (rc != 0) return rc;
    try {
      return RegSetValueEx(h, name, 0, 4, BitConverter.GetBytes(val), 4);
    } finally {
      RegCloseKey(h);
    }
  }

  public static int CreateSetDword(string sub, string name, int val) {
    UIntPtr h;
    int disp;
    int rc = RegCreateKeyEx(new UIntPtr(0x80000002u), sub, 0, null, 4 /*REG_OPTION_BACKUP_RESTORE*/, 0x20006 /*KEY_WRITE*/, IntPtr.Zero, out h, out disp);
    if (rc != 0) return rc;
    try {
      return RegSetValueEx(h, name, 0, 4, BitConverter.GetBytes(val), 4);
    } finally {
      RegCloseKey(h);
    }
  }

  public static int DeleteValue(string sub, string name) {
    UIntPtr h;
    int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4, 0x20006 /*KEY_WRITE*/, out h);
    if (rc != 0) return rc;
    try {
      int drc = RegDeleteValue(h, name);
      return (drc == 2 /*ERROR_FILE_NOT_FOUND*/) ? 0 : drc;
    } finally {
      RegCloseKey(h);
    }
  }
}
"@
  }

  if (-not ('PipaTypecCert' -as [type])) {
    Add-Type @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class PipaTypecCert {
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

function Get-MatchedAcpiKeys([string]$AcpiRoot, [string]$DevId) {
  $allDevKeys = [PipaTypecReg]::GetSubKeys($AcpiRoot)
  $devHex = if ($DevId -match '^QCOM([0-9A-Fa-f]{4})$') { $Matches[1] } else { '' }
  return @($allDevKeys | Where-Object {
    ($_ -ieq $DevId) -or ($_ -like "*$DevId*") -or ($devHex -and ($_ -like "*VEN_QCOM&DEV_$devHex*"))
  })
}

function Set-AcpiDevicesReinstall([string[]]$DevIds) {
  [PipaTypecReg]::Priv('SeRestorePrivilege')
  [PipaTypecReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  foreach ($id in $DevIds) {
    $matchedKeys = Get-MatchedAcpiKeys $acpiRoot $id
    if ($matchedKeys.Count -eq 0) {
      Write-Host "Reinstall flag on $id : not yet enumerated in Enum\ACPI (will bind automatically)" -ForegroundColor Yellow
      continue
    }
    foreach ($dk in $matchedKeys) {
      $instances = [PipaTypecReg]::GetSubKeys("$acpiRoot\$dk")
      if ($instances.Count -eq 0) {
        Write-Host "Reinstall flag on ACPI\${dk} : no instance subkey found" -ForegroundColor Yellow
        continue
      }
      foreach ($inst in $instances) {
        $rel = "ACPI\$dk\$inst"
        $rc = [PipaTypecReg]::SetDword("$acpiRoot\$dk\$inst", 'ConfigFlags', 0x20)
        if ($rc -eq 0) {
          Write-Host "Reinstall flag on $rel : OK (ConfigFlags=0x20)" -ForegroundColor Green
        } else {
          Write-Host "Reinstall flag on $rel : FAILED rc=$rc" -ForegroundColor Red
        }
      }
    }
  }
}

function Clear-GenpassMisbindingOffline([switch]$ReadOnlyInspect) {
  [PipaTypecReg]::Priv('SeRestorePrivilege')
  [PipaTypecReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  $targets = @(
    @{ Id = 'QCOM257D'; Label = 'UCP0 (USB Type-C Port Manager -> qcusbctcpm8250.inf)' },
    @{ Id = 'QCOM250D'; Label = 'TLMM (System Manager GPIO -> qcgpio8250.inf)' }
  )

  Write-Host "`n--- Inspecting Enum\ACPI for genpass.inf / NULL-driver misbinding ---" -ForegroundColor Cyan
  foreach ($t in $targets) {
    $id = $t.Id
    $matched = Get-MatchedAcpiKeys $acpiRoot $id
    if ($matched.Count -eq 0) {
      Write-Host "${id} ($($t.Label)): not yet enumerated in Enum\ACPI" -ForegroundColor Yellow
      continue
    }
    foreach ($dk in $matched) {
      $instances = [PipaTypecReg]::GetSubKeys("$acpiRoot\$dk")
      foreach ($inst in $instances) {
        $sub = "$acpiRoot\$dk\$inst"
        $svc = [PipaTypecReg]::GetString($sub, 'Service')
        $drv = [PipaTypecReg]::GetString($sub, 'Driver')
        $cls = [PipaTypecReg]::GetString($sub, 'Class')
        $mfg = [PipaTypecReg]::GetString($sub, 'Mfg')
        $desc = [PipaTypecReg]::GetString($sub, 'DeviceDesc')
        $cfg = [PipaTypecReg]::GetDword($sub, 'ConfigFlags', -1)

        $svcDisp = if ($null -eq $svc -or $svc -eq '') { '<NULL>' } else { $svc }
        $drvDisp = if ($null -eq $drv -or $drv -eq '') { '<NONE>' } else { $drv }
        $cfgDisp = if ($cfg -lt 0) { '<UNSET>' } else { ('0x{0:X}' -f $cfg) }
        Write-Host ("ACPI\{0}\{1}: Service={2} Driver={3} Class={4} ConfigFlags={5}" -f $dk, $inst, $svcDisp, $drvDisp, $cls, $cfgDisp)

        $isGenpass = ($svc -ieq 'genpass') -or ($drv -match 'genpass') -or ($desc -match 'genpass') -or ($mfg -match 'genpass')
        $isNullTrap = ([string]::IsNullOrEmpty($svc) -and ($cfg -eq 0 -or $cfg -eq -1))
        if ($ReadOnlyInspect) { continue }

        if ($isGenpass -or $isNullTrap) {
          $reason = if ($isGenpass) { 'genpass.inf misbinding' } else { 'NULL driver (ConfigFlags=0)' }
          Write-Host "  -> Clearing $reason on ACPI\${dk}\${inst}..." -ForegroundColor Yellow
          foreach ($valName in @('Service', 'Driver', 'Class', 'ClassGUID', 'Mfg', 'DeviceDesc')) {
            $drc = [PipaTypecReg]::DeleteValue($sub, $valName)
            if ($drc -ne 0) {
              Write-Host "     WARNING: DeleteValue($valName) rc=$drc" -ForegroundColor Yellow
            }
          }
          $src = [PipaTypecReg]::SetDword($sub, 'ConfigFlags', 0x20)
          if ($src -ne 0) { Fail "Failed setting ConfigFlags=0x20 on ACPI\${dk}\${inst} (rc=$src)" }
          Write-Host "  -> Cleared Service/Driver/Class & set ConfigFlags=0x20 for PnP rebind ($($t.Label))" -ForegroundColor Green
        } else {
          $src = [PipaTypecReg]::SetDword($sub, 'ConfigFlags', 0x20)
          if ($src -eq 0) {
            Write-Host "  -> Already bound to '$svc'; flagged ConfigFlags=0x20 for driver refresh" -ForegroundColor Green
          }
        }
      }
    }
  }
}

function Import-OfflineCert([string]$CerPath) {
  $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($CerPath)
  $thumb = $cert.Thumbprint.ToUpperInvariant()
  $blob = [PipaTypecCert]::SerializeCert($cert.RawData)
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

function Set-TypecBatteryRegistryOffline([int]$TypecKeepOnVal, [int]$FastChargeVal, [string]$BattDriver = 'pipafg') {
  $disableBattChild = if ($BattDriver -eq 'kona') { 1 } else { 0 }
  Invoke-RegAddDword 'HKLM\PIPA_SYS\ControlSet001\Control\USB' 'OsDefaultRoleSwitchMode' 1
  foreach ($svc in @('qcpep', 'qcpep_8480')) {
    Invoke-RegAddDword "HKLM\PIPA_SYS\ControlSet001\Services\$svc\Parameters" 'UsbTypecKeepOn' $TypecKeepOnVal
  }
  Invoke-RegAddDword 'HKLM\PIPA_SYS\ControlSet001\Services\pipabatt\Parameters' 'EnableFastChargePump' $FastChargeVal
  Invoke-RegAddDword 'HKLM\PIPA_SYS\ControlSet001\Services\pipapwr\Parameters' 'DisableBatteryChild' $disableBattChild

  # Also sync any already-enumerated ACPI\PIPA2597 and ACPI\PIPA6390 instance Device Parameters (WDF PLUGPLAY_REGKEY_DEVICE)
  [PipaTypecReg]::Priv('SeRestorePrivilege')
  [PipaTypecReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  foreach ($dk in (Get-MatchedAcpiKeys $acpiRoot 'PIPA2597')) {
    foreach ($inst in ([PipaTypecReg]::GetSubKeys("$acpiRoot\$dk"))) {
      $dp = "$acpiRoot\$dk\$inst\Device Parameters"
      $rc = [PipaTypecReg]::CreateSetDword($dp, 'EnableFastChargePump', $FastChargeVal)
      if ($rc -eq 0) {
        Write-Host "Set $dp\EnableFastChargePump=$FastChargeVal" -ForegroundColor Green
      }
    }
  }
  foreach ($dk in (Get-MatchedAcpiKeys $acpiRoot 'PIPA6390')) {
    foreach ($inst in ([PipaTypecReg]::GetSubKeys("$acpiRoot\$dk"))) {
      $dp = "$acpiRoot\$dk\$inst\Device Parameters"
      $rc = [PipaTypecReg]::CreateSetDword($dp, 'DisableBatteryChild', $disableBattChild)
      if ($rc -eq 0) {
        Write-Host "Set $dp\DisableBatteryChild=$disableBattChild" -ForegroundColor Green
      }
    }
  }
  Write-Host "Configured offline defaults: BatteryDriver=$BattDriver (DisableBatteryChild=$disableBattChild), UsbTypecKeepOn=$TypecKeepOnVal, EnableFastChargePump=$FastChargeVal" -ForegroundColor Cyan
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

function Install-DumpTypecBatteryCmd([string]$WinDriveLetter) {
  $checkDir = "${WinDriveLetter}:\woa_pipa_check"
  New-Item -ItemType Directory -Force $checkDir | Out-Null
  $cmdLines = @(
    '@echo off',
    'if not exist C:\woa_pipa_check mkdir C:\woa_pipa_check',
    'echo ===== PIPA TYPE-C & BATTERY DIAGNOSTICS %date% %time% ===== > C:\woa_pipa_check\last_run.txt',
    'echo --- Win32_Battery (WMIC + CIM) ---',
    'wmic path Win32_Battery get /format:list > C:\woa_pipa_check\win32_battery.txt 2>&1',
    'powershell -NoProfile -Command "Get-CimInstance -ClassName Win32_Battery | Format-List *" >> C:\woa_pipa_check\win32_battery.txt 2>&1',
    'powercfg /batteryreport /output C:\woa_pipa_check\battery_report.html > C:\woa_pipa_check\powercfg_battery.txt 2>&1',
    'echo --- PnP Device Status & Error Codes ---',
    'pnputil /enum-devices /problem > C:\woa_pipa_check\problem_devices.txt 2>&1',
    'pnputil /enum-devices /class Battery /drivers > C:\woa_pipa_check\pnp_battery.txt 2>&1',
    'pnputil /enum-devices /class USBDevice /drivers > C:\woa_pipa_check\pnp_usbdevice.txt 2>&1',
    'pnputil /enum-devices /class USB /drivers > C:\woa_pipa_check\pnp_usb.txt 2>&1',
    'pnputil /enum-devices /class System /drivers > C:\woa_pipa_check\pnp_system.txt 2>&1',
    'pnputil /enum-devices /drivers > C:\woa_pipa_check\all_drivers.txt 2>&1',
    'echo --- pipausbc / pipabatt / Enum Registry Telemetry ---',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\FSA04480" /s > C:\woa_pipa_check\reg_pipausbc.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\PIPA5169" /s >> C:\woa_pipa_check\reg_pipausbc.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\PIPA2597" /s > C:\woa_pipa_check\reg_pipabatt.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM257D" /s > C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM250D" /s >> C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2582" /s >> C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2531" /s >> C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM252D" /s >> C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM257F" /s >> C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2597" /s >> C:\woa_pipa_check\reg_typec_enum.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\PIPA\PM8150B_BATT" /s > C:\woa_pipa_check\reg_services.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\qcpep_8480\Parameters" /s >> C:\woa_pipa_check\reg_services.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\pipausbc" /s >> C:\woa_pipa_check\reg_services.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\pipabatt" /s >> C:\woa_pipa_check\reg_services.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\pipafg" /s >> C:\woa_pipa_check\reg_services.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\pipapwr" /s >> C:\woa_pipa_check\reg_services.txt 2>&1',
    'echo --- Driver Service States & KMDF / Kernel-PnP Logs ---',
    '(for %%S in (qcpep_8480 qci2c qcgpio qcadc qcpmictcc qcusbctcpm qcbattmngr qcbattminiclass qcfgbcl pipausbc pipabatt pipafg pipapwr) do @sc query %%S) > C:\woa_pipa_check\services_status.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''Microsoft-Windows-Kernel-PnP''] and (Level=1 or Level=2 or Level=3)]]" /c:50 /f:text > C:\woa_pipa_check\kmdf_pnp_events.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''Microsoft-Windows-DriverFrameworks-KernelMode'']]]" /c:50 /f:text >> C:\woa_pipa_check\kmdf_pnp_events.txt 2>&1',
    'dir /b C:\Windows\System32\LogFiles\WDF > C:\woa_pipa_check\wdf_logs.txt 2>&1',
    'if exist C:\Windows\System32\LogFiles\WDF\*.etl copy /y C:\Windows\System32\LogFiles\WDF\*.etl C:\woa_pipa_check\ >> C:\woa_pipa_check\wdf_logs.txt 2>&1',
    'echo %date% %time% >> C:\woa_pipa_check\last_run.txt',
    'echo Done. Check C:\woa_pipa_check\win32_battery.txt, problem_devices.txt, reg_pipausbc.txt, reg_pipabatt.txt, kmdf_pnp_events.txt'
  ) -join "`r`n"
  $cmdPath = Join-Path $checkDir 'dump_typec_battery.cmd'
  Set-Content -Encoding ASCII $cmdPath ($cmdLines + "`r`n")
  Write-Host "Wrote C:\woa_pipa_check\dump_typec_battery.cmd" -ForegroundColor Green
}

function Dump-OfflineEnumTelemetry([string]$WinDriveLetter) {
  [PipaTypecReg]::Priv('SeRestorePrivilege')
  [PipaTypecReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'

  foreach ($dev in @('FSA04480', 'PIPA5169')) {
    foreach ($dk in (Get-MatchedAcpiKeys $acpiRoot $dev)) {
      foreach ($inst in ([PipaTypecReg]::GetSubKeys("$acpiRoot\$dk"))) {
        $dp = "$acpiRoot\$dk\$inst\Device Parameters"
        $kind = [PipaTypecReg]::GetString($dp, 'UsbCChipKind')
        $cid = [PipaTypecReg]::GetDword($dp, 'UsbCChipId', -1)
        $mode = [PipaTypecReg]::GetDword($dp, 'UsbCMode', -1)
        Write-Host ("pipausbc ACPI\{0}\{1}: Kind={2} ChipId=0x{3:X} Mode={4}" -f $dk, $inst, $kind, $cid, $mode) -ForegroundColor Cyan
      }
    }
  }

  foreach ($dk in (Get-MatchedAcpiKeys $acpiRoot 'PIPA2597')) {
    foreach ($inst in ([PipaTypecReg]::GetSubKeys("$acpiRoot\$dk"))) {
      $dp = "$acpiRoot\$dk\$inst\Device Parameters"
      $cname = [PipaTypecReg]::GetString($dp, 'ChgChipName')
      $cid = [PipaTypecReg]::GetDword($dp, 'ChgChipId', -1)
      $pump = [PipaTypecReg]::GetDword($dp, 'ChgPumpEnabled', -1)
      $vbus = [PipaTypecReg]::GetDword($dp, 'BattVbusMv', -1)
      $vbat = [PipaTypecReg]::GetDword($dp, 'BattVbatMv', -1)
      $faults = [PipaTypecReg]::GetDword($dp, 'ChgFaultFlags', -1)
      Write-Host ("pipabatt ACPI\{0}\{1}: Chip={2} (0x{3:X}) Pump={4} VBUS={5}mV VBAT={6}mV Faults=0x{7:X}" -f $dk, $inst, $cname, $cid, $pump, $vbus, $vbat, $faults) -ForegroundColor Cyan
    }
  }

  $outCopy = Join-Path $logsDir "tablet_typec_batt_$stamp"
  if (Test-Path "${WinDriveLetter}:\woa_pipa_check") {
    New-Item -ItemType Directory -Force $outCopy | Out-Null
    Copy-Item "${WinDriveLetter}:\woa_pipa_check\*" $outCopy -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "Copied C:\woa_pipa_check\* -> $outCopy" -ForegroundColor Green
  } else {
    Write-Host 'No C:\woa_pipa_check output on tablet yet (boot Windows and run C:\woa_pipa_check\dump_typec_battery.cmd).' -ForegroundColor Yellow
  }
}

try {
  Ensure-PipaTypecNativeHelpers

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

  $needKona = ($Mode -in @('StageAll', 'DepsOnly'))
  $needCustom = ($Mode -in @('StageAll', 'CustomOnly'))
  $needGenpass = ($Mode -in @('StageAll', 'DepsOnly', 'CleanupGenpass'))

  if ($needKona) {
    $batchFile = Join-Path $root 'batch_typec_battery.txt'
    if (-not (Test-Path $batchFile)) { Fail "Missing $batchFile" }
    $infList = @(Get-Content $batchFile | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    if ($infList.Count -eq 0) { Fail 'batch_typec_battery.txt is empty' }

    $konaDupBatteryInfs = @('qcbattmngr8250.inf', 'qcbattminiclass8250.inf')
    if ($BatteryDriver -eq 'pipafg') {
      $filteredInfList = @()
      foreach ($rel in $infList) {
        $leaf = [System.IO.Path]::GetFileName($rel).ToLowerInvariant()
        if ($leaf -in $konaDupBatteryInfs) {
          Write-Host "Skipping Kona battery INF ($rel) because -BatteryDriver is 'pipafg' (prevents duplicate Windows batteries)." -ForegroundColor DarkGray
          continue
        }
        $filteredInfList += $rel
      }
      $infList = $filteredInfList
    } elseif ($BatteryDriver -eq 'both') {
      Write-Host "WARNING: -BatteryDriver both stages both pipafg and Kona qcbattmngr/qcbattminiclass; Windows may report two battery devices." -ForegroundColor Yellow
    }

    $konaRoot = Find-KonaBspRoot
    if (-not $konaRoot) {
      Fail 'kona_bsp directory not found (must contain Drivers\ and Extensions\). Pass -KonaBspDir <path>.'
    }
    $resolvedInfs = @()
    foreach ($rel in $infList) {
      $infPath = Join-Path $konaRoot $rel
      if (-not (Test-Path $infPath -PathType Leaf)) {
        Fail "Missing Kona BSP INF: $infPath"
      }
      $resolvedInfs += [pscustomobject]@{ Rel = $rel; FullPath = $infPath }
    }
    foreach ($item in $resolvedInfs) {
      Invoke-DismAddDriver "${W}:\" $item.FullPath $item.Rel
    }
  }

  if ($needCustom) {
    $cerPath = Find-CertPath
    if (-not $cerPath) {
      Fail 'pipa_test_cert.cer not found. Download CI artifact pipa-drivers-arm64 or pass -CertCer / -DriverDir.'
    }

    $ciPackages = @(
      @{ Name = 'qcpep8250'; Inf = 'qcpep8250.inf' },
      @{ Name = 'pipausbc';  Inf = 'pipausbc.inf' },
      @{ Name = 'pipabatt';  Inf = 'pipabatt.inf' }
    )
    if ($BatteryDriver -in @('pipafg', 'both')) {
      $ciPackages += @{ Name = 'pipafg'; Inf = 'pipafg.inf' }
    }
    $resolvedCi = @()
    foreach ($pkg in $ciPackages) {
      $pkgDir = Find-DriverArtifactDir $pkg.Name
      $infPath = if ($pkgDir) { Join-Path $pkgDir $pkg.Inf } else { '' }
      if (-not $infPath -or -not (Test-Path $infPath -PathType Leaf)) {
        Fail "Signed CI package $($pkg.Name)\$($pkg.Inf) not found. Download pipa-drivers-arm64 or pass -DriverDir."
      }
      $resolvedCi += [pscustomobject]@{ Name = $pkg.Name; InfPath = $infPath }
    }

    Mount-OfflineHive 'PIPA_SW' "$cfg\SOFTWARE"
    Import-OfflineCert $cerPath
    Dismount-OfflineHive 'PIPA_SW'

    foreach ($pkg in $resolvedCi) {
      Invoke-DismAddDriver "${W}:\" $pkg.InfPath $pkg.Name
    }
  }

  if ($Mode -ne 'Dump') {
    Install-DumpTypecBatteryCmd $W

    Mount-OfflineHive 'PIPA_SW' "$cfg\SOFTWARE"
    Invoke-RegAddSz 'HKLM\PIPA_SW\Microsoft\Windows\CurrentVersion\Run' 'PipaTypecBattLogs' 'cmd /c C:\woa_pipa_check\dump_typec_battery.cmd'
    Dismount-OfflineHive 'PIPA_SW'

    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Set-CrashControlOffline
    Set-TypecBatteryRegistryOffline $UsbTypecKeepOn $EnableFastChargePump $BatteryDriver
    if ($needGenpass) {
      Clear-GenpassMisbindingOffline
    }
    Set-AcpiDevicesReinstall @('QCOM2519', 'QCOM250D', 'QCOM2511', 'QCOM2512', 'QCOM2582', 'QCOM257D', 'QCOM2597', 'QCOM2598', 'QCOM2531', 'QCOM252D', 'QCOM257F', 'QCOM2590', 'FSA04480', 'PIPA5169', 'PIPA2597')
    Dismount-OfflineHive 'PIPA_SYS'
  } else {
    Install-DumpTypecBatteryCmd $W
    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Clear-GenpassMisbindingOffline -ReadOnlyInspect
    Dump-OfflineEnumTelemetry $W
    Dismount-OfflineHive 'PIPA_SYS'
  }

  & dism.exe /English /Image:"${W}:\" /Get-Drivers /Format:Table |
    Out-File (Join-Path $logsDir "drivers_after_phase12_${Mode}_$stamp.txt")

  Write-Host "`nPHASE 12 ($Mode) DONE." -ForegroundColor Green
  if ($bk) { Write-Host "Hive backup: $bk" -ForegroundColor Cyan }
  Write-Host 'Remember: Use fastboot boot (never flash) with UEFI built using --pipa-battery --pipa-typec.' -ForegroundColor Cyan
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
