#!/usr/bin/env python3
"""Prepare Xiaomi Pad 6 (pipa) ADSP subsystem driver package and firmware.

Extracts Xiaomi-signed ADSP split firmware (adsp.mdt, adsp.b*, and ADSP
protection domain .jsn files) from NON-HLOS.bin (directly via --non-hlos or
streamed from a stock fastboot .tgz via --rom-tgz) into <fw-dir>/adsp/, backs
up original Qualcomm Kona Audio Extension payloads into
<out-dir>/kona_orig_mbn/, and stages <out-dir>/audio_pipa/ with:
  - Qualcomm Kona Extensions/Subsystems/Audio/ driver files and ADSP/ modules
  - Xiaomi-signed qcadsp8250.mbn squashed from adsp.mdt via pil_squash
  - resign_adsp_ext_win.ps1 for Windows WDK Inf2Cat + signtool re-signing
  - aw882xx_acf.bin speaker amplifier tuning payload from pipa_firmware/misc/
"""

import sys

sys.dont_write_bytecode = True

import argparse
import glob
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import tarfile
import tempfile
from typing import Dict, Iterator, List, Optional, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import pil_squash  # noqa: E402

DEFAULT_WOA_ROOT = "/run/media/eslam/linux/woa"
ADSP_SEG_RE = re.compile(r"^adsp\.b\d+$", re.IGNORECASE)

RESIGN_ADSP_EXT_WIN_PS1 = """# Regenerate and test-sign qcsubsys_ext_adsp8250.cat after replacing
# qcadsp8250.mbn with Xiaomi-signed ADSP firmware.
# Must be run on Windows with Windows SDK/WDK installed before installing qcsubsys_ext_adsp8250.inf.
param(
  [string]$CertPfx = '',
  [string]$CertPassword = 'pipa',
  [string]$DriverDir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path (Join-Path $DriverDir 'qcsubsys_ext_adsp8250.inf'))) {
  throw "qcsubsys_ext_adsp8250.inf not found in $DriverDir"
}

$kitsRoots = @()
$pf86 = ${env:ProgramFiles(x86)}
if ($pf86) { $kitsRoots += (Join-Path $pf86 'Windows Kits\\10') }
if ($env:ProgramFiles) { $kitsRoots += (Join-Path $env:ProgramFiles 'Windows Kits\\10') }

$inf2cat = $null
$signtool = $null
foreach ($kits in $kitsRoots) {
  $binDir = Join-Path $kits 'bin'
  if (-not (Test-Path $binDir)) { continue }
  if (-not $inf2cat) {
    $inf2cat = Get-ChildItem $binDir -Recurse -File -Filter 'Inf2Cat.exe' -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -match '\\\\x86\\\\' } | Sort-Object FullName | Select-Object -Last 1
    if (-not $inf2cat) {
      $inf2cat = Get-ChildItem $binDir -Recurse -File -Filter 'Inf2Cat.exe' -ErrorAction SilentlyContinue |
        Sort-Object FullName | Select-Object -Last 1
    }
  }
  if (-not $signtool) {
    $signtool = Get-ChildItem $binDir -Recurse -File -Filter 'signtool.exe' -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -match '\\\\x64\\\\' } | Sort-Object FullName | Select-Object -Last 1
    if (-not $signtool) {
      $signtool = Get-ChildItem $binDir -Recurse -File -Filter 'signtool.exe' -ErrorAction SilentlyContinue |
        Sort-Object FullName | Select-Object -Last 1
    }
  }
}

if (-not $inf2cat) {
  throw 'Inf2Cat.exe not found under Windows Kits\\10\\bin. Install Windows WDK first.'
}
if (-not $signtool) {
  throw 'signtool.exe not found under Windows Kits\\10\\bin. Install Windows SDK/WDK first.'
}

if (-not $CertPfx) {
  $parent1 = Split-Path $DriverDir -Parent
  $parent2 = Split-Path $parent1 -Parent
  $candidates = @(
    (Join-Path $DriverDir 'pipa_test_cert.pfx'),
    (Join-Path $parent1 'pipa_test_cert.pfx'),
    (Join-Path $parent1 'artifacts\\pipa-drivers-arm64\\pipa_test_cert.pfx'),
    (Join-Path $parent1 'ci_artifacts\\pipa-drivers-arm64\\pipa_test_cert.pfx'),
    (Join-Path $parent2 'pipa_test_cert.pfx'),
    (Join-Path $parent2 'artifacts\\pipa-drivers-arm64\\pipa_test_cert.pfx'),
    (Join-Path $parent2 'ci_artifacts\\pipa-drivers-arm64\\pipa_test_cert.pfx'),
    (Join-Path $parent2 'woa-pipa\\pipa_test_cert.pfx'),
    (Join-Path $parent2 'woa-pipa\\artifacts\\pipa-drivers-arm64\\pipa_test_cert.pfx'),
    (Join-Path $parent2 'woa-pipa\\ci_artifacts\\pipa-drivers-arm64\\pipa_test_cert.pfx'),
    (Join-Path $parent2 'woa-pipa\\scripts\\windows\\pipa_test_cert.pfx')
  )
  foreach ($cand in $candidates) {
    if (Test-Path $cand) {
      $CertPfx = (Resolve-Path $cand).Path
      break
    }
  }
}

if (-not $CertPfx -or -not (Test-Path $CertPfx)) {
  throw 'pipa_test_cert.pfx not found. Pass -CertPfx <path> or place pipa_test_cert.pfx from CI pipa-drivers-arm64 nearby.'
}

# Back up original catalog once before regenerating
$catBackupDir = Join-Path (Split-Path $DriverDir -Parent) 'kona_orig_mbn'
New-Item -ItemType Directory -Force $catBackupDir | Out-Null
foreach ($catName in @('qcsubsys_ext_adsp8250.cat')) {
  $srcCat = Join-Path $DriverDir $catName
  $dstCat = Join-Path $catBackupDir $catName
  if ((Test-Path $srcCat) -and -not (Test-Path $dstCat)) {
    Copy-Item $srcCat $dstCat -Force
  }
}

Write-Host "Using Inf2Cat : $($inf2cat.FullName)" -ForegroundColor Cyan
Write-Host "Using signtool: $($signtool.FullName)" -ForegroundColor Cyan
Write-Host "Using CertPfx : $CertPfx" -ForegroundColor Cyan

Push-Location $DriverDir
try {
  & $inf2cat.FullName /driver:. /os:10_NI_ARM64 /uselocaltime
  if ($LASTEXITCODE -ne 0) {
    throw "Inf2Cat.exe failed with exit code $LASTEXITCODE"
  }

  $cats = Get-ChildItem $DriverDir -File -Filter '*.cat'
  if (-not $cats) {
    throw "No .cat files produced by Inf2Cat in $DriverDir"
  }
  foreach ($cat in $cats) {
    Write-Host "Signing $($cat.Name)..." -ForegroundColor Yellow
    & $signtool.FullName sign /fd sha256 /f $CertPfx /p $CertPassword $cat.FullName
    if ($LASTEXITCODE -ne 0) {
      throw "signtool.exe failed on $($cat.Name) with exit code $LASTEXITCODE"
    }
    $sig = Get-AuthenticodeSignature $cat.FullName
    if (-not $sig.SignerCertificate) {
      throw "Signature missing after signing $($cat.Name)"
    }
    Write-Host "  Signed OK: $($cat.Name) | Thumbprint=$($sig.SignerCertificate.Thumbprint) | Subject=$($sig.SignerCertificate.Subject)" -ForegroundColor Green
  }
} finally {
  Pop-Location
}
"""


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def resolve_path(woa_root: str, val: str) -> str:
    return val if os.path.isabs(val) else os.path.join(woa_root, val)


def copy_dir_files(src_dir: str, dst_dir: str) -> int:
    os.makedirs(dst_dir, exist_ok=True)
    count = 0
    for entry in sorted(os.listdir(src_dir)):
        src_path = os.path.join(src_dir, entry)
        dst_path = os.path.join(dst_dir, entry)
        if os.path.isdir(src_path):
            shutil.copytree(src_path, dst_path, dirs_exist_ok=True)
            count += 1
        elif os.path.isfile(src_path):
            shutil.copy2(src_path, dst_path)
            count += 1
    return count


def copy_missing_tree(src_dir: str, dst_dir: str) -> int:
    """Copy files from src_dir to dst_dir without overwriting existing files."""
    os.makedirs(dst_dir, exist_ok=True)
    copied = 0
    for root, _, files in os.walk(src_dir):
        rel_root = os.path.relpath(root, src_dir)
        dst_root = dst_dir if rel_root == "." else os.path.join(dst_dir, rel_root)
        os.makedirs(dst_root, exist_ok=True)
        for fname in sorted(files):
            src_path = os.path.join(root, fname)
            dst_path = os.path.join(dst_root, fname)
            if not os.path.exists(dst_path):
                shutil.copy2(src_path, dst_path)
                copied += 1
    return copied


def _is_fat_bpb(bpb: bytes) -> bool:
    if len(bpb) < 512:
        return False
    if bpb[0] not in (0xEB, 0xE9):
        return False
    if bpb[510:512] != b"\x55\xaa":
        return False
    bps = struct.unpack_from("<H", bpb, 0x0B)[0]
    spc = bpb[0x0D]
    rsvd = struct.unpack_from("<H", bpb, 0x0E)[0]
    nfats = bpb[0x10]
    tot16 = struct.unpack_from("<H", bpb, 0x13)[0]
    fatsz16 = struct.unpack_from("<H", bpb, 0x16)[0]
    tot32 = struct.unpack_from("<I", bpb, 0x20)[0]
    fatsz32 = struct.unpack_from("<I", bpb, 0x24)[0]
    if bps not in (512, 1024, 2048, 4096):
        return False
    if spc == 0 or (spc & (spc - 1)) != 0:
        return False
    if rsvd == 0 or nfats not in (1, 2):
        return False
    if (tot16 == 0 and tot32 == 0) or (fatsz16 == 0 and fatsz32 == 0):
        return False
    return True


class FatVolume:
    """Pure-Python stdlib FAT12/FAT16/FAT32 reader with optional MBR probing."""

    def __init__(self, path: str):
        self.path = path
        self.f = open(path, "rb")
        try:
            self.base_offset = self._detect_volume_offset()
            self.f.seek(self.base_offset)
            bpb = self.f.read(512)
            self.bps = struct.unpack_from("<H", bpb, 0x0B)[0]
            self.spc = bpb[0x0D]
            self.rsvd = struct.unpack_from("<H", bpb, 0x0E)[0]
            self.nfats = bpb[0x10]
            self.root_cnt = struct.unpack_from("<H", bpb, 0x11)[0]
            tot16 = struct.unpack_from("<H", bpb, 0x13)[0]
            fatsz16 = struct.unpack_from("<H", bpb, 0x16)[0]
            tot32 = struct.unpack_from("<I", bpb, 0x20)[0]
            fatsz32 = struct.unpack_from("<I", bpb, 0x24)[0]
            self.root_clus = struct.unpack_from("<I", bpb, 0x2C)[0]
            self.tot_sec = tot16 if tot16 != 0 else tot32
            self.fatsz = fatsz16 if fatsz16 != 0 else fatsz32
            self.root_dir_secs = ((self.root_cnt * 32) + (self.bps - 1)) // self.bps
            self.first_data_sec = self.rsvd + self.nfats * self.fatsz + self.root_dir_secs
            data_secs = self.tot_sec - self.first_data_sec
            self.cnt_clus = data_secs // self.spc
            if self.cnt_clus < 4085:
                self.fat_type = 12
            elif self.cnt_clus < 65525:
                self.fat_type = 16
            else:
                self.fat_type = 32
            self.f.seek(self.base_offset + self.rsvd * self.bps)
            self.fat = self.f.read(self.fatsz * self.bps)
        except Exception:
            self.f.close()
            raise

    def __enter__(self) -> "FatVolume":
        return self

    def __exit__(self, exc_type, exc_val, exc_tb) -> None:
        self.close()

    def close(self) -> None:
        if self.f and not self.f.closed:
            self.f.close()

    def _detect_volume_offset(self) -> int:
        self.f.seek(0)
        head = self.f.read(512)
        if _is_fat_bpb(head):
            return 0
        if len(head) == 512 and head[510:512] == b"\x55\xaa":
            for part_idx in range(4):
                off = 0x1BE + part_idx * 16
                ptype = head[off + 4]
                lba_start, num_secs = struct.unpack_from("<2I", head, off + 8)
                if ptype == 0 or lba_start == 0 or num_secs == 0:
                    continue
                for sec_sz in (512, 4096):
                    cand_off = lba_start * sec_sz
                    self.f.seek(cand_off)
                    cand_bpb = self.f.read(512)
                    if _is_fat_bpb(cand_bpb):
                        return cand_off
        raise ValueError(f"Not a valid FAT12/16/32 or MBR+FAT image: {self.path}")

    def _next_clus(self, clus: int) -> int:
        if self.fat_type == 12:
            off = clus + (clus // 2)
            if off + 2 > len(self.fat):
                return -1
            val = struct.unpack_from("<H", self.fat, off)[0]
            val = (val >> 4) if (clus & 1) else (val & 0x0FFF)
            return -1 if val >= 0x0FF8 or val < 2 else val
        if self.fat_type == 16:
            off = clus * 2
            if off + 2 > len(self.fat):
                return -1
            val = struct.unpack_from("<H", self.fat, off)[0]
            return -1 if val >= 0xFFF8 or val < 2 else val
        off = clus * 4
        if off + 4 > len(self.fat):
            return -1
        val = struct.unpack_from("<I", self.fat, off)[0] & 0x0FFFFFFF
        return -1 if val >= 0x0FFFFFF8 or val < 2 else val

    def _read_clus(self, clus: int) -> bytes:
        sec = ((clus - 2) * self.spc) + self.first_data_sec
        self.f.seek(self.base_offset + sec * self.bps)
        return self.f.read(self.spc * self.bps)

    def read_chain(self, start: int, max_size: Optional[int] = None) -> bytes:
        if max_size == 0 or start < 2:
            return b""
        out = bytearray()
        clus = start
        seen = set()
        while clus >= 2 and clus not in seen:
            seen.add(clus)
            out.extend(self._read_clus(clus))
            if max_size is not None and len(out) >= max_size:
                return bytes(out[:max_size])
            clus = self._next_clus(clus)
        return bytes(out[:max_size] if max_size is not None else out)

    def _read_root_dir(self) -> bytes:
        if self.fat_type == 32:
            return self.read_chain(self.root_clus)
        sec = self.rsvd + self.nfats * self.fatsz
        self.f.seek(self.base_offset + sec * self.bps)
        return self.f.read(self.root_dir_secs * self.bps)

    def _iter_dir(
        self,
        data: bytes,
        prefix: str = "",
        seen_dirs: Optional[set] = None,
    ) -> Iterator[Tuple[str, int, int]]:
        if seen_dirs is None:
            seen_dirs = set()
        lfn_parts: Dict[int, str] = {}
        for off in range(0, len(data), 32):
            ent = data[off : off + 32]
            if len(ent) < 32 or ent[0] == 0x00:
                break
            if ent[0] == 0xE5:
                lfn_parts.clear()
                continue
            attr = ent[11]
            if attr == 0x0F:
                if ent[0] & 0x40:
                    lfn_parts.clear()
                seq = ent[0] & 0x1F
                raw = ent[1:11] + ent[14:26] + ent[28:32]
                part = raw.decode("utf-16-le", "ignore").split("\x00", 1)[0].rstrip("\uffff")
                lfn_parts[seq] = part
                continue
            if attr & 0x08:
                lfn_parts.clear()
                continue
            if lfn_parts:
                name = "".join(lfn_parts[k] for k in sorted(lfn_parts))
                lfn_parts.clear()
            else:
                base = ent[0:8].decode("ascii", "replace").rstrip(" ").lower()
                ext = ent[8:11].decode("ascii", "replace").rstrip(" ").lower()
                name = f"{base}.{ext}" if ext else base
            if name in (".", ".."):
                continue
            hi, lo, size = struct.unpack_from("<H4xHI", ent, 20)
            clus = (hi << 16) | lo
            rel = f"{prefix}/{name}" if prefix else name
            if attr & 0x10:
                if clus >= 2 and clus not in seen_dirs:
                    seen_dirs.add(clus)
                    yield from self._iter_dir(self.read_chain(clus), rel, seen_dirs)
            else:
                yield rel, clus, size

    def list_files(self) -> List[Tuple[str, int, int]]:
        return list(self._iter_dir(self._read_root_dir()))


def _is_adsp_pd_json(rel_lower: str, payload: bytes) -> bool:
    base = os.path.basename(rel_lower)
    if not base.endswith(".jsn"):
        return False
    if base.startswith("adsp"):
        return True
    if not (rel_lower.startswith("image/") and rel_lower.count("/") == 1):
        return False
    try:
        doc = json.loads(payload.decode("utf-8", errors="ignore"))
    except ValueError:
        return False
    domain = doc.get("sr_domain", {}).get("domain", "")
    return isinstance(domain, str) and domain.lower() == "adsp"


def extract_adsp_from_non_hlos(non_hlos_path: str, adsp_fw_dir: str) -> List[str]:
    """Extract adsp.mdt, adsp.b*, and ADSP .jsn files from NON-HLOS.bin."""
    os.makedirs(adsp_fw_dir, exist_ok=True)
    extracted: List[str] = []

    with FatVolume(non_hlos_path) as fat:
        print(
            f"Opened {non_hlos_path}: FAT{fat.fat_type}, "
            f"bps={fat.bps}, spc={fat.spc}, clusters={fat.cnt_clus}"
        )
        entries = fat.list_files()
        # Prefer files under image/ if present; fall back to root-level matches.
        has_image_adsp = any(
            rel.replace("\\", "/").lower() == "image/adsp.mdt" for rel, _, _ in entries
        )

        for rel, clus, size in sorted(entries, key=lambda x: x[0].lower()):
            rel_norm = rel.replace("\\", "/").lower()
            if has_image_adsp:
                if not rel_norm.startswith("image/") or rel_norm.count("/") != 1:
                    continue
            elif "/" in rel_norm and not rel_norm.startswith("image/"):
                continue

            base = os.path.basename(rel)
            base_lower = base.lower()
            is_mdt = base_lower == "adsp.mdt"
            is_seg = bool(ADSP_SEG_RE.match(base_lower))
            is_adsp_name_jsn = base_lower.startswith("adsp") and base_lower.endswith(".jsn")
            is_other_jsn = base_lower.endswith(".jsn") and not is_adsp_name_jsn

            if not (is_mdt or is_seg or is_adsp_name_jsn or is_other_jsn):
                continue

            data = fat.read_chain(clus, size)
            if is_other_jsn and not _is_adsp_pd_json(rel_norm, data):
                continue

            out_name = base_lower if (is_mdt or is_seg or is_adsp_name_jsn) else base
            dst_path = os.path.join(adsp_fw_dir, out_name)
            with open(dst_path, "wb") as out_f:
                out_f.write(data)
            extracted.append(out_name)

    if "adsp.mdt" not in extracted:
        raise FileNotFoundError(f"adsp.mdt not found inside {non_hlos_path}")
    return extracted


def extract_non_hlos_from_tgz(tgz_path: str, dst_non_hlos: str) -> str:
    """Stream a stock fastboot .tgz/.tar once to extract images/NON-HLOS.bin."""
    if not os.path.isfile(tgz_path):
        raise FileNotFoundError(f"ROM archive not found: {tgz_path}")

    print(f"Streaming NON-HLOS.bin from {tgz_path}...")
    is_plain_tar = tgz_path.lower().endswith(".tar")
    gzip_bin = None if is_plain_tar else shutil.which("gzip")

    proc = None
    tf = None
    found_member: Optional[str] = None
    try:
        if gzip_bin:
            proc = subprocess.Popen(
                [gzip_bin, "-dc", tgz_path],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            tf = tarfile.open(fileobj=proc.stdout, mode="r|")
        else:
            tf = tarfile.open(tgz_path, mode=("r|" if is_plain_tar else "r|gz"))

        for member in tf:
            if not member.isfile():
                continue
            norm = member.name.replace("\\", "/")
            if os.path.basename(norm).lower() == "non-hlos.bin":
                src_f = tf.extractfile(member)
                if src_f is None:
                    continue
                with src_f, open(dst_non_hlos, "wb") as out_f:
                    shutil.copyfileobj(src_f, out_f, 1024 * 1024)
                actual_sz = os.path.getsize(dst_non_hlos)
                if actual_sz != member.size:
                    raise IOError(
                        f"Extracted {norm} size mismatch ({actual_sz} != {member.size})"
                    )
                found_member = norm
                break
    finally:
        if tf is not None:
            try:
                tf.close()
            except Exception:
                pass
        if proc is not None:
            if proc.stdout is not None:
                try:
                    proc.stdout.close()
                except Exception:
                    pass
            if found_member is not None and proc.poll() is None:
                proc.terminate()
            stderr_data = b""
            if proc.stderr is not None:
                try:
                    stderr_data = proc.stderr.read()
                finally:
                    proc.stderr.close()
            proc.wait()
            if found_member is None and proc.returncode != 0:
                err = stderr_data.decode("utf-8", "replace").strip()
                raise RuntimeError(f"gzip -dc failed on {tgz_path}: {err}")

    if found_member is None:
        raise FileNotFoundError(f"NON-HLOS.bin not found inside {tgz_path}")

    print(f"Extracted {found_member} -> {dst_non_hlos} ({os.path.getsize(dst_non_hlos)} bytes)")
    return dst_non_hlos


def validate_adsp_split_dir(adsp_fw_dir: str) -> Tuple[bool, List[str]]:
    """Verify adsp.mdt and all required segment files exist in adsp_fw_dir."""
    mdt_path = os.path.join(adsp_fw_dir, "adsp.mdt")
    if not os.path.isfile(mdt_path):
        return False, ["missing adsp.mdt"]

    with open(mdt_path, "rb") as f:
        mdt_data = f.read()
    try:
        is_64, _, phoff, phentsize, phnum = pil_squash.parse_ehdr(mdt_data)
    except ValueError as exc:
        return False, [f"invalid adsp.mdt header: {exc}"]

    if phnum == 0:
        return False, ["adsp.mdt has 0 program headers"]

    ph0 = pil_squash.parse_phdr(mdt_data, phoff, is_64)
    hash_offset = ph0[5]
    missing: List[str] = []
    for i in range(phnum):
        _, p_flags, _, _, _, p_filesz, _ = pil_squash.parse_phdr(
            mdt_data, phoff + i * phentsize, is_64
        )
        if p_filesz == 0:
            continue
        seg_type = (p_flags >> 24) & 7
        if seg_type == pil_squash.QCOM_SEG_HASH and hash_offset + p_filesz <= len(mdt_data):
            hash_offset += p_filesz
            continue
        bxx = os.path.join(adsp_fw_dir, f"adsp.b{i:02d}")
        if not os.path.isfile(bxx) or os.path.getsize(bxx) < p_filesz:
            missing.append(f"adsp.b{i:02d}")

    for base_seg in ("adsp.b00", "adsp.b01"):
        p = os.path.join(adsp_fw_dir, base_seg)
        if not os.path.isfile(p) or os.path.getsize(p) == 0:
            if base_seg not in missing:
                missing.append(base_seg)

    return len(missing) == 0, missing


def discover_firmware_source(woa_root: str) -> Tuple[Optional[str], Optional[str]]:
    """Locate NON-HLOS.bin or a stock pipa fastboot .tgz under woa_root."""
    for rel in ("NON-HLOS.bin", os.path.join("images", "NON-HLOS.bin")):
        cand = os.path.join(woa_root, rel)
        if os.path.isfile(cand):
            return cand, None

    pipa_tgzs = sorted(glob.glob(os.path.join(woa_root, "pipa_global_images_*.tgz")))
    if len(pipa_tgzs) == 1:
        return None, pipa_tgzs[0]
    if len(pipa_tgzs) > 1:
        raise RuntimeError(
            f"Multiple pipa_global_images_*.tgz found in {woa_root}; pass --rom-tgz explicitly"
        )

    any_tgzs = sorted(glob.glob(os.path.join(woa_root, "*.tgz")))
    if len(any_tgzs) == 1:
        return None, any_tgzs[0]
    if len(any_tgzs) > 1:
        raise RuntimeError(
            f"Multiple .tgz archives found in {woa_root}; pass --rom-tgz explicitly"
        )

    raise FileNotFoundError(
        f"Neither NON-HLOS.bin nor a stock .tgz archive was found in {woa_root}; "
        "pass --non-hlos or --rom-tgz"
    )


def ensure_adsp_firmware(
    woa_root: str,
    fw_dir: str,
    non_hlos_arg: Optional[str],
    rom_tgz_arg: Optional[str],
    force_extract: bool,
) -> str:
    adsp_fw_dir = os.path.join(fw_dir, "adsp")
    if non_hlos_arg and rom_tgz_arg:
        raise ValueError("Pass either --non-hlos or --rom-tgz, not both")

    if not force_extract and not non_hlos_arg and not rom_tgz_arg:
        ok, _ = validate_adsp_split_dir(adsp_fw_dir)
        has_jsn = os.path.isdir(adsp_fw_dir) and any(
            n.lower().endswith(".jsn") for n in os.listdir(adsp_fw_dir)
        )
        if ok and has_jsn:
            print(f"Using existing ADSP split firmware in {adsp_fw_dir}")
            return adsp_fw_dir

    if non_hlos_arg:
        non_hlos_path = resolve_path(woa_root, non_hlos_arg)
        rom_tgz_path = None
    elif rom_tgz_arg:
        non_hlos_path = None
        rom_tgz_path = resolve_path(woa_root, rom_tgz_arg)
    else:
        non_hlos_path, rom_tgz_path = discover_firmware_source(woa_root)

    if non_hlos_path is not None:
        if not os.path.isfile(non_hlos_path):
            raise FileNotFoundError(f"NON-HLOS.bin not found: {non_hlos_path}")
        extracted = extract_adsp_from_non_hlos(non_hlos_path, adsp_fw_dir)
    else:
        assert rom_tgz_path is not None
        with tempfile.TemporaryDirectory(prefix="pipa_non_hlos_") as tmpdir:
            tmp_non_hlos = os.path.join(tmpdir, "NON-HLOS.bin")
            extract_non_hlos_from_tgz(rom_tgz_path, tmp_non_hlos)
            extracted = extract_adsp_from_non_hlos(tmp_non_hlos, adsp_fw_dir)

    ok, missing = validate_adsp_split_dir(adsp_fw_dir)
    if not ok:
        raise RuntimeError(f"Incomplete ADSP firmware in {adsp_fw_dir}: {', '.join(missing)}")

    jsns = sorted(f for f in extracted if f.lower().endswith(".jsn"))
    segs = sorted(f for f in extracted if ADSP_SEG_RE.match(f))
    print(
        f"Extracted {len(extracted)} ADSP files into {adsp_fw_dir} "
        f"(adsp.mdt, {len(segs)} segments, jsns={jsns})"
    )
    return adsp_fw_dir


def backup_kona_audio_orig(audio_src: str, orig_backup_dir: str) -> str:
    """Back up Kona Audio firmware/catalog/ADSP payloads without touching GPU backups."""
    os.makedirs(orig_backup_dir, exist_ok=True)
    src_mbn = os.path.join(audio_src, "qcadsp8250.mbn")
    src_cat = os.path.join(audio_src, "qcsubsys_ext_adsp8250.cat")
    src_adsp_dir = os.path.join(audio_src, "ADSP")

    for req in (src_mbn, src_cat):
        if not os.path.isfile(req):
            raise FileNotFoundError(f"Missing original Kona Audio file: {req}")
    if not os.path.isdir(src_adsp_dir):
        raise FileNotFoundError(f"Missing original Kona Audio ADSP directory: {src_adsp_dir}")

    dst_mbn = os.path.join(orig_backup_dir, "qcadsp8250.mbn")
    dst_cat = os.path.join(orig_backup_dir, "qcsubsys_ext_adsp8250.cat")
    dst_adsp_dir = os.path.join(orig_backup_dir, "ADSP")

    copied_items = 0
    for src_f, dst_f in ((src_mbn, dst_mbn), (src_cat, dst_cat)):
        if not os.path.exists(dst_f):
            shutil.copy2(src_f, dst_f)
            copied_items += 1
    copied_items += copy_missing_tree(src_adsp_dir, dst_adsp_dir)

    orig_sha = sha256_file(dst_mbn)
    print(
        f"Kona Audio backup ready in {orig_backup_dir} "
        f"(new files copied={copied_items}, qcadsp8250.mbn sha256={orig_sha})"
    )
    return orig_sha


def stage_audio_pipa(
    adsp_fw_dir: str,
    kona_root: str,
    out_dir: str,
    acf_src: str,
) -> Tuple[str, str, str]:
    audio_src = os.path.join(kona_root, "Extensions", "Subsystems", "Audio")
    if not os.path.isdir(audio_src):
        raise FileNotFoundError(f"Missing Kona Audio Extension directory: {audio_src}")
    if not os.path.isfile(os.path.join(audio_src, "qcsubsys_ext_adsp8250.inf")):
        raise FileNotFoundError(f"Missing qcsubsys_ext_adsp8250.inf in {audio_src}")

    adsp_mdt = os.path.join(adsp_fw_dir, "adsp.mdt")
    if not os.path.isfile(adsp_mdt):
        raise FileNotFoundError(f"Missing Xiaomi ADSP header: {adsp_mdt}")

    if not os.path.isfile(acf_src) or os.path.getsize(acf_src) == 0:
        raise FileNotFoundError(f"Missing or empty aw882xx_acf.bin: {acf_src}")

    orig_backup_dir = os.path.join(out_dir, "kona_orig_mbn")
    orig_adsp_sha = backup_kona_audio_orig(audio_src, orig_backup_dir)

    audio_dst = os.path.join(out_dir, "audio_pipa")
    copied = copy_dir_files(audio_src, audio_dst)
    print(f"Staged {copied} entries from {audio_src} -> {audio_dst}")

    out_mbn = os.path.join(audio_dst, "qcadsp8250.mbn")
    pil_squash.squash(adsp_mdt, out_mbn)
    pil_squash.validate_elf(out_mbn)
    pipa_adsp_sha = sha256_file(out_mbn)

    if pipa_adsp_sha == orig_adsp_sha:
        raise RuntimeError("qcadsp8250.mbn still matches original Kona hash after squash")
    print(
        f"Verified squashed qcadsp8250.mbn SHA-256 differs from Kona "
        f"(pipa={pipa_adsp_sha} != kona={orig_adsp_sha})"
    )

    # Update any adsp*.jsn already present in Kona's ADSP/ payload directory
    dst_adsp_dir = os.path.join(audio_dst, "ADSP")
    fw_jsn_map = {
        name.lower(): os.path.join(adsp_fw_dir, name)
        for name in os.listdir(adsp_fw_dir)
        if name.lower().endswith(".jsn")
    }
    updated_jsns: List[str] = []
    if os.path.isdir(dst_adsp_dir):
        for entry in sorted(os.listdir(dst_adsp_dir)):
            low = entry.lower()
            if low.startswith("adsp") and low.endswith(".jsn") and low in fw_jsn_map:
                shutil.copy2(fw_jsn_map[low], os.path.join(dst_adsp_dir, entry))
                updated_jsns.append(entry)
    if updated_jsns:
        print(f"Updated ADSP/ protection-domain .jsn files: {updated_jsns}")
    else:
        print(
            "No adsp*.jsn files present in Kona ADSP/ "
            "(PDR domains use qcpdsr.inf; skipping ADSP/ .jsn overwrite)"
        )

    resign_path = os.path.join(audio_dst, "resign_adsp_ext_win.ps1")
    with open(resign_path, "wb") as f:
        f.write(RESIGN_ADSP_EXT_WIN_PS1.replace("\n", "\r\n").encode("ascii"))
    print(f"Generated {resign_path}")

    acf_dst = os.path.join(audio_dst, "aw882xx_acf.bin")
    shutil.copy2(acf_src, acf_dst)
    print(f"Copied {acf_src} -> {acf_dst} ({os.path.getsize(acf_dst)} bytes)")

    return audio_dst, orig_adsp_sha, pipa_adsp_sha


def verify_staged_outputs(
    audio_dst: str,
    orig_backup_dir: str,
    acf_src: str,
    orig_adsp_sha: str,
) -> None:
    required_files = (
        "qcsubsys_ext_adsp8250.inf",
        "qcsubsys_ext_adsp8250.cat",
        "qcadsp8250.mbn",
        "resign_adsp_ext_win.ps1",
        "aw882xx_acf.bin",
    )
    for name in required_files:
        p = os.path.join(audio_dst, name)
        if not os.path.isfile(p) or os.path.getsize(p) == 0:
            raise RuntimeError(f"Staged audio file missing or empty: {p}")

    adsp_sub = os.path.join(audio_dst, "ADSP")
    if not os.path.isdir(adsp_sub) or not os.listdir(adsp_sub):
        raise RuntimeError(f"Staged ADSP payload directory missing or empty: {adsp_sub}")

    out_mbn = os.path.join(audio_dst, "qcadsp8250.mbn")
    pil_squash.validate_elf(out_mbn)
    if sha256_file(out_mbn) == orig_adsp_sha:
        raise RuntimeError("Staged qcadsp8250.mbn matches Kona original hash")

    acf_dst = os.path.join(audio_dst, "aw882xx_acf.bin")
    if sha256_file(acf_dst) != sha256_file(acf_src):
        raise RuntimeError(f"SHA-256 mismatch on staged {acf_dst}")

    for backup_rel in ("qcadsp8250.mbn", "qcsubsys_ext_adsp8250.cat"):
        bp = os.path.join(orig_backup_dir, backup_rel)
        if not os.path.isfile(bp) or os.path.getsize(bp) == 0:
            raise RuntimeError(f"Kona backup file missing or empty: {bp}")
    if not os.path.isdir(os.path.join(orig_backup_dir, "ADSP")):
        raise RuntimeError(f"Kona ADSP backup directory missing in {orig_backup_dir}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--woa-root",
        default=DEFAULT_WOA_ROOT,
        help=f"Workspace root containing firmware, kona_bsp, and staged_drivers (default: {DEFAULT_WOA_ROOT})",
    )
    ap.add_argument(
        "--fw-dir",
        default="pipa_firmware",
        help="Xiaomi pipa firmware directory (relative to --woa-root or absolute)",
    )
    ap.add_argument(
        "--kona-root",
        default="kona_bsp",
        help="Kona BSP root directory (relative to --woa-root or absolute)",
    )
    ap.add_argument(
        "--out-dir",
        default="staged_drivers",
        help="Output staging directory (relative to --woa-root or absolute)",
    )
    ap.add_argument(
        "--non-hlos",
        help="Direct path to NON-HLOS.bin (optional; auto-discovered or extracted from --rom-tgz)",
    )
    ap.add_argument(
        "--rom-tgz",
        help="Path to Xiaomi pipa stock fastboot .tgz archive containing images/NON-HLOS.bin",
    )
    ap.add_argument(
        "--acf-bin",
        help="Optional override path to aw882xx_acf.bin (default: <fw-dir>/misc/aw882xx_acf.bin)",
    )
    ap.add_argument(
        "--force-extract",
        action="store_true",
        help="Re-extract ADSP firmware from NON-HLOS.bin/.tgz even if <fw-dir>/adsp/ already exists",
    )
    args = ap.parse_args()

    woa_root = os.path.abspath(args.woa_root)
    fw_dir = resolve_path(woa_root, args.fw_dir)
    kona_root = resolve_path(woa_root, args.kona_root)
    out_dir = resolve_path(woa_root, args.out_dir)

    adsp_fw_dir = ensure_adsp_firmware(
        woa_root=woa_root,
        fw_dir=fw_dir,
        non_hlos_arg=args.non_hlos,
        rom_tgz_arg=args.rom_tgz,
        force_extract=args.force_extract,
    )
    acf_src = (
        resolve_path(woa_root, args.acf_bin)
        if args.acf_bin
        else os.path.join(fw_dir, "misc", "aw882xx_acf.bin")
    )
    audio_dst, orig_adsp_sha, pipa_adsp_sha = stage_audio_pipa(
        adsp_fw_dir=adsp_fw_dir,
        kona_root=kona_root,
        out_dir=out_dir,
        acf_src=acf_src,
    )
    verify_staged_outputs(
        audio_dst=audio_dst,
        orig_backup_dir=os.path.join(out_dir, "kona_orig_mbn"),
        acf_src=acf_src,
        orig_adsp_sha=orig_adsp_sha,
    )

    print("\nAudio staging complete and verified:")
    print(f"  ADSP firmware : {adsp_fw_dir}")
    print(f"  Audio driver  : {audio_dst}")
    print(f"  Kona backup   : {os.path.join(out_dir, 'kona_orig_mbn')}")
    print(f"  Kona ADSP sha : {orig_adsp_sha}")
    print(f"  Pipa ADSP sha : {pipa_adsp_sha}")
    print("  IMPORTANT     : Run resign_adsp_ext_win.ps1 on Windows with WDK before installing qcsubsys_ext_adsp8250.inf.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
