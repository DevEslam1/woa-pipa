# Phase 14: Offline deployment, registry configuration, and diagnostics for Audio (ADSP + AW88261 Amps) on Xiaomi Pad 6 (pipa).
# Runs while the tablet is in UEFI Mass Storage mode (hold Vol Down at Silicium screen or AutoMassStorageDxe).
# Uses pipa_disk_lib.ps1 for dynamic 128 GB / 256 GB / 512 GB 4K-sector GPT discovery, full System32\config
# hive snapshot, offline ROOT/AuthRoot/TrustedPublisher cert import, re-signed staged_drivers\audio_pipa verification,
# aw882xx_acf.bin placement, AudioKeepOn / TertTdmPinInit / EnableSpeakerAmp configuration, and dump_audio.cmd autorun.
param(
  [ValidateSet('StageAll', 'AdspOnly', 'AmpOnly', 'Dump')]
  [string]$Mode = 'StageAll',
  [ValidateSet(0, 1)]
  [int]$AudioKeepOn = 1,
  [ValidateSet(0, 1)]
  [int]$TertTdmPinInit = 1,
  [ValidateSet(0, 1)]
  [int]$EnableSpeakerAmp = 1,
  [string]$WorkspaceRoot = '',
  [string]$KonaBspDir = '',
  [string]$DriverDir = '',
  [string]$StagedDriversDir = '',
  [string]$CertCer = '',
  [string]$CertPfx = '',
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
  Start-Transcript -Path (Join-Path $logsDir "phase14_${Mode}_$stamp.log") -Force | Out-Null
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

function Find-CertPath([string]$Extension, [string]$ExplicitPath) {
  $fileName = "pipa_test_cert.$Extension"
  $cands = @()
  if ($ExplicitPath) { $cands += $ExplicitPath }
  if ($DriverDir) {
    $cands += (Join-Path $DriverDir $fileName)
    $cands += (Join-Path $DriverDir "pipa-drivers-arm64\$fileName")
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

function Find-AcfBinPath([string]$AudioPipaDir) {
  $cands = @()
  if ($AudioPipaDir) {
    $cands += (Join-Path $AudioPipaDir 'aw882xx_acf.bin')
  }
  if ($StagedDriversDir) {
    $cands += (Join-Path $StagedDriversDir 'audio_pipa\aw882xx_acf.bin')
  }
  $cands += @(
    (Join-Path $woaRoot 'pipa_firmware\misc\aw882xx_acf.bin'),
    (Join-Path $woaRoot 'staged_drivers\audio_pipa\aw882xx_acf.bin'),
    (Join-Path $woaRoot 'pipa_firmware\aw882xx_acf.bin'),
    (Join-Path $repoRoot 'pipa_firmware\misc\aw882xx_acf.bin'),
    (Join-Path $root 'pipa_firmware\misc\aw882xx_acf.bin')
  )
  return (Find-FirstExistingFile $cands)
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

function Ensure-PipaAudioNativeHelpers {
  if (-not ('PipaAudioReg' -as [type])) {
    Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PipaAudioReg {
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegOpenKeyEx(UIntPtr h, string sub, int opt, int sam, out UIntPtr res);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegCreateKeyEx(UIntPtr h, string sub, int r, string cls, int opt, int sam, IntPtr sa, out UIntPtr res, out int disp);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
  static extern int RegQueryValueEx(UIntPtr h, string name, IntPtr r, out int type, byte[] data, ref int len);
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
}
"@
  }

  if (-not ('PipaAudioCert' -as [type])) {
    Add-Type @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class PipaAudioCert {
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
  $allDevKeys = [PipaAudioReg]::GetSubKeys($AcpiRoot)
  $devHex = if ($DevId -match '^QCOM([0-9A-Fa-f]{4})$') { $Matches[1] } else { '' }
  return @($allDevKeys | Where-Object {
    ($_ -ieq $DevId) -or ($_ -like "*$DevId*") -or ($devHex -and ($_ -like "*VEN_QCOM&DEV_$devHex*"))
  })
}

function Set-AcpiDevicesReinstall([string[]]$DevIds) {
  [PipaAudioReg]::Priv('SeRestorePrivilege')
  [PipaAudioReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  foreach ($id in $DevIds) {
    $matchedKeys = Get-MatchedAcpiKeys $acpiRoot $id
    if ($matchedKeys.Count -eq 0) {
      Write-Host "Reinstall flag on $id : not yet enumerated in Enum\ACPI (will bind automatically)" -ForegroundColor Yellow
      continue
    }
    foreach ($dk in $matchedKeys) {
      $instances = [PipaAudioReg]::GetSubKeys("$acpiRoot\$dk")
      if ($instances.Count -eq 0) {
        Write-Host "Reinstall flag on ACPI\${dk} : no instance subkey found" -ForegroundColor Yellow
        continue
      }
      foreach ($inst in $instances) {
        $rel = "ACPI\$dk\$inst"
        $rc = [PipaAudioReg]::SetDword("$acpiRoot\$dk\$inst", 'ConfigFlags', 0x20)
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
  $blob = [PipaAudioCert]::SerializeCert($cert.RawData)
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

function Set-AudioRegistryOffline([int]$AudioKeepOnVal, [int]$TertTdmVal, [int]$EnableAmpVal) {
  foreach ($svc in @('qcpep', 'qcpep_8480')) {
    $pepKey = "HKLM\PIPA_SYS\ControlSet001\Services\$svc\Parameters"
    Invoke-RegAddDword $pepKey 'AudioKeepOn' $AudioKeepOnVal
    Invoke-RegAddDword $pepKey 'TertTdmPinInit' $TertTdmVal
  }
  Invoke-RegAddDword 'HKLM\PIPA_SYS\ControlSet001\Services\pipaamp\Parameters' 'EnableSpeakerAmp' $EnableAmpVal

  # Also sync any already-enumerated ACPI\PIPA8826 instance Device Parameters (WDF PLUGPLAY_REGKEY_DEVICE)
  [PipaAudioReg]::Priv('SeRestorePrivilege')
  [PipaAudioReg]::Priv('SeBackupPrivilege')
  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  foreach ($dk in (Get-MatchedAcpiKeys $acpiRoot 'PIPA8826')) {
    foreach ($inst in ([PipaAudioReg]::GetSubKeys("$acpiRoot\$dk"))) {
      $dp = "$acpiRoot\$dk\$inst\Device Parameters"
      $rc = [PipaAudioReg]::CreateSetDword($dp, 'EnableSpeakerAmp', $EnableAmpVal)
      if ($rc -eq 0) {
        Write-Host "Set $dp\EnableSpeakerAmp=$EnableAmpVal" -ForegroundColor Green
      }
    }
  }
  Write-Host "Configured offline audio defaults: AudioKeepOn=$AudioKeepOnVal, TertTdmPinInit=$TertTdmVal, EnableSpeakerAmp=$EnableAmpVal" -ForegroundColor Cyan
}

function Test-AndResignAdspExt([string]$AudioPipaDir, [string]$CerPath, [string]$PfxPath) {
  $adspInf = Join-Path $AudioPipaDir 'qcsubsys_ext_adsp8250.inf'
  $adspCat = Join-Path $AudioPipaDir 'qcsubsys_ext_adsp8250.cat'
  $adspMbn = Join-Path $AudioPipaDir 'qcadsp8250.mbn'
  $resignScript = Join-Path $AudioPipaDir 'resign_adsp_ext_win.ps1'

  foreach ($req in @($adspInf, $adspCat, $adspMbn)) {
    if (-not (Test-Path $req -PathType Leaf)) {
      Fail "Missing required staged audio ADSP file: $req (run scripts/prepare_pipa_audio_driver.py first)"
    }
  }
  if ((Get-Item $adspMbn).Length -le 0) {
    Fail "Staged qcadsp8250.mbn is empty: $adspMbn"
  }

  $cerObj = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($CerPath)
  $catSig = Get-AuthenticodeSignature $adspCat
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
    Write-Host 'qcsubsys_ext_adsp8250.cat still has original/mismatched catalog signature; checking for WDK to run resign_adsp_ext_win.ps1...' -ForegroundColor Yellow
    $inf2catExe = Find-WdkTool 'Inf2Cat.exe' '\\x86\\'
    $signtoolExe = Find-WdkTool 'signtool.exe' '\\x64\\'
    if (-not $inf2catExe -or -not $signtoolExe -or -not (Test-Path $resignScript -PathType Leaf) -or -not $PfxPath) {
      Fail "qcsubsys_ext_adsp8250.cat is NOT re-signed and WDK/resign prerequisites were not found. Install Windows WDK and run $resignScript with pipa_test_cert.pfx first."
    }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $resignScript -CertPfx $PfxPath -DriverDir $AudioPipaDir
    if ($LASTEXITCODE -ne 0) { Fail "resign_adsp_ext_win.ps1 failed (exit $LASTEXITCODE)" }
    $catSig = Get-AuthenticodeSignature $adspCat
    if (-not $catSig.SignerCertificate -or ($catSig.SignerCertificate.Subject -match 'Microsoft|Qualcomm')) {
      Fail 'qcsubsys_ext_adsp8250.cat re-signing check still failed after running resign_adsp_ext_win.ps1'
    }
  } else {
    Write-Host "Verified re-signed qcsubsys_ext_adsp8250.cat (Thumbprint=$($catSig.SignerCertificate.Thumbprint))" -ForegroundColor Green
  }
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

function Install-DumpAudioCmd([string]$WinDriveLetter) {
  $checkDir = "${WinDriveLetter}:\woa_pipa_check"
  New-Item -ItemType Directory -Force $checkDir | Out-Null
  $cmdLines = @(
    '@echo off',
    'if not exist C:\woa_pipa_check mkdir C:\woa_pipa_check',
    'echo ===== PIPA AUDIO DIAGNOSTICS %date% %time% ===== > C:\woa_pipa_check\audio_last_run.txt',
    'echo --- Audio / Media PnP Devices ---',
    'pnputil /enum-devices /class Media /drivers > C:\woa_pipa_check\audio_pnp_media.txt 2>&1',
    'pnputil /enum-devices /class AudioEndpoint /drivers > C:\woa_pipa_check\audio_pnp_audioendpoint.txt 2>&1',
    'pnputil /enum-devices /class System /drivers > C:\woa_pipa_check\audio_pnp_system.txt 2>&1',
    'pnputil /enum-devices /problem > C:\woa_pipa_check\audio_problem_devices.txt 2>&1',
    'pnputil /enum-devices /drivers > C:\woa_pipa_check\audio_all_drivers.txt 2>&1',
    'powershell -NoProfile -Command "Get-CimInstance -ClassName Win32_SoundDevice | Format-List *" > C:\woa_pipa_check\audio_cim_sound.txt 2>&1',
    'echo --- pipaamp / ADSP / PEP Registry & Firmware Presence ---',
    'dir C:\Windows\System32\drivers\aw882xx_acf.bin > C:\woa_pipa_check\audio_fw_files.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\PIPA8826" /s > C:\woa_pipa_check\audio_reg_pipaamp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\pipaamp" /s >> C:\woa_pipa_check\audio_reg_pipaamp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Services\qcpep_8480\Parameters" /s > C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM251B" /s >> C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM251D" /s >> C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2560" /s >> C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM258A" /s >> C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM0190" /s >> C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2511" /s >> C:\woa_pipa_check\audio_reg_adsp.txt 2>&1',
    'echo --- Audio Driver Service States & PnP / KMDF Events ---',
    '(for %%S in (qcpep_8480 qcPILC qcsubsys qcslimbus qcadcm qcauddev QCAUD qcadsprpc qcadsprpcd pipaamp Audiosrv AudioEndpointBuilder) do @sc query %%S) > C:\woa_pipa_check\audio_services_status.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''Microsoft-Windows-Kernel-PnP''] and (Level=1 or Level=2 or Level=3)]]" /c:50 /f:text > C:\woa_pipa_check\audio_pnp_events.txt 2>&1',
    'wevtutil qe System /q:"*[System[Provider[@Name=''Microsoft-Windows-DriverFrameworks-KernelMode'']]]" /c:50 /f:text >> C:\woa_pipa_check\audio_pnp_events.txt 2>&1',
    'echo %date% %time% >> C:\woa_pipa_check\audio_last_run.txt',
    'echo Done. Check C:\woa_pipa_check\audio_cim_sound.txt, audio_reg_pipaamp.txt, audio_reg_adsp.txt, audio_services_status.txt'
  ) -join "`r`n"
  $cmdPath = Join-Path $checkDir 'dump_audio.cmd'
  Set-Content -Encoding ASCII $cmdPath ($cmdLines + "`r`n")
  Write-Host 'Wrote C:\woa_pipa_check\dump_audio.cmd' -ForegroundColor Green
}

function Dump-OfflineAudioTelemetry([string]$WinDriveLetter) {
  [PipaAudioReg]::Priv('SeRestorePrivilege')
  [PipaAudioReg]::Priv('SeBackupPrivilege')

  Write-Host "`n--- Inspecting offline PEP / pipaamp / ADSP registry ---" -ForegroundColor Cyan
  foreach ($key in @(
    'HKLM\PIPA_SYS\ControlSet001\Services\qcpep_8480\Parameters',
    'HKLM\PIPA_SYS\ControlSet001\Services\qcpep\Parameters',
    'HKLM\PIPA_SYS\ControlSet001\Services\pipaamp\Parameters'
  )) {
    & reg.exe query $key /s 2>&1 | Select-Object -First 30 | ForEach-Object { Write-Host $_ }
  }

  $acpiRoot = 'PIPA_SYS\ControlSet001\Enum\ACPI'
  foreach ($dk in (Get-MatchedAcpiKeys $acpiRoot 'PIPA8826')) {
    foreach ($inst in ([PipaAudioReg]::GetSubKeys("$acpiRoot\$dk"))) {
      $dp = "$acpiRoot\$dk\$inst\Device Parameters"
      $chipId = [PipaAudioReg]::GetDword($dp, 'ChipId', -1)
      $addr = [PipaAudioReg]::GetDword($dp, 'I2cAddr', -1)
      $ch = [PipaAudioReg]::GetDword($dp, 'Channel', -1)
      $slot = [PipaAudioReg]::GetDword($dp, 'RxSlot', -1)
      $acf = [PipaAudioReg]::GetDword($dp, 'AcfLoaded', -1)
      $state = [PipaAudioReg]::GetDword($dp, 'AmpState', -1)
      $sysSt = [PipaAudioReg]::GetDword($dp, 'SysSt', -1)
      $intSt = [PipaAudioReg]::GetDword($dp, 'IntStatus', -1)
      $enAmp = [PipaAudioReg]::GetDword($dp, 'EnableSpeakerAmp', -1)
      Write-Host ("pipaamp ACPI\{0}\{1}: ChipId=0x{2:X} Addr=0x{3:X} Ch={4} Slot={5} Acf={6} State={7} SysSt=0x{8:X} Int=0x{9:X} EnableSpeakerAmp={10}" -f $dk, $inst, $chipId, $addr, $ch, $slot, $acf, $state, $sysSt, $intSt, $enAmp) -ForegroundColor Cyan
    }
  }

  $outCopy = Join-Path $logsDir "audio_dump_$stamp"
  $checkDir = "${WinDriveLetter}:\woa_pipa_check"
  if (Test-Path $checkDir) {
    $hits = @(Get-ChildItem -Path $checkDir -ErrorAction SilentlyContinue | Where-Object {
      $_.Name -like '*audio*'
    })
    if ($hits.Count -gt 0) {
      New-Item -ItemType Directory -Force $outCopy | Out-Null
      foreach ($h in $hits) {
        Copy-Item -Path $h.FullName -Destination $outCopy -Force
      }
      Write-Host "Copied $($hits.Count) audio log(s) from C:\woa_pipa_check\ -> $outCopy" -ForegroundColor Green
    } else {
      Write-Host 'No *audio* logs in C:\woa_pipa_check\ yet (boot Windows and run C:\woa_pipa_check\dump_audio.cmd).' -ForegroundColor Yellow
    }
  } else {
    Write-Host 'C:\woa_pipa_check\ does not exist on tablet yet.' -ForegroundColor Yellow
  }
}

try {
  Ensure-PipaAudioNativeHelpers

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

  $needAdsp = ($Mode -in @('StageAll', 'AdspOnly'))
  $needAmp = ($Mode -in @('StageAll', 'AmpOnly'))

  if ($Mode -ne 'Dump') {
    $cerPath = Find-CertPath 'cer' $CertCer
    $pfxPath = Find-CertPath 'pfx' $CertPfx
    if (-not $cerPath) {
      Fail 'pipa_test_cert.cer not found. Download CI artifact pipa-drivers-arm64 or pass -CertCer / -DriverDir.'
    }

    $audioPipaDir = ''
    $resolvedKonaInfs = @()
    if ($needAdsp) {
      $audioPipaDir = Find-StagedSubDir 'audio_pipa'
      if (-not $audioPipaDir) {
        Fail 'staged_drivers\audio_pipa not found. Run scripts/prepare_pipa_audio_driver.py first.'
      }
      Test-AndResignAdspExt $audioPipaDir $cerPath $pfxPath

      $batchFile = Join-Path $root 'batch_audio.txt'
      if (-not (Test-Path $batchFile -PathType Leaf)) { Fail "Missing $batchFile" }
      $infList = @(Get-Content $batchFile | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
      if ($infList.Count -eq 0) { Fail 'batch_audio.txt is empty' }

      $konaRoot = Find-KonaBspRoot
      if (-not $konaRoot) {
        Fail 'kona_bsp directory not found (must contain Drivers\ and Extensions\). Pass -KonaBspDir <path>.'
      }
      foreach ($rel in $infList) {
        $infPath = Join-Path $konaRoot $rel
        if (-not (Test-Path $infPath -PathType Leaf)) {
          Fail "Missing Kona Audio BSP INF: $infPath"
        }
        $resolvedKonaInfs += [pscustomobject]@{ Rel = $rel; FullPath = $infPath }
      }
    }

    $pipaampInf = ''
    $acfBinPath = ''
    if ($needAmp) {
      $pipaampDir = Find-DriverArtifactDir 'pipaamp'
      $pipaampInf = if ($pipaampDir) { Join-Path $pipaampDir 'pipaamp.inf' } else { '' }
      if (-not $pipaampInf -or -not (Test-Path $pipaampInf -PathType Leaf)) {
        Fail 'Signed CI package pipaamp\pipaamp.inf not found. Download pipa-drivers-arm64 or pass -DriverDir.'
      }
      $acfBinPath = Find-AcfBinPath $audioPipaDir
      if (-not $acfBinPath) {
        Fail 'aw882xx_acf.bin not found under pipa_firmware\misc\ or staged_drivers\audio_pipa\.'
      }
    }

    $qcpepDir = Find-DriverArtifactDir 'qcpep8250'
    $qcpepInf = if ($qcpepDir) { Join-Path $qcpepDir 'qcpep8250.inf' } else { '' }
    if (-not $qcpepInf -or -not (Test-Path $qcpepInf -PathType Leaf)) {
      if ($Mode -eq 'StageAll') {
        Fail 'Signed CI package qcpep8250\qcpep8250.inf not found. Download pipa-drivers-arm64 or pass -DriverDir.'
      }
      Write-Host 'WARNING: qcpep8250.inf not found; continuing without updating qcpep driver package.' -ForegroundColor Yellow
      $qcpepInf = ''
    }

    Mount-OfflineHive 'PIPA_SW' "$cfg\SOFTWARE"
    Import-OfflineCert $cerPath
    Invoke-RegAddSz 'HKLM\PIPA_SW\Microsoft\Windows\CurrentVersion\Run' 'PipaAudioLogs' 'cmd /c C:\woa_pipa_check\dump_audio.cmd'
    Dismount-OfflineHive 'PIPA_SW'

    if ($needAdsp) {
      foreach ($item in $resolvedKonaInfs) {
        Invoke-DismAddDriver "${W}:\" $item.FullPath $item.Rel
      }
      Invoke-DismAddDriver "${W}:\" (Join-Path $audioPipaDir 'qcsubsys_ext_adsp8250.inf') 'audio_pipa (Xiaomi ADSP)'
    }
    if ($qcpepInf) {
      Invoke-DismAddDriver "${W}:\" $qcpepInf 'qcpep8250'
    }
    if ($needAmp) {
      Invoke-DismAddDriver "${W}:\" $pipaampInf 'pipaamp'
      $drvDst = "${W}:\Windows\System32\drivers"
      New-Item -ItemType Directory -Force $drvDst | Out-Null
      Copy-Item -Path $acfBinPath -Destination (Join-Path $drvDst 'aw882xx_acf.bin') -Force
      Write-Host "Copied $acfBinPath -> Windows\System32\drivers\aw882xx_acf.bin" -ForegroundColor Green
    }

    Install-DumpAudioCmd $W

    $reinstallIds = @('QCOM2519', 'QCOM250D', 'QCOM2511')
    if ($needAdsp) {
      $reinstallIds += @('QCOM251B', 'QCOM251D', 'QCOM2560', 'QCOM258A', 'QCOM0190')
    }
    if ($needAmp) {
      $reinstallIds += @('PIPA8826')
    }

    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Set-CrashControlOffline
    Set-AudioRegistryOffline $AudioKeepOn $TertTdmPinInit $EnableSpeakerAmp
    Set-AcpiDevicesReinstall $reinstallIds
    Dismount-OfflineHive 'PIPA_SYS'
  } else {
    Install-DumpAudioCmd $W
    Mount-OfflineHive 'PIPA_SYS' "$cfg\SYSTEM"
    Dump-OfflineAudioTelemetry $W
    Dismount-OfflineHive 'PIPA_SYS'
  }

  & dism.exe /English /Image:"${W}:\" /Get-Drivers /Format:Table |
    Out-File (Join-Path $logsDir "drivers_after_phase14_${Mode}_$stamp.txt")

  Write-Host "`nPHASE 14 AUDIO ($Mode) DONE." -ForegroundColor Green
  if ($bk) { Write-Host "Hive backup: $bk" -ForegroundColor Cyan }
  Write-Host 'Remember: Use fastboot boot (never flash) with UEFI built using --pipa-audio.' -ForegroundColor Cyan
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
