#!/usr/bin/env python3
"""Pad-only / Linux-host installer for Windows 11 ARM64 on Xiaomi Pad 6 (pipa).

Works over USB Mass Storage (AutoMassStorageDxe or Android/recovery msc_sda.sh)
against 4096-byte logical/physical sector UFS LUN0 disks across 128 GB, 256 GB,
and 512 GB pipa hardware variants.

SAFETY:
  - Defaults to --dry-run (strictly read-only inspection and layout planning).
  - Requires explicit --apply or --execute to write GPT, format, apply WIM, or
    write UEFI boot files.
  - Refuses non-4096-byte logical sector devices, mounted target partitions,
    or disks missing Xiaomi Pad 6 / Qualcomm UFS GPT signature partitions.
"""

import sys

sys.dont_write_bytecode = True

import argparse
import datetime
import fcntl
import json
import os
import shutil
import stat
import struct
import subprocess
import tempfile
import time
import uuid
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import stage_drivers_offline  # noqa: E402

SECTOR_SIZE = 4096
ALIGN_BYTES = 1048576  # 1 MiB
ALIGN_SECTORS = ALIGN_BYTES // SECTOR_SIZE  # 256 sectors
GPT_HEADER_FMT = "<8sIIIIQQQQ16sQIII"
GPT_HEADER_SIZE = struct.calcsize(GPT_HEADER_FMT)  # 92 bytes
GPT_ENTRY_FMT = "<16s16sQQQ72s"
GPT_ENTRY_SIZE = struct.calcsize(GPT_ENTRY_FMT)  # 128 bytes
GPT_MAGIC = b"EFI PART"

GPT_TYPE_UNUSED = uuid.UUID(int=0)
GPT_TYPE_ESP = uuid.UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
GPT_TYPE_BASIC_DATA = uuid.UUID("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")

MIN_DISK_BYTES = 95_000_000_000
MAX_DISK_BYTES = 600_000_000_000
MIN_ESP_MIB = 260  # Minimum FAT32 size on 4096-byte sectors (>= 65525 clusters)
MAX_ESP_MIB = 4096
MIN_WIN_GIB = 20.0
MIN_KEEP_USERDATA_GIB = 8.0

PIPA_SIGNATURE_NAMES = {
    "persist",
    "super",
    "misc",
    "metadata",
    "userdata",
    "esp",
    "win",
    "frp",
    "keystore",
    "ssd",
}

PROTECTED_PARTITIONS = {
    "persist",
    "persistbak",
    "modem_a",
    "modem_b",
    "modemst1",
    "modemst2",
    "fsc",
    "fsg",
    "boot_a",
    "boot_b",
    "dtbo_a",
    "dtbo_b",
    "vbmeta_a",
    "vbmeta_b",
    "vbmeta_system_a",
    "vbmeta_system_b",
    "super",
    "metadata",
    "misc",
    "keystore",
    "frp",
    "ssd",
    "rawdump",
    "logfs",
    "logdump",
    "spunvm",
    "cust",
    "cache",
    "tz_a",
    "tz_b",
    "xbl_a",
    "xbl_b",
    "abl_a",
    "abl_b",
    "dsp_a",
    "dsp_b",
    "bluetooth_a",
    "bluetooth_b",
    "devcfg_a",
    "devcfg_b",
    "hyp_a",
    "hyp_b",
    "aop_a",
    "aop_b",
    "qupfw_a",
    "qupfw_b",
    "uefisecapp_a",
    "uefisecapp_b",
    "imagefv_a",
    "imagefv_b",
    "featenabler_a",
    "featenabler_b",
    "keymaster_a",
    "keymaster_b",
    "ddr",
    "cdt",
    "limit",
    "secdata",
    "devinfo",
    "dip",
    "apdp",
    "msadp",
    "storsec",
    "catefv",
    "catecontentfv",
    "cateloader",
    "vm-bootsys_a",
    "vm-bootsys_b",
}

BLKSSZGET = 0x1268
BLKGETSIZE64 = 0x80081272

BOOTMGR_GUID = "{9dea862c-5cdd-4e70-acc1-f32b344d4795}"


def crc32_u32(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def align_up(val: int, align: int) -> int:
    return ((val + align - 1) // align) * align


def align_down(val: int, align: int) -> int:
    return (val // align) * align


def classify_variant(disk_bytes: int) -> str:
    if 95_000_000_000 <= disk_bytes < 160_000_000_000:
        return "128GB"
    if 160_000_000_000 <= disk_bytes < 320_000_000_000:
        return "256GB"
    if 320_000_000_000 <= disk_bytes <= 600_000_000_000:
        return "512GB"
    return f"Custom ({disk_bytes / (1024 ** 3):.2f} GiB)"


def parse_size_bytes(spec: str) -> int:
    s = spec.strip().upper()
    multipliers = [
        ("GIB", 1024 ** 3),
        ("MIB", 1024 ** 2),
        ("KIB", 1024),
        ("GB", 1000 ** 3),
        ("MB", 1000 ** 2),
        ("G", 1024 ** 3),
        ("M", 1024 ** 2),
        ("B", 1),
    ]
    for suffix, mult in multipliers:
        if s.endswith(suffix):
            num = float(s[: -len(suffix)].strip())
            if num <= 0:
                raise ValueError(f"Size must be positive: {spec}")
            return int(num * mult)
    val = int(s)
    if val <= 0:
        raise ValueError(f"Size must be positive: {spec}")
    return val


@dataclass
class TargetGeometry:
    path: Path
    is_block_device: bool
    total_bytes: int
    total_sectors: int
    logical_sector_size: int
    physical_sector_size: int
    variant: str


def detect_target_geometry(target: Path) -> TargetGeometry:
    if not target.exists():
        raise FileNotFoundError(f"Target path does not exist: {target}")
    st = os.stat(target)
    is_blk = stat.S_ISBLK(st.st_mode)

    if is_blk:
        real_dev = target.resolve()
        dev_name = real_dev.name
        sys_dir = Path("/sys/class/block") / dev_name
        if (sys_dir / "partition").exists():
            raise ValueError(f"Target {target} is a partition, not the whole UFS LUN0 disk (e.g., /dev/sdX).")
        queue_dir = sys_dir / "queue"
        with open(real_dev, "rb") as fd:
            lbs_ioctl = struct.unpack("I", fcntl.ioctl(fd.fileno(), BLKSSZGET, b"\x00" * 4))[0]
            size_ioctl = struct.unpack("Q", fcntl.ioctl(fd.fileno(), BLKGETSIZE64, b"\x00" * 8))[0]
        logical = int((queue_dir / "logical_block_size").read_text().strip()) if (queue_dir / "logical_block_size").is_file() else lbs_ioctl
        physical = int((queue_dir / "physical_block_size").read_text().strip()) if (queue_dir / "physical_block_size").is_file() else logical
        total_bytes = size_ioctl
    else:
        total_bytes = st.st_size
        logical = SECTOR_SIZE
        physical = SECTOR_SIZE

    if logical != SECTOR_SIZE:
        raise ValueError(
            f"Target {target} has logical sector size {logical} bytes; Xiaomi Pad 6 (pipa) UFS LUN0 requires {SECTOR_SIZE}-byte sectors."
        )
    if total_bytes < MIN_DISK_BYTES or total_bytes > MAX_DISK_BYTES:
        raise ValueError(
            f"Target {target} size {total_bytes} bytes ({total_bytes / (1024**3):.2f} GiB) is outside 128/256/512 GB pipa UFS bounds."
        )
    if total_bytes % SECTOR_SIZE != 0:
        raise ValueError(f"Target size {total_bytes} is not a multiple of {SECTOR_SIZE}")

    return TargetGeometry(
        path=target,
        is_block_device=is_blk,
        total_bytes=total_bytes,
        total_sectors=total_bytes // SECTOR_SIZE,
        logical_sector_size=logical,
        physical_sector_size=physical,
        variant=classify_variant(total_bytes),
    )


def ensure_unmounted(device: Path) -> None:
    real_prefix = str(device.resolve())
    mounts = Path("/proc/mounts").read_text(encoding="utf-8", errors="ignore").splitlines()
    active: List[str] = []
    for line in mounts:
        cols = line.split()
        if len(cols) >= 2 and (cols[0] == real_prefix or cols[0].startswith(real_prefix)):
            active.append(f"{cols[0]} -> {cols[1]}")
    if active:
        raise RuntimeError("Target device has mounted partitions; unmount first:\n  " + "\n  ".join(active))


@dataclass
class GptEntry:
    slot: int  # 1-based
    type_guid: uuid.UUID
    unique_guid: uuid.UUID
    first_lba: int
    last_lba: int
    attributes: int
    name: str

    @property
    def sector_count(self) -> int:
        return self.last_lba - self.first_lba + 1

    @property
    def byte_offset(self) -> int:
        return self.first_lba * SECTOR_SIZE

    @property
    def byte_size(self) -> int:
        return self.sector_count * SECTOR_SIZE

    def is_empty(self) -> bool:
        return self.type_guid == GPT_TYPE_UNUSED

    def pack(self) -> bytes:
        if self.is_empty():
            return b"\x00" * GPT_ENTRY_SIZE
        name_bytes = self.name[:35].encode("utf-16-le")
        name_field = name_bytes.ljust(72, b"\x00")
        return struct.pack(
            GPT_ENTRY_FMT,
            self.type_guid.bytes_le,
            self.unique_guid.bytes_le,
            self.first_lba,
            self.last_lba,
            self.attributes,
            name_field,
        )


@dataclass
class GptHeader:
    revision: int
    header_size: int
    header_crc32: int
    reserved: int
    my_lba: int
    alternate_lba: int
    first_usable_lba: int
    last_usable_lba: int
    disk_guid: uuid.UUID
    partition_entry_lba: int
    num_partition_entries: int
    size_of_partition_entry: int
    partition_entry_array_crc32: int

    @classmethod
    def unpack(cls, sector: bytes, expected_lba: Optional[int] = None) -> "GptHeader":
        (
            sig,
            rev,
            hsize,
            hcrc,
            res,
            my_lba,
            alt_lba,
            first_u,
            last_u,
            dguid_raw,
            pe_lba,
            num_pe,
            pe_size,
            pe_crc,
        ) = struct.unpack(GPT_HEADER_FMT, sector[:GPT_HEADER_SIZE])

        if sig != GPT_MAGIC:
            raise ValueError(f"Invalid GPT signature {sig!r} (expected {GPT_MAGIC!r})")
        if hsize < GPT_HEADER_SIZE or hsize > SECTOR_SIZE:
            raise ValueError(f"Invalid GPT header size: {hsize}")
        zeroed = bytearray(sector[:hsize])
        zeroed[16:20] = b"\x00\x00\x00\x00"
        calc_crc = crc32_u32(bytes(zeroed))
        if calc_crc != hcrc:
            raise ValueError(f"GPT header CRC32 mismatch at LBA {my_lba}: stored 0x{hcrc:08X} != computed 0x{calc_crc:08X}")
        if expected_lba is not None and my_lba != expected_lba:
            raise ValueError(f"GPT header my_lba={my_lba} does not match expected LBA {expected_lba}")
        if pe_size != GPT_ENTRY_SIZE:
            raise ValueError(f"Unsupported GPT partition entry size {pe_size} (expected {GPT_ENTRY_SIZE})")

        return cls(
            revision=rev,
            header_size=hsize,
            header_crc32=hcrc,
            reserved=res,
            my_lba=my_lba,
            alternate_lba=alt_lba,
            first_usable_lba=first_u,
            last_usable_lba=last_u,
            disk_guid=uuid.UUID(bytes_le=dguid_raw),
            partition_entry_lba=pe_lba,
            num_partition_entries=num_pe,
            size_of_partition_entry=pe_size,
            partition_entry_array_crc32=pe_crc,
        )

    def pack_sector(self) -> bytes:
        hdr_wo_crc = struct.pack(
            GPT_HEADER_FMT,
            GPT_MAGIC,
            self.revision,
            self.header_size,
            0,
            0,
            self.my_lba,
            self.alternate_lba,
            self.first_usable_lba,
            self.last_usable_lba,
            self.disk_guid.bytes_le,
            self.partition_entry_lba,
            self.num_partition_entries,
            self.size_of_partition_entry,
            self.partition_entry_array_crc32,
        )
        pad = b"\x00" * (self.header_size - GPT_HEADER_SIZE)
        crc = crc32_u32(hdr_wo_crc + pad)
        hdr = struct.pack(
            GPT_HEADER_FMT,
            GPT_MAGIC,
            self.revision,
            self.header_size,
            crc,
            0,
            self.my_lba,
            self.alternate_lba,
            self.first_usable_lba,
            self.last_usable_lba,
            self.disk_guid.bytes_le,
            self.partition_entry_lba,
            self.num_partition_entries,
            self.size_of_partition_entry,
            self.partition_entry_array_crc32,
        ) + pad
        return hdr.ljust(SECTOR_SIZE, b"\x00")


def validate_protective_mbr(lba0: bytes, total_sectors: int) -> None:
    if len(lba0) < 512 or lba0[510:512] != b"\x55\xaa":
        raise ValueError("Missing MBR boot signature 0x55AA at LBA 0")
    found_ee = False
    for i in range(4):
        rec = lba0[446 + i * 16 : 446 + (i + 1) * 16]
        ostype = rec[4]
        if ostype == 0xEE:
            start_lba, size_lba = struct.unpack("<II", rec[8:16])
            expected_size = min(total_sectors - 1, 0xFFFFFFFF)
            if start_lba != 1:
                raise ValueError(f"Protective MBR partition starts at LBA {start_lba} (expected 1)")
            if size_lba != expected_size and size_lba != 0xFFFFFFFF:
                raise ValueError(f"Protective MBR size_lba={size_lba} mismatches disk sectors ({expected_size})")
            found_ee = True
            break
    if not found_ee:
        raise ValueError("LBA 0 does not contain a GPT protective MBR (0xEE) partition entry")


def build_protective_mbr(total_sectors: int) -> bytes:
    buf = bytearray(SECTOR_SIZE)
    size_lba = min(total_sectors - 1, 0xFFFFFFFF)
    # boot=0, start CHS=00 02 00, type=0xEE, end CHS=FF FF FF, start_lba=1, size_lba
    rec = struct.pack("<B3sB3sII", 0x00, b"\x00\x02\x00", 0xEE, b"\xff\xff\xff", 1, size_lba)
    buf[446:462] = rec
    buf[510:512] = b"\x55\xaa"
    return bytes(buf)


class GptDocument:
    def __init__(
        self,
        total_sectors: int,
        lba0: bytes,
        primary: GptHeader,
        backup: GptHeader,
        slots: List[GptEntry],
    ):
        self.total_sectors = total_sectors
        self.lba0 = lba0
        self.primary = primary
        self.backup = backup
        self.slots = slots

    @property
    def active_entries(self) -> List[GptEntry]:
        return [e for e in self.slots if not e.is_empty()]

    @classmethod
    def read_from_path(cls, path: Path, total_sectors: int) -> "GptDocument":
        with open(path, "rb") as f:
            f.seek(0)
            lba0 = f.read(SECTOR_SIZE)
            validate_protective_mbr(lba0, total_sectors)

            lba1 = f.read(SECTOR_SIZE)
            primary = GptHeader.unpack(lba1, expected_lba=1)
            if primary.alternate_lba != total_sectors - 1:
                raise ValueError(
                    f"Primary GPT alternate_lba={primary.alternate_lba} != expected {total_sectors - 1}"
                )

            arr_bytes = primary.num_partition_entries * primary.size_of_partition_entry
            arr_sectors = align_up(arr_bytes, SECTOR_SIZE) // SECTOR_SIZE
            f.seek(primary.partition_entry_lba * SECTOR_SIZE)
            raw_primary_entries = f.read(arr_sectors * SECTOR_SIZE)[:arr_bytes]
            calc_pe_crc = crc32_u32(raw_primary_entries)
            if calc_pe_crc != primary.partition_entry_array_crc32:
                raise ValueError(
                    f"Primary GPT entry array CRC32 mismatch (stored 0x{primary.partition_entry_array_crc32:08X} != 0x{calc_pe_crc:08X})"
                )

            f.seek((total_sectors - 1) * SECTOR_SIZE)
            backup_sec = f.read(SECTOR_SIZE)
            backup = GptHeader.unpack(backup_sec, expected_lba=total_sectors - 1)
            if backup.partition_entry_array_crc32 != primary.partition_entry_array_crc32:
                raise ValueError("Backup GPT entry array CRC32 differs from Primary GPT")

            f.seek(backup.partition_entry_lba * SECTOR_SIZE)
            raw_backup_entries = f.read(arr_sectors * SECTOR_SIZE)[:arr_bytes]
            if raw_backup_entries != raw_primary_entries:
                raise ValueError("Backup GPT partition entries differ from Primary GPT partition entries")

            slots: List[GptEntry] = []
            for idx in range(primary.num_partition_entries):
                chunk = raw_primary_entries[idx * GPT_ENTRY_SIZE : (idx + 1) * GPT_ENTRY_SIZE]
                tg_raw, ug_raw, first_lba, last_lba, attrs, name_raw = struct.unpack(GPT_ENTRY_FMT, chunk)
                tg = uuid.UUID(bytes_le=tg_raw)
                ug = uuid.UUID(bytes_le=ug_raw)
                name = name_raw.decode("utf-16-le", errors="replace").split("\x00", 1)[0]
                slots.append(
                    GptEntry(
                        slot=idx + 1,
                        type_guid=tg,
                        unique_guid=ug,
                        first_lba=first_lba,
                        last_lba=last_lba,
                        attributes=attrs,
                        name=name,
                    )
                )

            doc = cls(total_sectors, lba0, primary, backup, slots)
            doc.validate_layout()
            return doc

    def validate_layout(self) -> None:
        active = self.active_entries
        if not active:
            raise ValueError("GPT contains zero partitions")
        names = {e.name.lower() for e in active}
        if not (names & {"persist", "super", "misc"}) or len(names & PIPA_SIGNATURE_NAMES) < 2:
            raise ValueError(
                "Disk GPT does not contain Xiaomi Pad 6 / Qualcomm UFS signature partitions (persist/super/misc/userdata). Refusing to touch."
            )
        ordered = sorted(active, key=lambda e: e.first_lba)
        prev_end = self.primary.first_usable_lba - 1
        for e in ordered:
            if e.first_lba < self.primary.first_usable_lba or e.last_lba > self.primary.last_usable_lba:
                raise ValueError(
                    f"Partition '{e.name}' (slot {e.slot}) LBAs {e.first_lba}..{e.last_lba} out of usable range {self.primary.first_usable_lba}..{self.primary.last_usable_lba}"
                )
            if e.last_lba < e.first_lba:
                raise ValueError(f"Partition '{e.name}' has last_lba < first_lba")
            if e.first_lba <= prev_end:
                raise ValueError(f"Partition '{e.name}' overlaps preceding partition at LBA {e.first_lba} <= {prev_end}")
            prev_end = e.last_lba

    def clone_with_slots(self, new_slots: List[GptEntry]) -> "GptDocument":
        num_entries = len(new_slots)
        entry_sectors = align_up(num_entries * GPT_ENTRY_SIZE, SECTOR_SIZE) // SECTOR_SIZE
        min_first_usable = 2 + entry_sectors
        max_last_usable = self.total_sectors - 2 - entry_sectors
        if min_first_usable > self.primary.first_usable_lba:
            raise ValueError("Insufficient header gap to expand GPT slot count without moving partition 1")
        if max_last_usable < self.primary.last_usable_lba:
            raise ValueError("Insufficient tail gap to expand backup GPT slot array")

        raw_entries = b"".join(e.pack() for e in new_slots)
        entries_crc = crc32_u32(raw_entries)

        prim = GptHeader(
            revision=self.primary.revision,
            header_size=self.primary.header_size,
            header_crc32=0,
            reserved=0,
            my_lba=1,
            alternate_lba=self.total_sectors - 1,
            first_usable_lba=self.primary.first_usable_lba,
            last_usable_lba=self.primary.last_usable_lba,
            disk_guid=self.primary.disk_guid,
            partition_entry_lba=2,
            num_partition_entries=num_entries,
            size_of_partition_entry=GPT_ENTRY_SIZE,
            partition_entry_array_crc32=entries_crc,
        )
        bak = GptHeader(
            revision=self.backup.revision,
            header_size=self.backup.header_size,
            header_crc32=0,
            reserved=0,
            my_lba=self.total_sectors - 1,
            alternate_lba=1,
            first_usable_lba=self.primary.first_usable_lba,
            last_usable_lba=self.primary.last_usable_lba,
            disk_guid=self.primary.disk_guid,
            partition_entry_lba=self.total_sectors - 1 - entry_sectors,
            num_partition_entries=num_entries,
            size_of_partition_entry=GPT_ENTRY_SIZE,
            partition_entry_array_crc32=entries_crc,
        )
        doc = GptDocument(self.total_sectors, self.lba0, prim, bak, new_slots)
        doc.validate_layout()
        return doc

    def serialize_regions(self) -> Tuple[bytes, bytes, int, bytes, bytes]:
        """Return (primary_header_sector, padded_entries, backup_entries_lba, padded_entries, backup_header_sector)."""
        raw_entries = b"".join(e.pack() for e in self.slots)
        padded_entries = raw_entries.ljust(
            align_up(len(raw_entries), SECTOR_SIZE), b"\x00"
        )
        prim_hdr_sec = self.primary.pack_sector()
        bak_hdr_sec = self.backup.pack_sector()
        # Self-verify unpacked CRC32s before returning
        GptHeader.unpack(prim_hdr_sec, expected_lba=1)
        GptHeader.unpack(bak_hdr_sec, expected_lba=self.total_sectors - 1)
        return prim_hdr_sec, padded_entries, self.backup.partition_entry_lba, padded_entries, bak_hdr_sec

    def write_to_path(self, path: Path) -> None:
        prim_hdr_sec, p_ent, bak_ent_lba, b_ent, bak_hdr_sec = self.serialize_regions()
        with open(path, "r+b") as f:
            f.seek(1 * SECTOR_SIZE)
            f.write(prim_hdr_sec)
            f.seek(self.primary.partition_entry_lba * SECTOR_SIZE)
            f.write(p_ent)
            f.seek(bak_ent_lba * SECTOR_SIZE)
            f.write(b_ent)
            f.seek((self.total_sectors - 1) * SECTOR_SIZE)
            f.write(bak_hdr_sec)
            f.flush()
            os.fsync(f.fileno())


@dataclass
class InstallPlan:
    mode_used: str
    gpt_modified: bool
    new_gpt: GptDocument
    esp_entry: GptEntry
    win_entry: GptEntry
    userdata_entry: Optional[GptEntry]
    notes: List[str]


def _next_free_slots(slots: List[GptEntry], needed: int, primary: GptHeader, total_sectors: int) -> Tuple[List[GptEntry], List[int]]:
    work = [
        GptEntry(
            slot=e.slot,
            type_guid=e.type_guid,
            unique_guid=e.unique_guid,
            first_lba=e.first_lba,
            last_lba=e.last_lba,
            attributes=e.attributes,
            name=e.name,
        )
        for e in slots
    ]
    free_indices = [i for i, e in enumerate(work) if e.is_empty()]
    if len(free_indices) < needed:
        # Try expanding num_partition_entries within existing header/tail usable gap
        max_slots_front = ((primary.first_usable_lba - 2) * SECTOR_SIZE) // GPT_ENTRY_SIZE
        max_slots_back = ((total_sectors - 1 - (primary.last_usable_lba + 1)) * SECTOR_SIZE) // GPT_ENTRY_SIZE
        max_slots = min(max_slots_front, max_slots_back, 128)
        while len(work) < max_slots:
            idx = len(work) + 1
            work.append(GptEntry(idx, GPT_TYPE_UNUSED, GPT_TYPE_UNUSED, 0, 0, 0, ""))
        free_indices = [i for i, e in enumerate(work) if e.is_empty()]
    if len(free_indices) < needed:
        raise RuntimeError(
            f"Not enough free GPT partition slots (need {needed}, found {len(free_indices)}). Free/usable LBA gap prevents slot expansion."
        )
    return work, free_indices[:needed]


def plan_install_layout(
    gpt: GptDocument,
    mode: str,
    esp_mib: int,
    win_size_spec: Optional[str],
) -> InstallPlan:
    if esp_mib < MIN_ESP_MIB or esp_mib > MAX_ESP_MIB:
        raise ValueError(f"--esp-mib must be between {MIN_ESP_MIB} and {MAX_ESP_MIB} MiB (got {esp_mib})")

    active = gpt.active_entries
    esp_existing = [e for e in active if e.name.lower() in {"esp", "efi", "uefi_esp"}]
    win_existing = [e for e in active if e.name.lower() in {"win", "windows", "win11", "woa"}]
    userdata_existing = [e for e in active if e.name.lower() == "userdata"]

    if mode == "inspect-only":
        return InstallPlan(
            mode_used="inspect-only",
            gpt_modified=False,
            new_gpt=gpt,
            esp_entry=esp_existing[0] if len(esp_existing) == 1 else GptEntry(0, GPT_TYPE_UNUSED, GPT_TYPE_UNUSED, 0, 0, 0, "(none)"),
            win_entry=win_existing[0] if len(win_existing) == 1 else GptEntry(0, GPT_TYPE_UNUSED, GPT_TYPE_UNUSED, 0, 0, 0, "(none)"),
            userdata_entry=userdata_existing[0] if len(userdata_existing) == 1 else None,
            notes=["Read-only GPT inspection mode."],
        )

    if mode == "auto":
        if esp_existing and win_existing:
            mode = "reuse-existing"
        elif userdata_existing and win_size_spec:
            mode = "split-userdata"
        elif userdata_existing:
            mode = "replace-userdata"
        else:
            raise ValueError("Cannot auto-select layout: neither 'esp'+'win' nor 'userdata' exist in GPT.")

    notes: List[str] = []
    esp_sectors = (esp_mib * 1024 * 1024) // SECTOR_SIZE

    if mode == "reuse-existing":
        if len(esp_existing) != 1 or len(win_existing) != 1:
            raise ValueError("reuse-existing requires exactly one 'esp' and one 'win' partition in GPT.")
        esp_e = esp_existing[0]
        win_e = win_existing[0]
        for label, part in (("esp", esp_e), ("win", win_e)):
            if part.name.lower() in PROTECTED_PARTITIONS:
                raise ValueError(f"Refusing protected partition '{part.name}' as {label}")
            if part.first_lba % ALIGN_SECTORS != 0:
                notes.append(f"WARNING: existing '{part.name}' starts at non-1MiB-aligned LBA {part.first_lba}")
        if esp_e.byte_size < MIN_ESP_MIB * 1024 * 1024:
            notes.append(f"WARNING: existing ESP size {esp_e.byte_size // (1024*1024)} MiB < {MIN_ESP_MIB} MiB (4K FAT32 minimum)")
        if win_e.byte_size < int(MIN_WIN_GIB * (1024 ** 3)):
            raise ValueError(f"Existing Windows partition '{win_e.name}' is smaller than {MIN_WIN_GIB} GiB")
        ud = userdata_existing[0] if len(userdata_existing) == 1 else None
        return InstallPlan(mode, False, gpt, esp_e, win_e, ud, notes)

    if len(userdata_existing) != 1:
        raise ValueError(f"Mode '{mode}' requires exactly one 'userdata' partition in GPT (found {len(userdata_existing)}).")
    if esp_existing or win_existing:
        raise ValueError(f"GPT already has 'esp' or 'win' partition; use --mode reuse-existing instead of '{mode}'.")

    ud = userdata_existing[0]
    if ud.slot != max(e.slot for e in active) and ud.last_lba != max(e.last_lba for e in active):
        notes.append("NOTE: 'userdata' is not the last partition; splitting strictly within userdata's LBA bounds.")

    region_start = align_up(ud.first_lba, ALIGN_SECTORS)
    region_end = align_down(ud.last_lba + 1, ALIGN_SECTORS) - 1
    if region_end <= region_start:
        raise ValueError("'userdata' has insufficient aligned space")

    if mode == "replace-userdata":
        # Replace userdata slot with 'esp', allocate 1 new slot for 'win'
        work_slots, free_idxs = _next_free_slots(gpt.slots, 1, gpt.primary, gpt.total_sectors)
        esp_first = region_start
        esp_last = esp_first + esp_sectors - 1
        win_first = align_up(esp_last + 1, ALIGN_SECTORS)
        win_last = region_end
        win_bytes = (win_last - win_first + 1) * SECTOR_SIZE
        if win_bytes < int(MIN_WIN_GIB * (1024 ** 3)):
            raise ValueError(f"Remaining space for Windows ({win_bytes / (1024**3):.2f} GiB) is below {MIN_WIN_GIB} GiB")

        ud_idx = ud.slot - 1
        win_idx = free_idxs[0]
        esp_entry = GptEntry(
            slot=ud_idx + 1,
            type_guid=GPT_TYPE_ESP,
            unique_guid=uuid.uuid4(),
            first_lba=esp_first,
            last_lba=esp_last,
            attributes=0,
            name="esp",
        )
        win_entry = GptEntry(
            slot=win_idx + 1,
            type_guid=GPT_TYPE_BASIC_DATA,
            unique_guid=uuid.uuid4(),
            first_lba=win_first,
            last_lba=win_last,
            attributes=0,
            name="win",
        )
        work_slots[ud_idx] = esp_entry
        work_slots[win_idx] = win_entry
        new_gpt = gpt.clone_with_slots(work_slots)
        notes.append("Android 'userdata' will be replaced by 'esp' + 'win' (single-OS Windows layout).")
        return InstallPlan(mode, True, new_gpt, esp_entry, win_entry, None, notes)

    if mode == "split-userdata":
        if not win_size_spec:
            raise ValueError("--mode split-userdata requires --win-size (e.g. --win-size 80G)")
        win_bytes_req = parse_size_bytes(win_size_spec)
        win_sectors = align_up(win_bytes_req // SECTOR_SIZE, ALIGN_SECTORS)
        if win_sectors * SECTOR_SIZE < int(MIN_WIN_GIB * (1024 ** 3)):
            raise ValueError(f"--win-size {win_size_spec} is below minimum {MIN_WIN_GIB} GiB")

        win_last = region_end
        win_first = win_last - win_sectors + 1
        esp_last = win_first - 1
        esp_first = esp_last - esp_sectors + 1
        ud_first = ud.first_lba
        ud_last = esp_first - 1

        ud_keep_bytes = (ud_last - ud_first + 1) * SECTOR_SIZE
        if ud_keep_bytes < int(MIN_KEEP_USERDATA_GIB * (1024 ** 3)):
            raise ValueError(
                f"Shrunk 'userdata' would only have {ud_keep_bytes / (1024**3):.2f} GiB (< {MIN_KEEP_USERDATA_GIB} GiB). Reduce --win-size."
            )

        work_slots, free_idxs = _next_free_slots(gpt.slots, 2, gpt.primary, gpt.total_sectors)
        ud_idx = ud.slot - 1
        esp_idx, win_idx = free_idxs[0], free_idxs[1]

        new_ud = GptEntry(
            slot=ud.slot,
            type_guid=ud.type_guid,
            unique_guid=ud.unique_guid,
            first_lba=ud_first,
            last_lba=ud_last,
            attributes=ud.attributes,
            name=ud.name,
        )
        esp_entry = GptEntry(
            slot=esp_idx + 1,
            type_guid=GPT_TYPE_ESP,
            unique_guid=uuid.uuid4(),
            first_lba=esp_first,
            last_lba=esp_last,
            attributes=0,
            name="esp",
        )
        win_entry = GptEntry(
            slot=win_idx + 1,
            type_guid=GPT_TYPE_BASIC_DATA,
            unique_guid=uuid.uuid4(),
            first_lba=win_first,
            last_lba=win_last,
            attributes=0,
            name="win",
        )
        work_slots[ud_idx] = new_ud
        work_slots[esp_idx] = esp_entry
        work_slots[win_idx] = win_entry
        new_gpt = gpt.clone_with_slots(work_slots)
        notes.append(
            "CRITICAL: Shrinking 'userdata' in GPT does NOT automatically shrink Android's f2fs/ext4 filesystem. "
            "Shrink or format Android userdata cleanly in recovery before booting Android!"
        )
        return InstallPlan(mode, True, new_gpt, esp_entry, win_entry, new_ud, notes)

    raise ValueError(f"Unsupported mode: {mode}")


# ---------------------------------------------------------------------------
# Minimal Pure-Python REGF Hive Builder for Windows UEFI BCD
# ---------------------------------------------------------------------------

def _windows_filetime_now() -> int:
    # 100-ns intervals since 1601-01-01
    return int((time.time() + 11644473600.0) * 10_000_000)


def _regf_checksum(header_508: bytes) -> int:
    words = struct.unpack("<127I", header_508)
    xor_val = 0
    for w in words:
        xor_val ^= w
    if xor_val == 0:
        return 1
    if xor_val == 0xFFFFFFFF:
        return 0xFFFFFFFE
    return xor_val


def _bcd_gpt_partition_element(disk_guid: uuid.UUID, part_guid: uuid.UUID) -> bytes:
    """Build 88-byte BcdDevicePartitionData blob for GPT partitions."""
    buf = bytearray(88)
    # 0x00..0x0F: parent device (none) = 0
    # 0x10..0x13: device type = 6 (Partition)
    struct.pack_into("<I", buf, 0x10, 6)
    # 0x18..0x1B: size marker = 0x48 (72 bytes)
    struct.pack_into("<I", buf, 0x18, 0x48)
    # 0x20..0x2F: Partition Unique GUID (little-endian mixed)
    buf[0x20:0x30] = part_guid.bytes_le
    # 0x30..0x33: 0 = GPT (1 = MBR)
    struct.pack_into("<I", buf, 0x30, 0)
    # 0x38..0x47: Disk Unique GUID (little-endian mixed)
    buf[0x38:0x48] = disk_guid.bytes_le
    return bytes(buf)


def _utf16le_sz(text: str) -> bytes:
    return (text + "\x00").encode("utf-16-le")


def _utf16le_multi_sz(items: Sequence[str]) -> bytes:
    return ("".join(s + "\x00" for s in items) + "\x00").encode("utf-16-le")


def _default_self_relative_sd() -> bytes:
    """Build a valid minimal self-relative Windows SECURITY_DESCRIPTOR (SYSTEM + Admins full, Everyone read)."""
    # SIDs: SYSTEM S-1-5-18 (12B), Administrators S-1-5-32-544 (16B), Everyone S-1-1-0 (12B)
    sid_system = struct.pack("<BB6sI", 1, 1, b"\x00\x00\x00\x00\x00\x05", 18)
    sid_admins = struct.pack("<BB6sII", 1, 2, b"\x00\x00\x00\x00\x00\x05", 32, 544)
    sid_world = struct.pack("<BB6sI", 1, 1, b"\x00\x00\x00\x00\x00\x01", 0)

    ace1 = struct.pack("<BBHI", 0, 0, 8 + len(sid_system), 0x10000000) + sid_system  # GENERIC_ALL
    ace2 = struct.pack("<BBHI", 0, 0, 8 + len(sid_admins), 0x10000000) + sid_admins  # GENERIC_ALL
    ace3 = struct.pack("<BBHI", 0, 0, 8 + len(sid_world), 0x80000000) + sid_world   # GENERIC_READ
    acl_body = ace1 + ace2 + ace3
    dacl = struct.pack("<BBHHH", 2, 0, 8 + len(acl_body), 3, 0) + acl_body

    sd_hdr_len = 20
    off_owner = sd_hdr_len
    off_group = off_owner + len(sid_system)
    off_dacl = off_group + len(sid_system)
    # Revision=1, Sbz1=0, Control=0x8004 (SE_SELF_RELATIVE | SE_DACL_PRESENT)
    sd_hdr = struct.pack("<BBHIIII", 1, 0, 0x8004, off_owner, off_group, 0, off_dacl)
    return sd_hdr + sid_system + sid_system + dacl


def build_bcd_hive_bytes(
    disk_guid: uuid.UUID,
    esp_guid: uuid.UUID,
    win_guid: uuid.UUID,
    os_entry_guid: Optional[uuid.UUID] = None,
    timeout_sec: int = 3,
) -> Tuple[bytes, str]:
    """Build a valid Windows NT REGF BCD hive for ARM64 UEFI boot without bcdboot.exe."""
    if os_entry_guid is None:
        os_entry_guid = uuid.uuid4()
    os_guid_str = "{" + str(os_entry_guid).lower() + "}"
    ft = _windows_filetime_now()

    esp_dev = _bcd_gpt_partition_element(disk_guid, esp_guid)
    win_dev = _bcd_gpt_partition_element(disk_guid, win_guid)

    # Tree representation: node = {"name": str, "values": [(name, reg_type, raw_bytes)], "children": [...]}
    REG_SZ = 1
    REG_BINARY = 3
    REG_DWORD = 4
    REG_MULTI_SZ = 7

    def elem_node(elem_id: str, reg_type: int, data: bytes) -> dict:
        return {"name": elem_id, "values": [("Element", reg_type, data)], "children": []}

    tree = {
        "name": "BCD00000000",
        "values": [],
        "children": [
            {
                "name": "Description",
                "values": [
                    ("KeyName", REG_SZ, _utf16le_sz("BCD00000000")),
                    ("System", REG_DWORD, struct.pack("<I", 1)),
                    ("TreatAsSystem", REG_DWORD, struct.pack("<I", 1)),
                ],
                "children": [],
            },
            {
                "name": "Objects",
                "values": [],
                "children": [
                    {
                        "name": BOOTMGR_GUID,
                        "values": [],
                        "children": [
                            {
                                "name": "Description",
                                "values": [("Type", REG_DWORD, struct.pack("<I", 0x10100002))],
                                "children": [],
                            },
                            {
                                "name": "Elements",
                                "values": [],
                                "children": [
                                    elem_node("11000001", REG_BINARY, esp_dev),
                                    elem_node("12000002", REG_SZ, _utf16le_sz("\\EFI\\Microsoft\\Boot\\bootmgfw.efi")),
                                    elem_node("12000004", REG_SZ, _utf16le_sz("Windows Boot Manager")),
                                    elem_node("12000005", REG_SZ, _utf16le_sz("en-US")),
                                    elem_node("23000003", REG_SZ, _utf16le_sz(os_guid_str)),
                                    elem_node("24000001", REG_MULTI_SZ, _utf16le_multi_sz([os_guid_str])),
                                    elem_node("25000004", REG_BINARY, struct.pack("<Q", timeout_sec)),
                                ],
                            },
                        ],
                    },
                    {
                        "name": os_guid_str,
                        "values": [],
                        "children": [
                            {
                                "name": "Description",
                                "values": [("Type", REG_DWORD, struct.pack("<I", 0x10200003))],
                                "children": [],
                            },
                            {
                                "name": "Elements",
                                "values": [],
                                "children": [
                                    elem_node("11000001", REG_BINARY, win_dev),
                                    elem_node("12000002", REG_SZ, _utf16le_sz("\\Windows\\system32\\winload.efi")),
                                    elem_node("12000004", REG_SZ, _utf16le_sz("Windows 11 ARM64 (pipa)")),
                                    elem_node("12000005", REG_SZ, _utf16le_sz("en-US")),
                                    elem_node("16000046", REG_BINARY, b"\x00"),  # recoveryenabled no
                                    elem_node("16000048", REG_BINARY, b"\x01"),  # nointegritychecks on
                                    elem_node("16000049", REG_BINARY, b"\x01"),  # testsigning on
                                    elem_node("21000001", REG_BINARY, win_dev),
                                    elem_node("22000002", REG_SZ, _utf16le_sz("\\Windows")),
                                    elem_node("25000020", REG_BINARY, struct.pack("<Q", 0)),  # nx OptIn
                                    elem_node("250000e0", REG_BINARY, struct.pack("<Q", 1)),  # IgnoreAllFailures
                                ],
                            },
                        ],
                    },
                ],
            },
        ],
    }

    # Count total nk records for sk refcount
    def count_nodes(n: dict) -> int:
        return 1 + sum(count_nodes(c) for c in n["children"])

    total_nks = count_nodes(tree)

    # Arena inside hbin starts at offset 0x20 (first 0x20 bytes are hbin header)
    hbin_buf = bytearray(b"\x00" * 0x20)

    def alloc_cell(payload: bytes) -> int:
        cell_offset = len(hbin_buf)
        raw_len = align_up(4 + len(payload), 8)
        hbin_buf.extend(struct.pack("<i", -raw_len))
        hbin_buf.extend(payload)
        hbin_buf.extend(b"\x00" * (raw_len - 4 - len(payload)))
        return cell_offset

    # Single shared 'sk' record
    sd = _default_self_relative_sd()
    sk_off = 0x20
    sk_payload_stub = struct.pack("<2sHIIII", b"sk", 0, sk_off, sk_off, total_nks, len(sd)) + sd
    sk_off_actual = alloc_cell(sk_payload_stub)
    assert sk_off_actual == sk_off

    def write_node(node: dict, parent_off: int, is_root: bool = False) -> int:
        # Allocate children first so we know their offsets for lf list
        nk_off = len(hbin_buf)
        name_ascii = node["name"].encode("ascii")
        # Reserve space for nk (will patch after emitting values & subkey list)
        nk_raw_len = align_up(4 + 0x4C + len(name_ascii), 8)
        hbin_buf.extend(b"\x00" * nk_raw_len)

        children_sorted = sorted(node["children"], key=lambda c: c["name"].lower())
        child_entries: List[Tuple[int, bytes]] = []
        max_sub_len = 0
        for ch in children_sorted:
            ch_off = write_node(ch, nk_off, is_root=False)
            hint = ch["name"].encode("ascii")[:4].ljust(4, b"\x00")
            child_entries.append((ch_off, hint))
            max_sub_len = max(max_sub_len, len(ch["name"]) * 2)

        subkey_list_off = 0xFFFFFFFF
        if child_entries:
            lf_payload = bytearray(struct.pack("<2sH", b"lf", len(child_entries)))
            for ch_off, hint in child_entries:
                lf_payload.extend(struct.pack("<I4s", ch_off, hint))
            subkey_list_off = alloc_cell(bytes(lf_payload))

        vk_offsets: List[int] = []
        max_val_name_len = 0
        max_val_data_len = 0
        for vname, vtype, vdata in node["values"]:
            vname_bytes = vname.encode("ascii")
            max_val_name_len = max(max_val_name_len, len(vname_bytes) * 2)
            max_val_data_len = max(max_val_data_len, len(vdata))
            if len(vdata) <= 4:
                dlen_field = len(vdata) | 0x80000000
                doff_field = int.from_bytes(vdata.ljust(4, b"\x00"), "little")
            else:
                dlen_field = len(vdata)
                doff_field = alloc_cell(vdata)
            vflags = 1 if len(vname_bytes) > 0 else 0
            vk_payload = struct.pack(
                "<2sHIIIHH",
                b"vk",
                len(vname_bytes),
                dlen_field,
                doff_field,
                vtype,
                vflags,
                0,
            ) + vname_bytes
            vk_offsets.append(alloc_cell(vk_payload))

        val_list_off = 0xFFFFFFFF
        if vk_offsets:
            val_list_payload = struct.pack(f"<{len(vk_offsets)}I", *vk_offsets)
            val_list_off = alloc_cell(val_list_payload)

        flags = 0x002C if is_root else 0x0020
        nk_payload = struct.pack(
            "<2sHQ15I2H",
            b"nk",
            flags,
            ft,
            0,  # access bits
            parent_off,
            len(child_entries),
            0,  # volatile subkeys
            subkey_list_off,
            0xFFFFFFFF,  # volatile subkeys list
            len(vk_offsets),
            val_list_off,
            sk_off_actual,
            0xFFFFFFFF,  # class offset
            max_sub_len,
            0,  # max subkey class len
            max_val_name_len,
            max_val_data_len,
            0,  # work var
            len(name_ascii),
            0,  # class len
        ) + name_ascii
        # Patch nk into reserved space
        struct.pack_into("<i", hbin_buf, nk_off, -nk_raw_len)
        hbin_buf[nk_off + 4 : nk_off + 4 + len(nk_payload)] = nk_payload
        return nk_off

    root_nk_off = write_node(tree, 0xFFFFFFFF, is_root=True)

    # Pad hbin_buf to 4096 boundary with a trailing free-space cell (positive size >= 8)
    used_len = len(hbin_buf)
    bin_size = align_up(used_len + 8, 4096)
    free_len = bin_size - used_len
    hbin_buf.extend(struct.pack("<i", free_len))
    hbin_buf.extend(b"\x00" * (free_len - 4))
    struct.pack_into("<4sII8sQI", hbin_buf, 0, b"hbin", 0, bin_size, b"\x00" * 8, ft, 0)

    # Base block (4096 bytes)
    base = bytearray(4096)
    fname_utf16 = "BCD\x00".encode("utf-16-le").ljust(64, b"\x00")
    struct.pack_into(
        "<4sIIQIIIIIII64s",
        base,
        0,
        b"regf",
        1,  # seq1
        1,  # seq2
        ft,
        1,  # major
        5,  # minor
        0,  # primary hive
        1,  # direct memory load
        root_nk_off,
        bin_size,
        1,  # clustering factor
        fname_utf16,
    )
    struct.pack_into("<I", base, 0x1FC, _regf_checksum(bytes(base[:508])))
    return bytes(base) + bytes(hbin_buf), os_guid_str


def verify_regf_hive(data: bytes) -> Dict[str, int]:
    """Validate REGF base block, XOR checksum, and hbin cell chain."""
    if len(data) < 8192 or len(data) % 4096 != 0:
        raise ValueError(f"Invalid REGF hive length {len(data)}")
    sig, seq1, seq2, _, maj, minv, _, _, root_off, bins_size, _, _ = struct.unpack("<4sIIQIIIIIII64s", data[:112])
    if sig != b"regf" or seq1 != seq2:
        raise ValueError("Invalid REGF header signature or sequence numbers")
    stored_sum = struct.unpack_from("<I", data, 0x1FC)[0]
    calc_sum = _regf_checksum(data[:508])
    if stored_sum != calc_sum:
        raise ValueError(f"REGF checksum mismatch (0x{stored_sum:08X} != 0x{calc_sum:08X})")
    if bins_size + 4096 != len(data):
        raise ValueError("REGF bins_data_size mismatch")
    hbin_sig, h_off, h_size = struct.unpack_from("<4sII", data, 4096)
    if hbin_sig != b"hbin" or h_off != 0 or h_size != bins_size:
        raise ValueError("Invalid HBIN header")
    if data[4096 + root_off + 4 : 4096 + root_off + 6] != b"nk":
        raise ValueError("Root offset does not point to an 'nk' cell")
    return {"major": maj, "minor": minv, "bins_size": bins_size, "root_offset": root_off}


def build_bcd_reg_text(
    disk_guid: uuid.UUID,
    esp_guid: uuid.UUID,
    win_guid: uuid.UUID,
    os_guid_str: str,
    timeout_sec: int = 3,
) -> str:
    def hex_fmt(b: bytes) -> str:
        return "hex:" + ",".join(f"{x:02x}" for x in b)

    def msz_hex(items: Sequence[str]) -> str:
        return "hex(7):" + ",".join(f"{x:02x}" for x in _utf16le_multi_sz(items))

    esp_hex = hex_fmt(_bcd_gpt_partition_element(disk_guid, esp_guid))
    win_hex = hex_fmt(_bcd_gpt_partition_element(disk_guid, win_guid))
    timeout_hex = hex_fmt(struct.pack("<Q", timeout_sec))
    lines = [
        "Windows Registry Editor Version 5.00",
        "",
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Description]",
        '"Type"=dword:10100002',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\11000001]",
        f'"Element"={esp_hex}',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\12000002]",
        '"Element"="\\\\EFI\\\\Microsoft\\\\Boot\\\\bootmgfw.efi"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\12000004]",
        '"Element"="Windows Boot Manager"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\12000005]",
        '"Element"="en-US"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\23000003]",
        f'"Element"="{os_guid_str}"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\24000001]",
        f'"Element"={msz_hex([os_guid_str])}',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{BOOTMGR_GUID}\\Elements\\25000004]",
        f'"Element"={timeout_hex}',
        "",
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Description]",
        '"Type"=dword:10200003',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\11000001]",
        f'"Element"={win_hex}',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\12000002]",
        '"Element"="\\\\Windows\\\\system32\\\\winload.efi"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\12000004]",
        '"Element"="Windows 11 ARM64 (pipa)"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\12000005]",
        '"Element"="en-US"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\16000046]",
        '"Element"=hex:00',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\16000048]",
        '"Element"=hex:01',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\16000049]",
        '"Element"=hex:01',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\21000001]",
        f'"Element"={win_hex}',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\22000002]",
        '"Element"="\\\\Windows"',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\25000020]",
        '"Element"=hex:00,00,00,00,00,00,00,00',
        f"[HKEY_LOCAL_MACHINE\\BCD00000000\\Objects\\{os_guid_str}\\Elements\\250000e0]",
        '"Element"=hex:01,00,00,00,00,00,00,00',
        "",
    ]
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Linux Execution Helpers (partprobe / mkfs / wimlib / mount / boot files)
# ---------------------------------------------------------------------------

def run_cmd(cmd: List[str], check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(cmd, text=True, capture_output=True, check=False)
    if check and proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}\n{proc.stderr.strip() or proc.stdout.strip()}")
    return proc


def find_wim_tool() -> str:
    for name in ("wimlib-imagex", "wimapply"):
        p = shutil.which(name)
        if p:
            return p
    raise RuntimeError("wimlib-imagex (or wimapply) not found. Install wimtools (e.g., apt install wimtools).")


def resolve_wim_index(wim_path: Path, requested_index: Optional[int]) -> int:
    if requested_index is not None:
        return requested_index
    wimlib = shutil.which("wimlib-imagex")
    if not wimlib:
        return 1
    proc = run_cmd([wimlib, "info", str(wim_path)], check=False)
    if proc.returncode != 0:
        return 1
    cur_idx = None
    for line in proc.stdout.splitlines():
        s = line.strip()
        if s.startswith("Index:"):
            try:
                cur_idx = int(s.split(":", 1)[1].strip())
            except ValueError:
                cur_idx = None
        elif s.startswith("Name:") and s.split(":", 1)[1].strip() == "Windows 11 Pro" and cur_idx:
            return cur_idx
    return 1


def partition_node_for(dev_path: Path, part_num: int) -> Path:
    base = str(dev_path)
    if base[-1].isdigit():
        return Path(f"{base}p{part_num}")
    return Path(f"{base}{part_num}")


def setup_uefi_boot_files(
    win_mount: Path,
    esp_mount: Path,
    disk_guid: uuid.UUID,
    esp_guid: uuid.UUID,
    win_guid: uuid.UUID,
) -> None:
    efi_src = win_mount / "Windows" / "Boot" / "EFI"
    if not (efi_src / "bootmgfw.efi").is_file():
        raise FileNotFoundError(f"Missing Windows UEFI boot files under {efi_src}")

    ms_boot = esp_mount / "EFI" / "Microsoft" / "Boot"
    fallback_boot = esp_mount / "EFI" / "Boot"
    ms_boot.mkdir(parents=True, exist_ok=True)
    fallback_boot.mkdir(parents=True, exist_ok=True)

    shutil.copytree(efi_src, ms_boot, dirs_exist_ok=True)
    shutil.copy2(efi_src / "bootmgfw.efi", fallback_boot / "bootaa64.efi")

    for extra_dir in ("Fonts", "Resources"):
        src_d = win_mount / "Windows" / "Boot" / extra_dir
        if src_d.is_dir():
            shutil.copytree(src_d, ms_boot / extra_dir, dirs_exist_ok=True)

    bcd_path = ms_boot / "BCD"
    bcd_bytes, os_guid_str = build_bcd_hive_bytes(disk_guid, esp_guid, win_guid)
    verify_regf_hive(bcd_bytes)

    bcd_template = win_mount / "Windows" / "System32" / "config" / "BCD-Template"
    hivexreg = shutil.which("hivexregedit")
    if hivexreg and bcd_template.is_file():
        shutil.copy2(bcd_template, bcd_path)
        reg_text = build_bcd_reg_text(disk_guid, esp_guid, win_guid, os_guid_str)
        proc = subprocess.run(
            [hivexreg, "--merge", "--prefix", "HKEY_LOCAL_MACHINE\\BCD00000000", str(bcd_path)],
            input=reg_text,
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            print(f"WARNING: hivexregedit merge failed ({proc.stderr.strip()}); falling back to pure-Python REGF BCD hive.")
            bcd_path.write_bytes(bcd_bytes)
        else:
            print(f"Created UEFI BCD via BCD-Template + hivexregedit (OS GUID {os_guid_str})")
    else:
        bcd_path.write_bytes(bcd_bytes)
        print(f"Created UEFI BCD via pure-Python REGF hive builder (OS GUID {os_guid_str})")


def save_gpt_backup(geom: TargetGeometry, gpt: GptDocument, backup_dir: Path) -> Path:
    backup_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    out = backup_dir / f"pipa_gpt_backup_{geom.variant}_{stamp}.json"
    prim_hdr, p_ent, bak_ent_lba, _, bak_hdr = gpt.serialize_regions()
    meta = {
        "target": str(geom.path),
        "variant": geom.variant,
        "total_bytes": geom.total_bytes,
        "total_sectors": geom.total_sectors,
        "sector_size": geom.logical_sector_size,
        "disk_guid": str(gpt.primary.disk_guid),
        "lba0_hex": gpt.lba0.hex(),
        "primary_header_hex": prim_hdr.hex(),
        "entries_hex": p_ent.hex(),
        "backup_entries_lba": bak_ent_lba,
        "backup_header_hex": bak_hdr.hex(),
        "partitions": [
            {
                "slot": e.slot,
                "name": e.name,
                "first_lba": e.first_lba,
                "last_lba": e.last_lba,
                "byte_size": e.byte_size,
                "type_guid": str(e.type_guid),
                "unique_guid": str(e.unique_guid),
            }
            for e in gpt.active_entries
        ],
    }
    out.write_text(json.dumps(meta, indent=2), encoding="utf-8")
    return out


def print_plan(geom: TargetGeometry, old_gpt: GptDocument, plan: InstallPlan, wim_path: Optional[Path], execute: bool) -> None:
    print("=== Xiaomi Pad 6 (pipa) Linux / Pad-Only Installer ===")
    print(f"Execution mode   : {'APPLY (DESTRUCTIVE)' if execute else 'DRY-RUN (read-only)'}")
    print(f"Target           : {geom.path} ({'block device' if geom.is_block_device else 'disk image'})")
    print(f"Hardware variant : {geom.variant} ({geom.total_bytes:,} bytes / {geom.total_sectors:,} x {geom.logical_sector_size}B sectors)")
    print(f"Sector geometry  : logical={geom.logical_sector_size}B, physical={geom.physical_sector_size}B")
    print(f"Disk GUID        : {old_gpt.primary.disk_guid}")
    print(f"Layout mode      : {plan.mode_used} (GPT rewrite needed: {'YES' if plan.gpt_modified else 'NO'})")
    print(f"WIM image        : {wim_path if wim_path else '(none / partition-only)'}")
    print("\nTarget Windows partitions:")
    if plan.userdata_entry:
        print(
            f"  [slot {plan.userdata_entry.slot:2d}] userdata : LBA {plan.userdata_entry.first_lba}..{plan.userdata_entry.last_lba} "
            f"({plan.userdata_entry.byte_size / (1024**3):.2f} GiB)"
        )
    print(
        f"  [slot {plan.esp_entry.slot:2d}] {plan.esp_entry.name:<8s} : LBA {plan.esp_entry.first_lba}..{plan.esp_entry.last_lba} "
        f"({plan.esp_entry.byte_size / (1024**2):.1f} MiB, type={plan.esp_entry.type_guid})"
    )
    print(
        f"  [slot {plan.win_entry.slot:2d}] {plan.win_entry.name:<8s} : LBA {plan.win_entry.first_lba}..{plan.win_entry.last_lba} "
        f"({plan.win_entry.byte_size / (1024**3):.2f} GiB, type={plan.win_entry.type_guid})"
    )
    for note in plan.notes:
        print(f"NOTE: {note}")


def execute_install(args: argparse.Namespace) -> int:
    target = Path(args.device or args.image)
    wim_path = Path(args.wim).resolve() if args.wim else None
    execute = bool(args.apply or args.execute)

    geom = detect_target_geometry(target)
    if geom.is_block_device:
        ensure_unmounted(target)

    gpt = GptDocument.read_from_path(target, geom.total_sectors)
    plan = plan_install_layout(gpt, args.mode, args.esp_mib, args.win_size)
    print_plan(geom, gpt, plan, wim_path, execute)

    if args.mode == "inspect-only":
        print("\nFull active GPT table:")
        for e in sorted(gpt.active_entries, key=lambda x: x.first_lba):
            print(
                f"  slot {e.slot:2d} | {e.name:<18s} | LBA {e.first_lba:>10d}..{e.last_lba:<10d} | "
                f"{e.byte_size / (1024**2):>9.2f} MiB | {e.type_guid}"
            )
        return 0

    if not args.partition_only and not args.gpt_only:
        if not wim_path or not wim_path.is_file():
            msg = f"Windows WIM not found: {wim_path}"
            if execute:
                raise FileNotFoundError(msg)
            print(f"[DRY-RUN NOTE] {msg}")

    if not execute:
        print("\nPlanned operations (dry-run):")
        if plan.gpt_modified:
            print("  1. Save full raw GPT backup JSON outside repository")
            print(f"  2. Write Primary + Backup 4K GPT headers/entries to {target}")
            print("  3. Reload kernel partition table (partprobe / losetup)")
        if not args.gpt_only:
            print(f"  4. mkfs.vfat -F 32 -S 4096 -s 1 -n ESP <esp_slot_{plan.esp_entry.slot}>")
            print(f"  5. mkntfs -f -s 4096 -c 4096 -L Windows <win_slot_{plan.win_entry.slot}>")
            if not args.partition_only:
                print(f"  6. wimlib-imagex apply {wim_path or '<install.wim>'} <index> <win_mount>")
                print("  7. Populate ESP (/EFI/Microsoft/Boot/bootmgfw.efi, /EFI/Boot/bootaa64.efi, BCD)")
                print("  8. Stage unattend.xml / drivers / firmware (via stage_drivers_offline)")
        print("\n[DRY-RUN] No data modified. Re-run with --apply (or --execute) to proceed.")
        return 0

    # Verify required external tools before modifying anything
    if not args.gpt_only:
        required_tools = ["mkfs.vfat", "mkntfs"]
        if not args.partition_only:
            find_wim_tool()
        for tool in required_tools:
            if not shutil.which(tool):
                raise RuntimeError(f"Required Linux tool '{tool}' not found in PATH.")

    if geom.is_block_device and not args.yes:
        ans = input(
            f"\nAbout to modify {target} ({geom.variant}) slots {plan.esp_entry.slot} (esp) & {plan.win_entry.slot} (win).\n"
            "All protected Android/firmware partitions stay untouched.\n"
            "Type YES to continue: "
        )
        if ans.strip() != "YES":
            print("Cancelled by user.")
            return 1

    default_bak_dir = Path("/var/tmp/woa-pipa-gpt-backup") if geom.is_block_device else Path("/tmp/woa-pipa-gpt-backup")
    bak_path = save_gpt_backup(geom, gpt, Path(args.backup_gpt_dir) if args.backup_gpt_dir else default_bak_dir)
    print(f"Saved pre-change GPT backup: {bak_path}")

    if plan.gpt_modified:
        plan.new_gpt.write_to_path(target)
        print("Wrote updated Primary + Backup 4K GPT headers and partition entries.")

    if args.gpt_only:
        if geom.is_block_device:
            if shutil.which("partprobe"):
                run_cmd(["partprobe", str(target)], check=False)
            elif shutil.which("partx"):
                run_cmd(["partx", "-u", str(target)], check=False)
        print("\nGPT UPDATE COMPLETE (--gpt-only).")
        return 0

    loop_dev: Optional[Path] = None
    esp_mount: Optional[Path] = None
    win_mount: Optional[Path] = None
    tmp_root = Path(tempfile.mkdtemp(prefix="woa_pipa_mnt_"))

    try:
        if geom.is_block_device:
            if shutil.which("partprobe"):
                run_cmd(["partprobe", str(target)], check=False)
            elif shutil.which("partx"):
                run_cmd(["partx", "-u", str(target)], check=False)
            time.sleep(1.5)
            esp_dev = partition_node_for(target, plan.esp_entry.slot)
            win_dev = partition_node_for(target, plan.win_entry.slot)
        else:
            losetup = shutil.which("losetup")
            if not losetup:
                raise RuntimeError("losetup is required to format/mount partition slices on a raw disk image.")
            proc = run_cmd([losetup, "--show", "-f", "-P", "-b", "4096", str(target)])
            loop_dev = Path(proc.stdout.strip())
            time.sleep(1.0)
            esp_dev = partition_node_for(loop_dev, plan.esp_entry.slot)
            win_dev = partition_node_for(loop_dev, plan.win_entry.slot)

        for pdev in (esp_dev, win_dev):
            for _ in range(10):
                if pdev.exists():
                    break
                time.sleep(0.5)
            if not pdev.exists():
                raise RuntimeError(f"Partition device node did not appear: {pdev}")

        print(f"Formatting ESP ({esp_dev}) as 4K FAT32...")
        run_cmd(["mkfs.vfat", "-F", "32", "-S", "4096", "-s", "1", "-n", "ESP", str(esp_dev)])

        print(f"Formatting Windows ({win_dev}) as 4K NTFS...")
        run_cmd(["mkntfs", "-f", "-s", "4096", "-c", "4096", "-L", "Windows", str(win_dev)])

        if not args.partition_only:
            assert wim_path is not None
            wim_tool = find_wim_tool()
            wim_idx = resolve_wim_index(wim_path, args.wim_index)
            print(f"Applying WIM {wim_path} (index {wim_idx}) to {win_dev}...")
            if Path(wim_tool).name == "wimlib-imagex":
                run_cmd([wim_tool, "apply", str(wim_path), str(wim_idx), str(win_dev)])
            else:
                run_cmd([wim_tool, str(wim_path), str(wim_idx), str(win_dev)])

            esp_mount = tmp_root / "esp"
            win_mount = tmp_root / "win"
            esp_mount.mkdir(parents=True, exist_ok=True)
            win_mount.mkdir(parents=True, exist_ok=True)

            run_cmd(["mount", "-t", "vfat", str(esp_dev), str(esp_mount)])
            ntfs_cmd = ["ntfs-3g", str(win_dev), str(win_mount)] if shutil.which("ntfs-3g") else ["mount", str(win_dev), str(win_mount)]
            run_cmd(ntfs_cmd)

            setup_uefi_boot_files(
                win_mount=win_mount,
                esp_mount=esp_mount,
                disk_guid=plan.new_gpt.primary.disk_guid,
                esp_guid=plan.esp_entry.unique_guid,
                win_guid=plan.win_entry.unique_guid,
            )

            stage_argv = ["--win-root", str(win_mount), "--apply"]
            if args.artifacts_dir:
                stage_argv += ["--artifacts-dir", args.artifacts_dir]
            if args.staged_dir:
                stage_argv += ["--staged-dir", args.staged_dir]
            if args.kona_drivers:
                stage_argv += ["--kona-drivers", args.kona_drivers]
            if args.firmware_dir:
                stage_argv += ["--firmware-dir", args.firmware_dir]
            for extra in args.extra_driver_dir:
                stage_argv += ["--extra-driver-dir", extra]
            if args.gpu_stage != "none":
                stage_argv += ["--gpu-stage", args.gpu_stage]
            if args.unattend:
                stage_argv += ["--unattend", args.unattend]
            if args.password:
                stage_argv += ["--password", args.password]
            if args.apply_offline_reg:
                stage_argv += ["--apply-offline-reg"]
            stage_drivers_offline.main(stage_argv)

        print("\nINSTALL COMPLETE.")
        return 0
    finally:
        for mnt in (win_mount, esp_mount):
            if mnt and mnt.exists():
                subprocess.run(["umount", str(mnt)], check=False)
        if loop_dev:
            subprocess.run(["losetup", "-d", str(loop_dev)], check=False)
        shutil.rmtree(tmp_root, ignore_errors=True)


def build_arg_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    tgt = ap.add_mutually_exclusive_group(required=True)
    tgt.add_argument("--device", help="Whole UFS LUN0 block device exported over UMS (e.g., /dev/sda or /dev/sdb)")
    tgt.add_argument("--image", help="Raw 4K-sector disk image file for testing/validation")

    ap.add_argument("--wim", help="Path to Windows 11 ARM64 install.wim / install_pro.wim")
    ap.add_argument("--wim-index", type=int, help="WIM image index (auto-detects 'Windows 11 Pro' or defaults to 1)")
    ap.add_argument(
        "--mode",
        choices=("auto", "replace-userdata", "split-userdata", "reuse-existing", "inspect-only"),
        default="auto",
        help="GPT partition handling mode (default: auto)",
    )
    ap.add_argument("--esp-mib", type=int, default=1024, help="ESP size in MiB when creating partitions (default: 1024)")
    ap.add_argument("--win-size", help="Windows partition size when splitting userdata (e.g., 80G, 128GiB)")
    ap.add_argument("--gpt-only", action="store_true", help="Only write updated 4K GPT (no loop/format/WIM apply)")
    ap.add_argument("--partition-only", action="store_true", help="Only update GPT and format ESP/Windows without WIM apply")
    ap.add_argument("--backup-gpt-dir", help="Directory outside repo to store pre-modification GPT JSON backup")

    # Pass-through options to stage_drivers_offline
    ap.add_argument("--unattend", help="Base unattend.xml template path")
    ap.add_argument("--artifacts-dir", help="CI pipa-drivers-arm64 artifacts directory")
    ap.add_argument("--staged-dir", help="staged_drivers directory from prepare_pipa_gpu_driver.py")
    ap.add_argument("--kona-drivers", help="User-supplied kona_bsp/Drivers directory")
    ap.add_argument("--firmware-dir", help="User-supplied pipa_firmware directory")
    ap.add_argument("--extra-driver-dir", action="append", default=[], help="Extra driver directory (repeatable)")
    ap.add_argument("--gpu-stage", choices=("none", "deps", "gpu"), default="none", help="GPU staging tier")
    ap.add_argument("--password", help="Override local 'pipa' password in unattend.xml")
    ap.add_argument("--apply-offline-reg", action="store_true", help="Merge offline registry settings with hivexregedit if available")

    ap.add_argument("--dry-run", action="store_true", help="Read-only inspection and plan preview (default)")
    ap.add_argument("--apply", action="store_true", help="Execute GPT/format/install writes")
    ap.add_argument("--execute", action="store_true", help="Alias for --apply")
    ap.add_argument("--yes", action="store_true", help="Skip interactive confirmation prompt")
    return ap


def main(argv: Optional[List[str]] = None) -> int:
    ap = build_arg_parser()
    args = ap.parse_args(argv)
    if args.dry_run and (args.apply or args.execute):
        ap.error("--dry-run cannot be combined with --apply or --execute")
    return execute_install(args)


if __name__ == "__main__":
    raise SystemExit(main())
