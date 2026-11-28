# Shared 4K-sector GPT discovery and partition helpers for Xiaomi Pad 6 (pipa).
# Dynamically supports 128 GB, 256 GB, and 512 GB UFS LUN0 variants without
# hardcoded disk sizes or fixed partition numbers.

$script:PipaGptTypeEsp       = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b'
$script:PipaGptTypeBasicData = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7'
$script:PipaMinDiskBytes     = [int64]95000000000
$script:PipaMaxDiskBytes     = [int64]600000000000
$script:PipaMinWinBytes      = [int64]21474836480   # 20 GiB
$script:PipaMinEspBytes      = [int64]104857600     # 100 MiB (FAT32 on 4K sectors needs >= 260 MiB)
$script:PipaMaxEspBytes      = [int64]4294967296    # 4 GiB
$script:Pipa1MiBBytes        = [int64]1048576

$script:PipaSignatureNames = @(
  'persist', 'super', 'misc', 'metadata', 'userdata', 'esp', 'win', 'frp', 'keystore', 'ssd'
)

$script:PipaProtectedNames = @(
  'persist', 'persistbak', 'modem_a', 'modem_b', 'modemst1', 'modemst2',
  'fsc', 'fsg', 'boot_a', 'boot_b', 'dtbo_a', 'dtbo_b',
  'vbmeta_a', 'vbmeta_b', 'vbmeta_system_a', 'vbmeta_system_b',
  'super', 'metadata', 'misc', 'keystore', 'frp', 'ssd',
  'rawdump', 'logfs', 'logdump', 'spunvm', 'cust', 'cache', 'userdata',
  'tz_a', 'tz_b', 'xbl_a', 'xbl_b', 'abl_a', 'abl_b',
  'dsp_a', 'dsp_b', 'bluetooth_a', 'bluetooth_b', 'devcfg_a', 'devcfg_b',
  'hyp_a', 'hyp_b', 'aop_a', 'aop_b', 'qupfw_a', 'qupfw_b',
  'uefisecapp_a', 'uefisecapp_b', 'imagefv_a', 'imagefv_b',
  'featenabler_a', 'featenabler_b', 'keymaster_a', 'keymaster_b',
  'ddr', 'cdt', 'limit', 'secdata', 'devinfo', 'dip', 'apdp', 'msadp',
  'storsec', 'catefv', 'catecontentfv', 'cateloader', 'vm-bootsys_a', 'vm-bootsys_b'
)

function Ensure-PipaDiskNativeHelpers {
  if (-not ('PipaGptCrc' -as [type])) {
    Add-Type @"
using System;

public static class PipaGptCrc {
  private static readonly uint[] Table = BuildTable();

  private static uint[] BuildTable() {
    uint[] t = new uint[256];
    for (uint i = 0; i < 256; i++) {
      uint c = i;
      for (int k = 0; k < 8; k++) {
        c = ((c & 1u) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
      }
      t[i] = c;
    }
    return t;
  }

  public static uint Compute(byte[] data, int offset, int length) {
    uint c = 0xFFFFFFFFu;
    int end = offset + length;
    for (int i = offset; i < end; i++) {
      c = Table[(c ^ data[i]) & 0xFFu] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFu;
  }
}
"@
  }
}

function Get-PipaStorageVariantName {
  param([Parameter(Mandatory = $true)][int64]$DiskBytes)
  if ($DiskBytes -ge [int64]95000000000  -and $DiskBytes -lt [int64]160000000000) { return '128GB' }
  if ($DiskBytes -ge [int64]160000000000 -and $DiskBytes -lt [int64]320000000000) { return '256GB' }
  if ($DiskBytes -ge [int64]320000000000 -and $DiskBytes -le [int64]600000000000) { return '512GB' }
  return ("Unknown ({0:N2} GiB)" -f ($DiskBytes / [double]1GB))
}

function Read-PipaExactBytes {
  param(
    [Parameter(Mandatory = $true)][System.IO.Stream]$Stream,
    [Parameter(Mandatory = $true)][int64]$Offset,
    [Parameter(Mandatory = $true)][int]$Length
  )
  $Stream.Position = $Offset
  $buf = New-Object byte[] $Length
  $read = 0
  while ($read -lt $Length) {
    $n = $Stream.Read($buf, $read, ($Length - $read))
    if ($n -le 0) { break }
    $read += $n
  }
  if ($read -ne $Length) {
    throw "Short raw disk read at offset $Offset (expected $Length bytes, got $read)"
  }
  return $buf
}

function Read-PipaRawGpt {
  param(
    [Parameter(Mandatory = $true)][int]$DiskNumber,
    [int]$LogicalSectorSize = 4096
  )

  Ensure-PipaDiskNativeHelpers

  if ($LogicalSectorSize -ne 4096) {
    throw "Unsupported logical sector size $LogicalSectorSize on disk $DiskNumber (expected 4096)"
  }

  $rawPath = "\\.\PHYSICALDRIVE$DiskNumber"
  $fs = $null
  try {
    $fs = [System.IO.File]::Open(
      $rawPath,
      [System.IO.FileMode]::Open,
      [System.IO.FileAccess]::Read,
      [System.IO.FileShare]::ReadWrite
    )

    # LBA 0: Protective MBR
    $lba0 = Read-PipaExactBytes -Stream $fs -Offset 0 -Length $LogicalSectorSize
    if ($lba0[510] -ne 0x55 -or $lba0[511] -ne 0xAA) {
      throw "Disk $DiskNumber missing MBR signature 0x55AA at LBA 0"
    }
    $hasProtective = $false
    for ($m = 0; $m -lt 4; $m++) {
      $pOff = 446 + ($m * 16)
      if ($lba0[$pOff + 4] -eq 0xEE) {
        $hasProtective = $true
        break
      }
    }
    if (-not $hasProtective) {
      throw "Disk $DiskNumber does not have a GPT protective (0xEE) MBR record"
    }

    # LBA 1: Primary GPT header
    $lba1 = Read-PipaExactBytes -Stream $fs -Offset $LogicalSectorSize -Length $LogicalSectorSize
    $sig = [System.Text.Encoding]::ASCII.GetString($lba1, 0, 8)
    if ($sig -ne 'EFI PART') {
      throw "Disk $DiskNumber missing 'EFI PART' GPT signature at LBA 1"
    }

    $headerSize = [BitConverter]::ToUInt32($lba1, 12)
    if ($headerSize -lt 92 -or $headerSize -gt $LogicalSectorSize) {
      throw "Disk $DiskNumber invalid GPT HeaderSize: $headerSize"
    }
    $storedHeaderCrc = [BitConverter]::ToUInt32($lba1, 16)
    $hdrCopy = New-Object byte[] $headerSize
    [Array]::Copy($lba1, 0, $hdrCopy, 0, $headerSize)
    $hdrCopy[16] = 0; $hdrCopy[17] = 0; $hdrCopy[18] = 0; $hdrCopy[19] = 0
    $calcHeaderCrc = [PipaGptCrc]::Compute($hdrCopy, 0, [int]$headerSize)
    if ($calcHeaderCrc -ne $storedHeaderCrc) {
      throw ("Disk {0} primary GPT header CRC32 mismatch (stored 0x{1:X8} != computed 0x{2:X8})" -f $DiskNumber, $storedHeaderCrc, $calcHeaderCrc)
    }

    $myLba            = [BitConverter]::ToUInt64($lba1, 24)
    $alternateLba     = [BitConverter]::ToUInt64($lba1, 32)
    $firstUsableLba   = [BitConverter]::ToUInt64($lba1, 40)
    $lastUsableLba    = [BitConverter]::ToUInt64($lba1, 48)
    $diskGuidBytes    = New-Object byte[] 16
    [Array]::Copy($lba1, 56, $diskGuidBytes, 0, 16)
    $diskGuid         = ([Guid]::new($diskGuidBytes)).ToString().ToLowerInvariant()
    $partEntryLba     = [BitConverter]::ToUInt64($lba1, 72)
    $numEntries       = [BitConverter]::ToUInt32($lba1, 80)
    $entrySize        = [BitConverter]::ToUInt32($lba1, 84)
    $storedEntriesCrc = [BitConverter]::ToUInt32($lba1, 88)

    if ($entrySize -lt 128 -or ($entrySize % 8) -ne 0 -or $numEntries -eq 0 -or $numEntries -gt 1024) {
      throw "Disk $DiskNumber invalid GPT entry geometry (num=$numEntries, size=$entrySize)"
    }

    $arrayBytes = [int64]$numEntries * [int64]$entrySize
    $readSectors = [int][Math]::Ceiling($arrayBytes / [double]$LogicalSectorSize)
    $rawEntries = Read-PipaExactBytes -Stream $fs -Offset ([int64]$partEntryLba * $LogicalSectorSize) -Length ($readSectors * $LogicalSectorSize)
    $calcEntriesCrc = [PipaGptCrc]::Compute($rawEntries, 0, [int]$arrayBytes)
    if ($calcEntriesCrc -ne $storedEntriesCrc) {
      throw ("Disk {0} GPT partition array CRC32 mismatch (stored 0x{1:X8} != computed 0x{2:X8})" -f $DiskNumber, $storedEntriesCrc, $calcEntriesCrc)
    }

    $entries = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $numEntries; $i++) {
      $off = $i * [int]$entrySize
      $tBytes = New-Object byte[] 16
      [Array]::Copy($rawEntries, $off, $tBytes, 0, 16)
      $typeGuidObj = [Guid]::new($tBytes)
      if ($typeGuidObj -eq [Guid]::Empty) { continue }

      $uBytes = New-Object byte[] 16
      [Array]::Copy($rawEntries, $off + 16, $uBytes, 0, 16)
      $uniqueGuidObj = [Guid]::new($uBytes)

      $firstLba = [BitConverter]::ToUInt64($rawEntries, $off + 32)
      $lastLba  = [BitConverter]::ToUInt64($rawEntries, $off + 40)
      $attrs    = [BitConverter]::ToUInt64($rawEntries, $off + 48)
      $nameRaw  = [System.Text.Encoding]::Unicode.GetString($rawEntries, $off + 56, 72)
      $nulIdx   = $nameRaw.IndexOf([char]0)
      $name     = if ($nulIdx -ge 0) { $nameRaw.Substring(0, $nulIdx) } else { $nameRaw }

      $byteOffset = [int64]$firstLba * [int64]$LogicalSectorSize
      $byteSize   = ([int64]($lastLba - $firstLba) + [int64]1) * [int64]$LogicalSectorSize

      $entries.Add([pscustomobject]@{
        Slot       = $i + 1
        TypeGuid   = $typeGuidObj.ToString().ToLowerInvariant()
        UniqueGuid = $uniqueGuidObj.ToString().ToLowerInvariant()
        FirstLba   = [int64]$firstLba
        LastLba    = [int64]$lastLba
        Offset     = $byteOffset
        Size       = $byteSize
        Attributes = $attrs
        Name       = $name
      })
    }

    return [pscustomobject]@{
      DiskNumber         = $DiskNumber
      LogicalSectorSize  = $LogicalSectorSize
      MyLba              = [int64]$myLba
      AlternateLba       = [int64]$alternateLba
      FirstUsableLba     = [int64]$firstUsableLba
      LastUsableLba      = [int64]$lastUsableLba
      DiskGuid           = $diskGuid
      PartitionEntryLba  = [int64]$partEntryLba
      NumPartitionEntries = [int]$numEntries
      SizeOfPartitionEntry = [int]$entrySize
      Entries            = @($entries)
    }
  }
  finally {
    if ($fs) { $fs.Dispose() }
  }
}

function Test-PipaGptSignature {
  param([Parameter(Mandatory = $true)]$Gpt)
  $names = @($Gpt.Entries | ForEach-Object { $_.Name.ToLowerInvariant() })
  $hits = 0
  foreach ($sig in $script:PipaSignatureNames) {
    if ($names -contains $sig) { $hits++ }
  }
  $hasCriticalAnchor = ($names -contains 'persist') -or ($names -contains 'super') -or ($names -contains 'misc')
  return ($hasCriticalAnchor -and ($hits -ge 2))
}

function Find-PipaDisk {
  param(
    [string]$BusType = 'USB',
    [switch]$Quiet
  )

  Update-HostStorageCache
  $rawCandidates = @(
    Get-Disk | Where-Object {
      $_.BusType -eq $BusType -and
      $_.LogicalSectorSize -eq 4096 -and
      $_.PartitionStyle -eq 'GPT' -and
      $_.Size -ge $script:PipaMinDiskBytes -and
      $_.Size -le $script:PipaMaxDiskBytes
    }
  )

  $verified = @()
  $errors = @()
  foreach ($d in $rawCandidates) {
    try {
      $gpt = Read-PipaRawGpt -DiskNumber $d.Number -LogicalSectorSize $d.LogicalSectorSize
      if (Test-PipaGptSignature -Gpt $gpt) {
        $winParts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue)
        $variant = Get-PipaStorageVariantName -DiskBytes ([int64]$d.Size)
        $verified += [pscustomobject]@{
          Disk               = $d
          DiskNumber         = [int]$d.Number
          FriendlyName       = $d.FriendlyName
          BusType            = $d.BusType
          Size               = [int64]$d.Size
          Variant            = $variant
          LogicalSectorSize  = [int]$d.LogicalSectorSize
          PhysicalSectorSize = [int]$d.PhysicalSectorSize
          Gpt                = $gpt
          WinPartitions      = $winParts
        }
      }
    } catch {
      $errors += "Disk $($d.Number): $($_.Exception.Message)"
    }
  }

  if ($verified.Count -eq 0) {
    if (-not $Quiet -and $errors.Count -gt 0) {
      Write-Host ("Disk inspection notes: " + ($errors -join '; ')) -ForegroundColor Yellow
    }
    return $null
  }
  if ($verified.Count -gt 1) {
    $desc = ($verified | ForEach-Object { "Disk $($_.DiskNumber) ($($_.Variant), $($_.Size) bytes)" }) -join ', '
    throw "Multiple candidate Xiaomi Pad 6 (pipa) UFS GPT disks detected ($desc). Disconnect extra devices and retry."
  }
  return $verified[0]
}

function Test-PipaPartitionNonOverlapping {
  param(
    [Parameter(Mandatory = $true)]$TargetEntry,
    [Parameter(Mandatory = $true)]$AllEntries
  )
  foreach ($e in $AllEntries) {
    if ($e.Slot -eq $TargetEntry.Slot) { continue }
    $overlap = ($TargetEntry.FirstLba -le $e.LastLba) -and ($e.FirstLba -le $TargetEntry.LastLba)
    if ($overlap) {
      throw "GPT overlap detected between '$($TargetEntry.Name)' (slot $($TargetEntry.Slot)) and '$($e.Name)' (slot $($e.Slot))"
    }
  }
}

function Match-WindowsPartition {
  param(
    [Parameter(Mandatory = $true)]$PipaDisk,
    [Parameter(Mandatory = $true)]$GptEntry
  )
  $byOffset = @($PipaDisk.WinPartitions | Where-Object { [int64]$_.Offset -eq [int64]$GptEntry.Offset })
  if ($byOffset.Count -eq 1) { return $byOffset[0] }

  $byGuid = @($PipaDisk.WinPartitions | Where-Object {
    $_.Guid -and ($_.Guid.Trim('{}').ToLowerInvariant() -eq $GptEntry.UniqueGuid)
  })
  if ($byGuid.Count -eq 1) { return $byGuid[0] }

  return $null
}

function Format-PipaLayoutSummary {
  param([Parameter(Mandatory = $true)]$PipaDisk)
  $tail = @($PipaDisk.Gpt.Entries | Select-Object -Last 8 | ForEach-Object {
    "{0}[slot {1}: {2:N2} GiB]" -f $_.Name, $_.Slot, ($_.Size / [double]1GB)
  })
  return ($tail -join ', ')
}

function Resolve-PipaPartitions {
  param(
    [Parameter(Mandatory = $true)]$PipaDisk,
    [switch]$RequireEsp,
    [switch]$RequireWin
  )

  $entries = $PipaDisk.Gpt.Entries
  $userdataEntry = @($entries | Where-Object { $_.Name.ToLowerInvariant() -eq 'userdata' }) | Select-Object -First 1

  # Resolve ESP dynamically by GPT name first, then by EFI System Partition GUID
  $espCandidates = @($entries | Where-Object { $_.Name.ToLowerInvariant() -in @('esp', 'efi', 'uefi_esp') })
  if ($espCandidates.Count -eq 0) {
    $espCandidates = @($entries | Where-Object {
      ($_.TypeGuid -eq $script:PipaGptTypeEsp) -and
      ($script:PipaProtectedNames -notcontains $_.Name.ToLowerInvariant()) -and
      $_.Size -ge $script:PipaMinEspBytes -and
      $_.Size -le $script:PipaMaxEspBytes
    })
  }
  if ($espCandidates.Count -gt 1) {
    throw "Multiple ESP partition candidates found on Disk $($PipaDisk.DiskNumber). Aborting."
  }
  $espEntry = if ($espCandidates.Count -eq 1) { $espCandidates[0] } else { $null }

  # Resolve Windows partition dynamically by GPT name first, then by large Basic Data partition
  $winCandidates = @($entries | Where-Object { $_.Name.ToLowerInvariant() -in @('win', 'windows', 'win11', 'woa') })
  if ($winCandidates.Count -eq 0) {
    $winCandidates = @($entries | Where-Object {
      ($_.TypeGuid -eq $script:PipaGptTypeBasicData) -and
      ($script:PipaProtectedNames -notcontains $_.Name.ToLowerInvariant()) -and
      (-not $espEntry -or $_.Slot -ne $espEntry.Slot) -and
      $_.Size -ge $script:PipaMinWinBytes
    })
  }
  if ($winCandidates.Count -gt 1) {
    throw "Multiple Windows partition candidates found on Disk $($PipaDisk.DiskNumber). Name the target GPT partition 'win' and retry."
  }
  $winEntry = if ($winCandidates.Count -eq 1) { $winCandidates[0] } else { $null }

  if ($RequireEsp -and -not $espEntry) {
    $summary = Format-PipaLayoutSummary $PipaDisk
    throw "GPT partition 'esp' was not found on Disk $($PipaDisk.DiskNumber) ($($PipaDisk.Variant)). Split 'userdata' into 'esp' + 'win' first (e.g. via scripts/linux/install_woa_pipa.py). Tail partitions: $summary"
  }
  if ($RequireWin -and -not $winEntry) {
    $summary = Format-PipaLayoutSummary $PipaDisk
    throw "GPT partition 'win' was not found on Disk $($PipaDisk.DiskNumber) ($($PipaDisk.Variant)). Split 'userdata' into 'esp' + 'win' first (e.g. via scripts/linux/install_woa_pipa.py). Tail partitions: $summary"
  }

  $espWinPart = $null
  $winWinPart = $null

  if ($espEntry) {
    if ($script:PipaProtectedNames -contains $espEntry.Name.ToLowerInvariant()) {
      throw "Refusing protected partition '$($espEntry.Name)' as ESP"
    }
    if (($espEntry.Offset % [int64]4096) -ne 0 -or ($espEntry.Size % [int64]4096) -ne 0) {
      throw "ESP partition '$($espEntry.Name)' is not 4096-byte sector aligned"
    }
    if ($espEntry.Size -lt $script:PipaMinEspBytes -or $espEntry.Size -gt $script:PipaMaxEspBytes) {
      throw ("ESP partition '{0}' size {1} bytes is outside safe bounds ({2}..{3})" -f $espEntry.Name, $espEntry.Size, $script:PipaMinEspBytes, $script:PipaMaxEspBytes)
    }
    Test-PipaPartitionNonOverlapping -TargetEntry $espEntry -AllEntries $entries
    $espWinPart = Match-WindowsPartition -PipaDisk $PipaDisk -GptEntry $espEntry
    if ($RequireEsp -and -not $espWinPart) {
      throw "Windows Storage API did not expose ESP GPT partition '$($espEntry.Name)' (offset $($espEntry.Offset))."
    }
  }

  if ($winEntry) {
    if ($script:PipaProtectedNames -contains $winEntry.Name.ToLowerInvariant()) {
      throw "Refusing protected partition '$($winEntry.Name)' as Windows target"
    }
    if (($winEntry.Offset % [int64]4096) -ne 0 -or ($winEntry.Size % [int64]4096) -ne 0) {
      throw "Windows partition '$($winEntry.Name)' is not 4096-byte sector aligned"
    }
    if ($winEntry.Size -lt $script:PipaMinWinBytes) {
      throw ("Windows partition '{0}' size {1:N2} GiB is below the 20 GiB minimum" -f $winEntry.Name, ($winEntry.Size / [double]1GB))
    }
    if (($winEntry.Offset % $script:Pipa1MiBBytes) -ne 0) {
      Write-Host ("WARNING: Windows partition '{0}' offset {1} is not 1 MiB aligned" -f $winEntry.Name, $winEntry.Offset) -ForegroundColor Yellow
    }
    Test-PipaPartitionNonOverlapping -TargetEntry $winEntry -AllEntries $entries
    $winWinPart = Match-WindowsPartition -PipaDisk $PipaDisk -GptEntry $winEntry
    if ($RequireWin -and -not $winWinPart) {
      throw "Windows Storage API did not expose Windows GPT partition '$($winEntry.Name)' (offset $($winEntry.Offset))."
    }
  }

  if ($espEntry -and $winEntry -and ($espEntry.Slot -eq $winEntry.Slot)) {
    throw "ESP and Windows resolved to the same GPT slot ($($espEntry.Slot)). Aborting."
  }

  return [pscustomobject]@{
    EspEntry     = $espEntry
    EspPartition = $espWinPart
    WinEntry     = $winEntry
    WinPartition = $winWinPart
    Userdata     = $userdataEntry
  }
}

function Get-FreeDriveLetter {
  param([string[]]$Preferred = @('W', 'V', 'U', 'R', 'Q', 'P'))
  $used = @((Get-PSDrive -PSProvider FileSystem).Name)
  return ($Preferred | Where-Object { $used -notcontains $_ } | Select-Object -First 1)
}

function Mount-PipaPartitionAccessPath {
  param(
    [Parameter(Mandatory = $true)][int]$DiskNumber,
    [Parameter(Mandatory = $true)]$Partition,
    [string[]]$PreferredLetters = @('W', 'V', 'U', 'R', 'Q', 'P')
  )

  $existing = $Partition.DriveLetter
  if ($existing -and [int][char]$existing -ne 0) {
    $letter = [string]$existing
    Write-Host "Reusing existing drive letter ${letter}: (partition $($Partition.PartitionNumber))"
    return [pscustomobject]@{
      DriveLetter     = $letter
      AddedByScript   = $false
      PartitionNumber = [int]$Partition.PartitionNumber
    }
  }

  $letter = Get-FreeDriveLetter -Preferred $PreferredLetters
  if (-not $letter) {
    throw "No free drive letter available among: $($PreferredLetters -join ', ')"
  }

  Add-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $Partition.PartitionNumber -AccessPath "${letter}:\"
  Start-Sleep 2
  return [pscustomobject]@{
    DriveLetter     = $letter
    AddedByScript   = $true
    PartitionNumber = [int]$Partition.PartitionNumber
  }
}

function Dismount-PipaPartitionAccessPath {
  param(
    [Parameter(Mandatory = $true)][int]$DiskNumber,
    [Parameter(Mandatory = $true)][int]$PartitionNumber,
    [string]$DriveLetter,
    [bool]$AddedByScript
  )
  if ($AddedByScript -and $DiskNumber -ge 0 -and $PartitionNumber -gt 0 -and $DriveLetter) {
    try {
      Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -AccessPath "${DriveLetter}:\" -ErrorAction SilentlyContinue
    } catch {}
  }
}
