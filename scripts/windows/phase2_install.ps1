# Phase 2: Install Windows 11 ARM64 to Xiaomi Pad 6 (pipa) via mass storage.
# Dynamically discovers 128 GB / 256 GB / 512 GB 4K-sector UFS GPT disks and 'esp'/'win' partitions.
# DESTRUCTIVE ONLY for the resolved 'esp' and 'win' GPT partitions, after exact safety checks + typed YES.
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$ws   = Split-Path $root -Parent
$logsDir = Join-Path $root 'logs'
New-Item -ItemType Directory -Force $logsDir | Out-Null
Start-Transcript -Path (Join-Path $logsDir 'phase2.log') -Force | Out-Null

$diskLib = Join-Path $root 'pipa_disk_lib.ps1'
if (-not (Test-Path $diskLib)) {
  Write-Host "ERROR: Missing $diskLib" -ForegroundColor Red
  Stop-Transcript | Out-Null
  Read-Host 'Press Enter to exit'
  exit 1
}
. $diskLib

$adb = 'C:\platform-tools\adb.exe'
$wim = Join-Path $ws 'install_pro.wim'
if (-not (Test-Path $wim)) {
  $repoRoot = Split-Path $ws -Parent
  $altWim = Join-Path $repoRoot 'install_pro.wim'
  if (Test-Path $altWim) { $wim = $altWim }
}

function Step($t) { Write-Host "`n==== $t ====" -ForegroundColor Cyan }
function Fail($t) { Write-Host "ERROR: $t" -ForegroundColor Red; Stop-Transcript | Out-Null; Read-Host 'Press Enter to exit'; exit 1 }

Step 'Check WIM'
if (-not (Test-Path $wim)) { Fail "install_pro.wim not found at $wim" }
$info = dism /English /Get-WimInfo /WimFile:$wim
$info | Write-Host
$idx = $null; $cur = $null
foreach ($l in $info) {
  if ($l -match 'Index : (\d+)') { $cur = $Matches[1] }
  if ($l -match 'Name : Windows 11 Pro$') { $idx = $cur }
}
if (-not $idx) { $idx = 1; Write-Host 'Pro not found by name; using index 1' -ForegroundColor Yellow }
Write-Host "Using image index $idx"

Step 'Start mass storage on tablet (whole sda)'
$pipaDisk = $null
try {
  $pipaDisk = Find-PipaDisk -Quiet
} catch {
  Fail $_.Exception.Message
}

if (-not $pipaDisk) {
  if ((& $adb get-state 2>&1) -notmatch 'recovery') {
    Fail 'Tablet UFS not visible and adb cannot reach TWRP/recovery. Enter UEFI Mass Storage (hold Vol Down) or recovery and run this again.'
  }
  $mscScript = Join-Path $root 'msc_sda.sh'
  if (-not (Test-Path $mscScript)) {
    $mscScript = Join-Path (Join-Path (Split-Path $root -Parent) 'android') 'msc_sda.sh'
  }
  if (-not (Test-Path $mscScript)) { Fail 'msc_sda.sh not found' }
  & $adb push $mscScript /tmp/msc_sda.sh
  & $adb shell 'chmod 755 /tmp/msc_sda.sh; nohup sh /tmp/msc_sda.sh > /tmp/msc.log 2>&1 &'
  for ($i = 0; $i -lt 40 -and -not $pipaDisk; $i++) {
    Start-Sleep 2
    try { $pipaDisk = Find-PipaDisk -Quiet } catch { Fail $_.Exception.Message }
  }
}

if (-not $pipaDisk) { Fail 'Tablet UFS did not appear as a 4K-sector pipa GPT disk. Do NOT initialize any disk Windows offers.' }

$disk = $pipaDisk.Disk
$disk | Format-List Number,FriendlyName,BusType,Size,LogicalSectorSize,PhysicalSectorSize,PartitionStyle,NumberOfPartitions | Out-String | Write-Host
Write-Host ("Detected Xiaomi Pad 6 (pipa) variant: {0} ({1:N2} GiB)" -f $pipaDisk.Variant, ($pipaDisk.Size / [double]1GB)) -ForegroundColor Green

try {
  $parts = Resolve-PipaPartitions -PipaDisk $pipaDisk -RequireEsp -RequireWin
} catch {
  Fail $_.Exception.Message
}

$n = $pipaDisk.DiskNumber
$espEntry = $parts.EspEntry
$winEntry = $parts.WinEntry
$espPart  = $parts.EspPartition
$winPart  = $parts.WinPartition

$espNum = [int]$espPart.PartitionNumber
$winNum = [int]$winPart.PartitionNumber

Write-Host ("ESP: partition {0} (GPT name '{1}', {2:N2} GiB / {3} bytes, type {4})" -f $espNum, $espEntry.Name, ($espEntry.Size / [double]1GB), $espEntry.Size, $espEntry.TypeGuid)
Write-Host ("WIN: partition {0} (GPT name '{1}', {2:N2} GiB / {3} bytes, type {4})" -f $winNum, $winEntry.Name, ($winEntry.Size / [double]1GB), $winEntry.Size, $winEntry.TypeGuid)

$W = Get-FreeDriveLetter -Preferred @('W', 'V', 'U', 'R', 'Q', 'P')
if (-not $W) { Fail 'No free drive letter available for Windows target' }
$S = Get-FreeDriveLetter -Preferred @('S', 'T', 'Y', 'O', 'N', 'M')
if (-not $S -or $S -eq $W) { Fail 'No free drive letter available for ESP target' }

Write-Host "`nAbout to FORMAT on disk $n ($($disk.FriendlyName), $($pipaDisk.Variant)):" -ForegroundColor Yellow
Write-Host ("  partition {0} ({1}, {2:N2} GiB) -> NTFS 'Windows' as {3}:" -f $winNum, $winEntry.Name, ($winEntry.Size / [double]1GB), $W) -ForegroundColor Yellow
Write-Host ("  partition {0} ({1}, {2:N2} GiB) -> FAT32 'ESP' as {3}:" -f $espNum, $espEntry.Name, ($espEntry.Size / [double]1GB), $S) -ForegroundColor Yellow
Write-Host '  Nothing else on the disk is touched.' -ForegroundColor Yellow
if ((Read-Host 'Type YES to continue') -cne 'YES') { Fail 'Cancelled by user' }

Step 'Format + assign letters (diskpart)'
$dp = Join-Path $env:TEMP 'pipa_dp.txt'
$espIdLine = if ($espEntry.TypeGuid -ne $script:PipaGptTypeEsp) {
  "set id=$script:PipaGptTypeEsp"
} else {
  ''
}
$dpLines = @(
  "select disk $n",
  "select partition $winNum",
  'format fs=ntfs quick label=Windows',
  "assign letter=$W",
  "select partition $espNum",
  'format fs=fat32 quick label=ESP'
)
if ($espIdLine) { $dpLines += $espIdLine }
$dpLines += @(
  "assign letter=$S",
  'exit'
)
$dpLines | Set-Content -Encoding ASCII $dp
diskpart /s $dp | Write-Host
if (-not (Test-Path "${W}:\") -or -not (Test-Path "${S}:\")) { Fail 'Drive letters not available after diskpart' }

Step "Apply image (index $idx) to ${W}:  -- this takes 15-40 min"
dism /English /Apply-Image /ImageFile:$wim /Index:$idx /ApplyDir:"${W}:\"
if ($LASTEXITCODE -ne 0) { Fail "DISM apply failed ($LASTEXITCODE)" }

Step 'Unattend + offline registry'
New-Item -ItemType Directory -Force "${W}:\Windows\Panther" | Out-Null
Copy-Item (Join-Path $root 'unattend.xml') "${W}:\Windows\Panther\unattend.xml" -Force
reg load HKLM\PIPA_SYS "${W}:\Windows\System32\config\SYSTEM" | Write-Host
reg add HKLM\PIPA_SYS\ControlSet001\Control\USB /v OsDefaultRoleSwitchMode /t REG_DWORD /d 1 /f | Write-Host
reg add HKLM\PIPA_SYS\ControlSet001\Control\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f | Write-Host
[gc]::Collect(); Start-Sleep 2
reg unload HKLM\PIPA_SYS | Write-Host

Step 'Boot files (bcdboot) + BCD options'
bcdboot "${W}:\Windows" /s "${S}:" /f UEFI | Write-Host
if ($LASTEXITCODE -ne 0) { Fail "bcdboot failed ($LASTEXITCODE)" }
$bcd = "${S}:\EFI\Microsoft\Boot\BCD"
bcdedit /store $bcd /set '{default}' testsigning on       | Write-Host
bcdedit /store $bcd /set '{default}' nointegritychecks on | Write-Host
bcdedit /store $bcd /set '{default}' recoveryenabled no   | Write-Host
bcdedit /store $bcd /set '{default}' bootstatuspolicy IgnoreAllFailures | Write-Host
bcdedit /store $bcd /enum all | Write-Host

Step 'Detach drive letters'
@"
select disk $n
select partition $winNum
remove letter=$W
select partition $espNum
remove letter=$S
exit
"@ | Set-Content -Encoding ASCII $dp
diskpart /s $dp | Write-Host

Write-Host "`nINSTALL COMPLETE" -ForegroundColor Green
Stop-Transcript | Out-Null
Read-Host 'Press Enter to close'
