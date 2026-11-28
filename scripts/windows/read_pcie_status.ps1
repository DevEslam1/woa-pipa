# Diagnostic reader for UEFI PcieInitDxe PipaPcieStatus runtime variable and Windows Wi-Fi/PCIe0 state.
# Can be run directly inside Windows on Xiaomi Pad 6 (pipa) as Administrator, or invoked by dump_wifi.cmd.
param(
  [string]$OutFile = '',
  [switch]$NoDeviceScan
)

$ErrorActionPreference = 'Continue'
$lines = New-Object System.Collections.Generic.List[string]

function Add-Out([string]$Text, [string]$Color = 'Gray') {
  $lines.Add($Text)
  Write-Host $Text -ForegroundColor $Color
}

if (-not ('PipaUefiVar' -as [type])) {
  Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class PipaUefiVar {
  [DllImport("advapi32.dll", SetLastError=true)]
  static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern bool LookupPrivilegeValue(string lpSystemName, string lpName, out long lpLuid);
  [DllImport("advapi32.dll", SetLastError=true)]
  static extern bool AdjustTokenPrivileges(IntPtr TokenHandle, bool DisableAllPrivileges, ref TOKEN_PRIVILEGES NewState, uint BufferLength, IntPtr PreviousState, IntPtr ReturnLength);
  [DllImport("kernel32.dll")]
  static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll", SetLastError=true)]
  static extern bool CloseHandle(IntPtr hObject);
  [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern uint GetFirmwareEnvironmentVariableW(string lpName, string lpGuid, byte[] pBuffer, uint nSize);

  [StructLayout(LayoutKind.Sequential, Pack=4)]
  struct TOKEN_PRIVILEGES {
    public uint PrivilegeCount;
    public long Luid;
    public uint Attributes;
  }

  public static bool EnableSystemEnvironmentPrivilege(out int win32Err) {
    win32Err = 0;
    IntPtr token;
    if (!OpenProcessToken(GetCurrentProcess(), 0x0028 /* TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY */, out token)) {
      win32Err = Marshal.GetLastWin32Error();
      return false;
    }
    try {
      TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
      tp.PrivilegeCount = 1;
      tp.Attributes = 0x00000002; /* SE_PRIVILEGE_ENABLED */
      if (!LookupPrivilegeValue(null, "SeSystemEnvironmentPrivilege", out tp.Luid)) {
        win32Err = Marshal.GetLastWin32Error();
        return false;
      }
      if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) {
        win32Err = Marshal.GetLastWin32Error();
        return false;
      }
      win32Err = Marshal.GetLastWin32Error();
      return (win32Err == 0);
    } finally {
      CloseHandle(token);
    }
  }

  public static byte[] ReadVar(string name, string guid, uint maxSize, out uint bytesRead, out int win32Err) {
    byte[] buf = new byte[maxSize];
    bytesRead = GetFirmwareEnvironmentVariableW(name, guid, buf, maxSize);
    win32Err = (bytesRead == 0) ? Marshal.GetLastWin32Error() : 0;
    return buf;
  }
}
"@
}

$varName = 'PipaPcieStatus'
$varGuid = '{7a5c3e10-6390-4c1f-9a2b-506970610001}'

Add-Out '===== PIPA PCIe0 / QCA6390 WI-FI STATUS =====' 'Cyan'
Add-Out ("Timestamp : {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) 'Gray'

$privErr = 0
$privOk = [PipaUefiVar]::EnableSystemEnvironmentPrivilege([ref]$privErr)
if (-not $privOk) {
  Add-Out ("WARNING   : SeSystemEnvironmentPrivilege returned Win32 error {0} (must run elevated as Administrator)" -f $privErr) 'Yellow'
}

[uint32]$bytesRead = 0
[int]$readErr = 0
$raw = [PipaUefiVar]::ReadVar($varName, $varGuid, 64, [ref]$bytesRead, [ref]$readErr)

if ($bytesRead -ge 24) {
  $step       = [BitConverter]::ToUInt32($raw, 0)
  $phyStatus  = [BitConverter]::ToUInt32($raw, 4)
  $linkStatus = [BitConverter]::ToUInt32($raw, 8)
  $ltssm      = [BitConverter]::ToUInt32($raw, 12)
  $bus1Id     = [BitConverter]::ToUInt32($raw, 16)
  $clockErrs  = [BitConverter]::ToUInt32($raw, 20)

  $stepMeanings = @{
    0 = 'Not started'
    1 = 'Step 1: GPIOs & WLAN_EN (GPIO 20) asserted'
    2 = 'Step 2: Clocks & pcie_0_gdsc enabled'
    3 = 'Step 3: PARF initialized'
    4 = 'Step 4: QMP Gen3x1 PHY initialized'
    5 = 'Step 5: DWC RC & iATU configured'
    6 = 'Step 6: PERST# released & Link active'
    7 = 'Step 7: Bus 1 config read & Segment-0 MCFG installed'
  }
  $stepDesc = if ($stepMeanings.ContainsKey([int]$step)) { $stepMeanings[[int]$step] } else { 'Unknown step' }

  $phyBusy   = (($phyStatus -band 0x40) -ne 0)
  $dlActive  = (($linkStatus -band 0x20000000) -ne 0)
  $linkSpeed = (($linkStatus -shr 16) -band 0xF)
  $linkWidth = (($linkStatus -shr 20) -band 0x3F)
  $ltssmState = ($ltssm -band 0x3F)
  $vendorId  = ($bus1Id -band 0xFFFF)
  $deviceId  = (($bus1Id -shr 16) -band 0xFFFF)

  $clkFlags = New-Object System.Collections.Generic.List[string]
  if (($clockErrs -band 0x40000000) -ne 0) { $clkFlags.Add('BIT30(pcie_0_gdsc)') }
  if (($clockErrs -band 0x00010000) -ne 0) { $clkFlags.Add('BIT16(gcc_pcie_0_cfg_ahb_clk)') }
  for ($b = 0; $b -lt 16; $b++) {
    if (($clockErrs -band ([uint32]1 -shl $b)) -ne 0) { $clkFlags.Add("BIT$b") }
  }
  $clkSummary = if ($clkFlags.Count -eq 0) { 'None (all PCIe0 clocks/GDSC OK)' } else { $clkFlags -join ', ' }

  Add-Out ("UEFI Var  : {0} {1} ({2} bytes)" -f $varName, $varGuid, $bytesRead) 'Green'
  Add-Out ("Step      : {0} -> {1}" -f $step, $stepDesc) $(if ($step -ge 7) { 'Green' } elseif ($step -ge 6) { 'Yellow' } else { 'Red' })
  Add-Out ("PhyStatus : 0x{0:X8} (PHYSTATUS/BIT6={1})" -f $phyStatus, $(if ($phyBusy) { '1 BUSY/UNPOWERED' } else { '0 READY' })) $(if ($phyBusy) { 'Red' } else { 'Green' })
  Add-Out ("LinkStatus: 0x{0:X8} (DL_Active={1}, Speed=Gen{2}, Width=x{3})" -f $linkStatus, $dlActive, $linkSpeed, $linkWidth) $(if ($dlActive) { 'Green' } else { 'Red' })
  Add-Out ("Ltssm     : 0x{0:X8} (LTSSM=0x{1:X2}{2})" -f $ltssm, $ltssmState, $(if ($ltssmState -eq 0x11) { ' L0' } else { '' })) 'Cyan'
  Add-Out ("Bus1Id    : 0x{0:X8} (VID=0x{1:X4} DID=0x{2:X4}{3})" -f $bus1Id, $vendorId, $deviceId, $(if ($bus1Id -eq 0x110117CB) { ' -> QCA6390 MATCH!' } elseif ($bus1Id -eq 0xFFFFFFFF) { ' -> NO RESPONSE' } else { '' })) $(if ($bus1Id -eq 0x110117CB) { 'Green' } else { 'Red' })
  Add-Out ("ClockErrs : 0x{0:X8} ({1})" -f $clockErrs, $clkSummary) $(if ($clockErrs -eq 0) { 'Green' } else { 'Red' })
} else {
  $hint = switch ($readErr) {
    203  { 'ERROR_ENVVAR_NOT_FOUND (203): Current UEFI boot image did not run PcieInitDxe (boot Mu-pipa-pcie-dbg.img or Mu-pipa-qpep8250.img).' }
    1314 { 'ERROR_PRIVILEGE_NOT_HELD (1314): Run this script from an elevated Administrator PowerShell.' }
    5    { 'ERROR_ACCESS_DENIED (5): Run elevated as Administrator or check Secure Boot / runtime variable policy.' }
    default { "Win32 error $readErr (bytesRead=$bytesRead)" }
  }
  Add-Out ("UEFI Var  : Unavailable -> $hint") 'Yellow'
}

if (-not $NoDeviceScan) {
  Add-Out "`n--- qcpep Parameters ---" 'Cyan'
  foreach ($svc in @('qcpep_8480', 'qcpep')) {
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc\Parameters"
    if (Test-Path $regPath) {
      $props = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
      $pko = if ($null -ne $props.PcieKeepOn) { $props.PcieKeepOn } else { '<default 1>' }
      $w16 = if ($null -ne $props.WcnVoteLdo16a) { $props.WcnVoteLdo16a } else { '<default 1>' }
      Add-Out ("{0}: PcieKeepOn={1}, WcnVoteLdo16a={2}" -f $svc, $pko, $w16) 'Gray'
    }
  }

  Add-Out "`n--- PnP PCI0 / QCA6390 (VEN_17CB) / Net Devices ---" 'Cyan'
  $pnpMatches = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
    $_.InstanceId -like '*VEN_17CB*' -or
    $_.InstanceId -like 'ACPI\PNP0A08*' -or
    $_.Class -eq 'Net'
  }
  if ($pnpMatches) {
    foreach ($d in $pnpMatches) {
      Add-Out ("[{0}] {1} | Status={2} | Err={3} | {4}" -f $d.Class, $d.FriendlyName, $d.Status, $d.Problem, $d.InstanceId) $(if ($d.Problem -eq 'CM_PROB_NONE' -or $d.Status -eq 'OK') { 'Green' } else { 'Yellow' })
    }
  } else {
    Add-Out 'No VEN_17CB, PNP0A08, or Net devices reported by Get-PnpDevice.' 'Yellow'
  }

  Add-Out "`n--- pnputil Net Class & Drivers ---" 'Cyan'
  (& pnputil /enum-devices /class Net /drivers 2>&1) | ForEach-Object { Add-Out "$_" 'Gray' }

  Add-Out "`n--- netsh wlan show drivers ---" 'Cyan'
  (& netsh wlan show drivers 2>&1) | ForEach-Object { Add-Out "$_" 'Gray' }

  Add-Out "`n--- netsh wlan show interfaces ---" 'Cyan'
  (& netsh wlan show interfaces 2>&1) | ForEach-Object { Add-Out "$_" 'Gray' }

  Add-Out "`n--- pnputil problem devices ---" 'Cyan'
  (& pnputil /enum-devices /problem 2>&1) | ForEach-Object { Add-Out "$_" 'Gray' }
}

if ($OutFile) {
  $outDir = Split-Path -Parent $OutFile
  if ($outDir) { New-Item -ItemType Directory -Force $outDir | Out-Null }
  Set-Content -Path $OutFile -Encoding UTF8 -Value $lines
  Write-Host "`nSaved output to $OutFile" -ForegroundColor Cyan
}
