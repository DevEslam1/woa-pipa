# Phase 5: Inject a driver batch OFFLINE into tablet Windows (tablet in UEFI Mass Storage: Vol Down at Silicium screen).
# Dynamically resolves 128 GB / 256 GB / 512 GB 4K-sector UFS GPT disks and the 'win' partition.
# Backs up SYSTEM/SOFTWARE/DRIVERS hives first so the batch can be undone with RUN_PHASE5_UNDO2.
param([string]$Batch = 'batch1.txt', [string[]]$ReEnumerate = @(), [string]$SystemReg = '')
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$ws   = Split-Path $root -Parent
$repoRoot = Split-Path $ws -Parent
$stamp = Get-Date -Format 'yyyyMMdd_HHmm'
$logsDir = Join-Path $root 'logs'
New-Item -ItemType Directory -Force $logsDir | Out-Null
Start-Transcript -Path (Join-Path $logsDir "phase5_$($Batch -replace '\.txt','')_$stamp.log") -Force | Out-Null

$diskLib = Join-Path $root 'pipa_disk_lib.ps1'
if (-not (Test-Path $diskLib)) {
  Write-Host "ERROR: Missing $diskLib" -ForegroundColor Red
  Stop-Transcript | Out-Null
  Read-Host 'Enter'
  exit 1
}
. $diskLib

function Fail($t) { Write-Host "ERROR: $t" -ForegroundColor Red; throw $t }

function Find-KonaDriversRoot {
  foreach ($cand in @(
    (Join-Path $root 'kona_bsp\Drivers'),
    (Join-Path $ws 'kona_bsp\Drivers'),
    (Join-Path $repoRoot 'kona_bsp\Drivers'),
    (Join-Path (Split-Path $repoRoot -Parent) 'kona_bsp\Drivers')
  )) {
    if ($cand -and (Test-Path $cand -PathType Container)) { return $cand }
  }
  return $null
}

$pipaDisk = $null
$mountInfo = $null
$sysLoaded = $false
$swLoaded = $false

try {
  $pipaDisk = Find-PipaDisk
  if (-not $pipaDisk) { Fail 'Tablet disk not found as 4K-sector pipa GPT (is Mass Storage active?). Never initialize.' }
  Write-Host ("Detected tablet disk {0} ({1}, {2:N2} GiB)" -f $pipaDisk.DiskNumber, $pipaDisk.Variant, ($pipaDisk.Size / [double]1GB)) -ForegroundColor Cyan

  $parts = Resolve-PipaPartitions -PipaDisk $pipaDisk -RequireWin
  $winPart = $parts.WinPartition
  $mountInfo = Mount-PipaPartitionAccessPath -DiskNumber $pipaDisk.DiskNumber -Partition $winPart -PreferredLetters @('W', 'V', 'U', 'R', 'Q', 'P')
  $W = $mountInfo.DriveLetter

  if (-not (Test-Path "${W}:\Windows\System32\config\SYSTEM")) {
    Fail "Windows not found on partition $($winPart.PartitionNumber) ('$($parts.WinEntry.Name)')"
  }

  Copy-Item "${W}:\pipa-logs" (Join-Path $root "pipa_logs_$stamp") -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force (Join-Path $root 'tablet_bins') | Out-Null
  foreach ($b in 'msgpioclx.sys','spbcx.sys','acpi.sys','wdf01000.sys') {
    Copy-Item "${W}:\Windows\System32\drivers\$b" (Join-Path $root 'tablet_bins') -Force -ErrorAction SilentlyContinue
  }

  # 1. Snapshot the WHOLE registry folder (hives + .LOG1/.LOG2 + txr) so undo is consistent
  $cfg = "${W}:\Windows\System32\config"
  $bk = Join-Path $root "config_snapshot_$stamp"; New-Item -ItemType Directory -Force $bk | Out-Null
  robocopy $cfg $bk /MIR /B /R:1 /W:1 /NFL /NDL /NP | Out-Null
  Write-Host "Snapshot: $bk  ($((Get-ChildItem $bk -Recurse -Force | Measure-Object Length -Sum).Sum) bytes)"
  Set-Content (Join-Path $root 'LAST_CONFIG_SNAPSHOT.txt') $bk

  # 1b. Keep blue screens on screen + small dumps
  reg load HKLM\PIPA_SYS "$cfg\SYSTEM" | Out-Null; $sysLoaded = $true
  reg add HKLM\PIPA_SYS\ControlSet001\Control\CrashControl /v AutoReboot /t REG_DWORD /d 0 /f | Out-Null
  reg add HKLM\PIPA_SYS\ControlSet001\Control\CrashControl /v CrashDumpEnabled /t REG_DWORD /d 3 /f | Out-Null
  reg add HKLM\PIPA_SYS\ControlSet001\Control\CrashControl /v DisplayParameters /t REG_DWORD /d 1 /f | Out-Null
  [gc]::Collect(); Start-Sleep 2; reg unload HKLM\PIPA_SYS | Out-Null; $sysLoaded = $false

  # 1c. pipa-logs autorun: dump device state at every logon (C:\pipa-logs)
  New-Item -ItemType Directory -Force "${W}:\pipa-logs" | Out-Null
  Set-Content -Encoding ASCII "${W}:\pipa-logs\dump.cmd" "@echo off`r`npnputil /enum-devices /problem > C:\pipa-logs\problem-devices.txt 2>&1`r`npnputil /enum-devices /drivers > C:\pipa-logs\all-devices.txt 2>&1`r`necho %date% %time% > C:\pipa-logs\last-run.txt"
  reg load HKLM\PIPA_SW "${W}:\Windows\System32\config\SOFTWARE" | Out-Null; $swLoaded = $true
  reg add HKLM\PIPA_SW\Microsoft\Windows\CurrentVersion\Run /v PipaLogs /t REG_SZ /d "cmd /c C:\pipa-logs\dump.cmd" /f | Out-Null
  [gc]::Collect(); Start-Sleep 2; reg unload HKLM\PIPA_SW | Out-Null; $swLoaded = $false
  Write-Host 'pipa-logs autorun installed'

  # 2. Inject drivers
  $batchPath = Join-Path $root $Batch
  $list = Get-Content $batchPath | Where-Object { $_ -and -not $_.StartsWith('#') }
  if ($list) {
    $konaDriversRoot = Find-KonaDriversRoot
    if (-not $konaDriversRoot) { Fail 'kona_bsp\Drivers directory not found' }
    foreach ($rel in $list) {
      $dir = Join-Path $konaDriversRoot $rel
      Write-Host "`n### Add-Driver $rel" -ForegroundColor Cyan
      dism /English /Image:"${W}:\" /Add-Driver /Driver:"$dir" /Recurse /ForceUnsigned | Select-String -Pattern 'Installing|successfully|Error|error|failed' | ForEach-Object { Write-Host $_ }
    }
  }

  # 3. Mark devices for reinstall (ConfigFlags = CONFIGFLAG_REINSTALL) so Windows installs the best driver at next boot.
  #    Enum keys are SYSTEM-only, so open them with SeRestorePrivilege + REG_OPTION_BACKUP_RESTORE.
  $ReEnumerate = @($ReEnumerate | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
  if ($ReEnumerate.Count -gt 0) {
    if (-not ('PipaReg' -as [type])) {
    Add-Type @"
using System; using System.Runtime.InteropServices;
public static class PipaReg {
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegOpenKeyEx(UIntPtr h, string sub, int opt, int sam, out UIntPtr res);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegSetValueEx(UIntPtr h, string name, int r, int type, byte[] data, int len);
  [DllImport("advapi32.dll")] static extern int RegCloseKey(UIntPtr h);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr p, int acc, out IntPtr t);
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool LookupPrivilegeValue(string s, string n, out long luid);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr t, bool d, ref TP n, int l, IntPtr p, IntPtr r);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [StructLayout(LayoutKind.Sequential, Pack=4)] struct TP { public int Count; public long Luid; public int Attr; }
  public static void Priv(string n) { IntPtr t; OpenProcessToken(GetCurrentProcess(), 0x28, out t); TP tp = new TP(); tp.Count=1; tp.Attr=2; LookupPrivilegeValue(null, n, out tp.Luid); AdjustTokenPrivileges(t, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero); }
  public static int SetDword(string sub, string name, int val) {
    UIntPtr h; int rc = RegOpenKeyEx(new UIntPtr(0x80000002u), sub, 4 /*REG_OPTION_BACKUP_RESTORE*/, 0x20006 /*KEY_WRITE*/, out h);
    if (rc != 0) return rc; rc = RegSetValueEx(h, name, 0, 4, BitConverter.GetBytes(val), 4); RegCloseKey(h); return rc; }
}
"@
    }
    [PipaReg]::Priv('SeRestorePrivilege'); [PipaReg]::Priv('SeBackupPrivilege')
    reg load HKLM\PIPA_SYS "${W}:\Windows\System32\config\SYSTEM" | Out-Null; $sysLoaded = $true
    foreach ($e in $ReEnumerate) {
      $rc = [PipaReg]::SetDword("PIPA_SYS\ControlSet001\Enum\$e", 'ConfigFlags', 0x20)
      Write-Host "Reinstall flag on $e : $(if ($rc -eq 0) {'OK'} else {"FAILED rc=$rc"})"
    }
    [gc]::Collect(); Start-Sleep 2; reg unload HKLM\PIPA_SYS | Out-Null; $sysLoaded = $false
  }

  # 3b. Import extra SYSTEM-hive settings (a .reg file whose keys start with HKEY_LOCAL_MACHINE\PIPA_SYS\ControlSet001)
  if ($SystemReg) {
    reg load HKLM\PIPA_SYS "${W}:\Windows\System32\config\SYSTEM" | Out-Null; $sysLoaded = $true
    reg import (Join-Path $root $SystemReg); Write-Host "Imported $SystemReg (exit $LASTEXITCODE)"
    [gc]::Collect(); Start-Sleep 2; reg unload HKLM\PIPA_SYS | Out-Null; $sysLoaded = $false
  }

  dism /English /Image:"${W}:\" /Get-Drivers /Format:Table | Out-File (Join-Path $logsDir "drivers_after_$stamp.txt")
  Write-Host "`nBATCH DONE ($Batch). Hive backup: $bk" -ForegroundColor Green
}
catch {
  Write-Host "Aborted: $_" -ForegroundColor Red
}
finally {
  if ($sysLoaded) { [gc]::Collect(); Start-Sleep 1; reg unload HKLM\PIPA_SYS | Out-Null }
  if ($swLoaded)  { [gc]::Collect(); Start-Sleep 1; reg unload HKLM\PIPA_SW  | Out-Null }
  if ($pipaDisk -and $mountInfo) {
    Dismount-PipaPartitionAccessPath -DiskNumber $pipaDisk.DiskNumber -PartitionNumber $mountInfo.PartitionNumber -DriveLetter $mountInfo.DriveLetter -AddedByScript $mountInfo.AddedByScript
  }
  Stop-Transcript | Out-Null
}

Read-Host 'Press Enter to close'
