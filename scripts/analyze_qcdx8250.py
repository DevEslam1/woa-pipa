#!/usr/bin/env python3
"""Read-only offline ARM64 PE analyzer for Qualcomm WDDM drivers (qcdxkm8250.sys / qcdxkmrs38250.sys).

Inspects PE headers, sections, .rsrc version info (VS_FIXEDFILEINFO + StringFileInfo),
static/delay import tables, key ASCII & UTF-16LE strings/tables, and AArch64
ADRP+ADD / ADRP+LDR / ADR cross-references mapped to .pdata functions.
"""

import sys

sys.dont_write_bytecode = True

import argparse
import bisect
from datetime import datetime, timezone
import hashlib
import json
import os
import re
import struct
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

DEFAULT_PE_PATHS = (
    "/run/media/eslam/linux/woa/staged_drivers/qcdx8250_pipa/qcdxkm8250.sys",
    "/run/media/eslam/linux/woa/staged_drivers/qcdx8250_pipa/qcdxkmrs38250.sys",
)

MACHINE_NAMES = {
    0x014C: "x86",
    0x01C0: "ARM",
    0x01C4: "ARMv7 Thumb-2",
    0x8664: "x64",
    0xAA64: "ARM64",
}

IMAGE_SCN_FLAGS = (
    (0x00000020, "CODE"),
    (0x00000040, "IDATA"),
    (0x00000080, "UDATA"),
    (0x02000000, "DISCARDABLE"),
    (0x04000000, "NOT_CACHED"),
    (0x08000000, "NOT_PAGED"),
    (0x10000000, "SHARED"),
    (0x20000000, "EXEC"),
    (0x40000000, "READ"),
    (0x80000000, "WRITE"),
)

HIGHLIGHT_IMPORT_STEMS = (
    "qcpil8250",
    "qcsmmu8250",
    "dxgkrnl",
    "ntoskrnl",
    "hal",
    "ksecdd",
    "wdfldr",
)

# Interest filter for picking representative ntoskrnl/kernel symbols in concise text output.
KEY_KERNEL_SYM_PREFIXES = (
    "MmGetSystemRoutineAddress",
    "IoGetDeviceObjectPointer",
    "IoRegisterPlugPlayNotification",
    "IoUnregisterPlugPlayNotification",
    "IoOpenDeviceInterfaceRegistryKey",
    "ZwOpenKey",
    "ZwQueryValueKey",
    "ZwSetValueKey",
    "ZwCreateKey",
    "ZwDeviceIoControlFile",
    "ExAllocatePool",
    "MmMapIoSpace",
    "RtlInitUnicodeString",
    "PoRegisterPowerSettingCallback",
    "KeInitialize",
)

# Ordered string query specs: (category_id, display_label, query_type, pattern_or_terms)
STRING_SPECS: Tuple[Tuple[str, str, str, Tuple[str, ...]], ...] = (
    ("qcdxkmsuc8250_exact", "qcdxkmsuc8250.mbn", "exact", ("qcdxkmsuc8250.mbn",)),
    ("qcdxkmsuc_table", "qcdxkmsuc*.mbn", "substr", ("qcdxkmsuc",)),
    ("qcvss_table", "qcvss*.mbn", "substr", ("qcvss",)),
    ("zap", "Zap", "substr", ("zap",)),
    ("pas", "PAS_", "substr", ("pas_",)),
    ("pil", "PIL", "substr", ("pil",)),
    ("mdss", "MDSS", "substr", ("mdss",)),
    ("mdp", "MDP", "mdp_clean", ("mdp",)),
    ("hw_version", "HW_VERSION", "substr", ("hw_version", "hwversion")),
    ("dsi", "DSI", "dsi_clean", ("dsi",)),
    ("keep_uefi_buffer", "KeepUefiBuffer", "substr", ("keepuefibuffer",)),
    (
        "force_seamless_boot",
        "ForceSeamlessBootTransition",
        "substr",
        ("forceseamlessboottransition",),
    ),
    ("panel_override", "PanelOverride", "substr", ("paneloverride",)),
    ("dsi_refresh_rate", "DSIRefreshRate", "substr", ("dsirefreshrate",)),
    (
        "disable_version_mismatch",
        "DisableVersionMismatchCheck",
        "substr",
        ("disableversionmismatchcheck",),
    ),
    ("fal_intf", "FAL_INTF", "substr", ("fal_intf", "falintf")),
    ("gmu", "GMU", "substr", ("gmu",)),
    ("rscc", "RSCC", "substr", ("rscc",)),
    ("a650", "a650", "substr", ("a650",)),
    (
        "runtime_driver_refs",
        "Runtime Driver/Ucode Refs (DXGKrnl/QCOM_PEP/SecureUcode)",
        "substr",
        ("dxgkrnl", "qcom_pep", "secureucode"),
    ),
)

ASCII_RUN_RE = re.compile(rb"[\x20-\x7e]{4,}")
UTF16_RUN_RE = re.compile(rb"(?:[\x20-\x7e]\x00){4,}")
DSI_CLEAN_RE = re.compile(r"(?<![a-zA-Z])[dD]si|DSI")
MDP_CLEAN_RE = re.compile(r"(?<![a-zA-Z])[mM]dp|MDP")


def decode_section_chars(chars: int) -> str:
    flags = [label for bit, label in IMAGE_SCN_FLAGS if chars & bit]
    return "|".join(flags) if flags else "NONE"


def format_utc(ts: int) -> str:
    return datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


class PEImage:
    """Lightweight read-only PE32 / PE32+ parser."""

    def __init__(self, path: str) -> None:
        self.path = path
        with open(path, "rb") as f:
            self.data = f.read()
        self.size = len(self.data)
        self.sha256 = hashlib.sha256(self.data).hexdigest()

        if self.size < 0x40 or self.data[:2] != b"MZ":
            raise ValueError(f"{path}: missing MZ signature")
        e_lfanew = struct.unpack_from("<I", self.data, 0x3C)[0]
        if e_lfanew + 24 > self.size or self.data[e_lfanew : e_lfanew + 4] != b"PE\x00\x00":
            raise ValueError(f"{path}: invalid PE signature at 0x{e_lfanew:x}")

        (
            self.machine,
            self.num_sections,
            self.time_date_stamp,
            _sym_ptr,
            _num_syms,
            self.size_of_optional_header,
            self.characteristics,
        ) = struct.unpack_from("<HHIIIHH", self.data, e_lfanew + 4)

        opt_off = e_lfanew + 24
        if opt_off + self.size_of_optional_header > self.size or self.size_of_optional_header < 24:
            raise ValueError(f"{path}: truncated optional header")

        self.magic = struct.unpack_from("<H", self.data, opt_off)[0]
        if self.magic == 0x020B:
            self.is_pe64 = True
            self.entry_point_rva = struct.unpack_from("<I", self.data, opt_off + 16)[0]
            self.image_base = struct.unpack_from("<Q", self.data, opt_off + 24)[0]
            self.section_alignment, self.file_alignment = struct.unpack_from("<II", self.data, opt_off + 32)
            self.size_of_image, self.size_of_headers, self.checksum = struct.unpack_from("<III", self.data, opt_off + 56)
            self.subsystem = struct.unpack_from("<H", self.data, opt_off + 68)[0]
            num_rvas_off = opt_off + 108
            dd_off = opt_off + 112
        elif self.magic == 0x010B:
            self.is_pe64 = False
            self.entry_point_rva = struct.unpack_from("<I", self.data, opt_off + 16)[0]
            self.image_base = struct.unpack_from("<I", self.data, opt_off + 28)[0]
            self.section_alignment, self.file_alignment = struct.unpack_from("<II", self.data, opt_off + 32)
            self.size_of_image, self.size_of_headers, self.checksum = struct.unpack_from("<III", self.data, opt_off + 56)
            self.subsystem = struct.unpack_from("<H", self.data, opt_off + 68)[0]
            num_rvas_off = opt_off + 92
            dd_off = opt_off + 96
        else:
            raise ValueError(f"{path}: unsupported OptionalHeader magic 0x{self.magic:04X}")

        num_rvas = struct.unpack_from("<I", self.data, num_rvas_off)[0] if num_rvas_off + 4 <= opt_off + self.size_of_optional_header else 0
        self.data_dirs: List[Tuple[int, int]] = []
        for idx in range(min(num_rvas, 16)):
            if dd_off + idx * 8 + 8 <= opt_off + self.size_of_optional_header:
                self.data_dirs.append(struct.unpack_from("<II", self.data, dd_off + idx * 8))
            else:
                self.data_dirs.append((0, 0))
        while len(self.data_dirs) < 16:
            self.data_dirs.append((0, 0))

        sec_off = opt_off + self.size_of_optional_header
        if sec_off + self.num_sections * 40 > self.size:
            raise ValueError(f"{path}: truncated section headers")

        self.sections: List[Dict[str, Any]] = []
        for i in range(self.num_sections):
            raw_name, vsz, va, rsz, rptr, _, _, _, _, sch = struct.unpack_from(
                "<8sIIIIIIHHI", self.data, sec_off + i * 40
            )
            sname = raw_name.split(b"\x00", 1)[0].decode("ascii", errors="replace")
            self.sections.append(
                {
                    "name": sname,
                    "virtual_address": va,
                    "virtual_size": vsz,
                    "pointer_to_raw_data": rptr,
                    "size_of_raw_data": rsz,
                    "characteristics": sch,
                    "characteristics_flags": decode_section_chars(sch),
                }
            )

    def rva_to_offset(self, rva: int) -> Optional[int]:
        if 0 <= rva < self.size_of_headers:
            return rva
        for sec in self.sections:
            va = sec["virtual_address"]
            vsz = sec["virtual_size"]
            rptr = sec["pointer_to_raw_data"]
            rsz = sec["size_of_raw_data"]
            span = max(vsz, rsz)
            if va <= rva < va + span:
                delta = rva - va
                if delta < rsz and rptr + delta < self.size:
                    return rptr + delta
                return None
        return None

    def offset_to_rva(self, offset: int) -> Tuple[str, Optional[int]]:
        if 0 <= offset < self.size_of_headers:
            return "HEADER", offset
        for sec in self.sections:
            rptr = sec["pointer_to_raw_data"]
            rsz = sec["size_of_raw_data"]
            if rptr > 0 and rptr <= offset < rptr + rsz:
                return sec["name"], sec["virtual_address"] + (offset - rptr)
        return "OVERLAY", None

    def read_cstr(self, offset: Optional[int], max_len: int = 512) -> str:
        if offset is None or offset < 0 or offset >= self.size:
            return ""
        end = self.data.find(b"\x00", offset, min(self.size, offset + max_len))
        if end < 0:
            end = min(self.size, offset + max_len)
        return self.data[offset:end].decode("ascii", errors="replace")


def _align4(pos: int) -> int:
    return (pos + 3) & ~3


def _parse_version_node_header(blob: bytes, pos: int, limit: int) -> Optional[Tuple[int, int, int, str, int]]:
    """Return (wLength, wValueLength, wType, szKey, aligned_value_pos) for a VS_* node."""
    if pos + 6 > limit or pos + 6 > len(blob):
        return None
    w_len, w_val_len, w_type = struct.unpack_from("<HHH", blob, pos)
    if w_len < 6 or pos + w_len > limit or pos + w_len > len(blob):
        return None
    cur = pos + 6
    chars: List[int] = []
    while cur + 2 <= pos + w_len:
        ch = struct.unpack_from("<H", blob, cur)[0]
        cur += 2
        if ch == 0:
            break
        chars.append(ch)
    key = bytes(struct.pack("<" + "H" * len(chars), *chars)).decode("utf-16le", errors="replace")
    return w_len, w_val_len, w_type, key, _align4(cur)


def parse_version_info_blob(blob: bytes) -> Dict[str, Any]:
    """Parse VS_VERSION_INFO, VS_FIXEDFILEINFO, StringFileInfo, and VarFileInfo."""
    result: Dict[str, Any] = {
        "fixed_file_info": None,
        "string_file_info": {},
        "translations": [],
    }
    hdr = _parse_version_node_header(blob, 0, len(blob))
    if hdr is None:
        return result
    root_len, root_val_len, _root_type, root_key, val_pos = hdr
    if root_key != "VS_VERSION_INFO":
        return result

    if root_val_len >= 52 and val_pos + 52 <= root_len:
        sig, struc_ver, fv_ms, fv_ls, pv_ms, pv_ls, ff_mask, ff, file_os, ftype, fsub, fd_ms, fd_ls = struct.unpack_from(
            "<13I", blob, val_pos
        )
        if sig == 0xFEEF04BD:
            result["fixed_file_info"] = {
                "signature": f"0x{sig:08X}",
                "struc_version": f"{struc_ver >> 16}.{struc_ver & 0xFFFF}",
                "file_version": f"{fv_ms >> 16}.{fv_ms & 0xFFFF}.{fv_ls >> 16}.{fv_ls & 0xFFFF}",
                "product_version": f"{pv_ms >> 16}.{pv_ms & 0xFFFF}.{pv_ls >> 16}.{pv_ls & 0xFFFF}",
                "file_flags": f"0x{ff:08X}",
                "file_flags_mask": f"0x{ff_mask:08X}",
                "file_os": f"0x{file_os:08X}",
                "file_type": f"0x{ftype:08X}",
                "file_subtype": f"0x{fsub:08X}",
                "file_date": f"0x{(fd_ms << 32) | fd_ls:016X}",
            }

    child_pos = _align4(val_pos + root_val_len)
    while child_pos < root_len:
        ch_hdr = _parse_version_node_header(blob, child_pos, root_len)
        if ch_hdr is None:
            break
        ch_len, ch_val_len, _ch_type, ch_key, ch_val_pos = ch_hdr
        ch_end = child_pos + ch_len

        if ch_key == "StringFileInfo":
            st_pos = _align4(ch_val_pos + ch_val_len)
            while st_pos < ch_end:
                st_hdr = _parse_version_node_header(blob, st_pos, ch_end)
                if st_hdr is None:
                    break
                st_len, st_val_len, _st_type, st_key, st_val_pos = st_hdr
                st_end = st_pos + st_len
                table: Dict[str, str] = {}
                s_pos = _align4(st_val_pos + st_val_len)
                while s_pos < st_end:
                    s_hdr = _parse_version_node_header(blob, s_pos, st_end)
                    if s_hdr is None:
                        break
                    s_len, s_val_len, s_type, s_key, s_val_pos = s_hdr
                    s_end = s_pos + s_len
                    val_str = ""
                    if s_val_len > 0:
                        # For String nodes, wValueLength is in WCHARs when wType == 1.
                        byte_len = s_val_len * 2 if s_type == 1 else s_val_len
                        actual_len = min(byte_len, max(0, s_end - s_val_pos))
                        val_str = blob[s_val_pos : s_val_pos + actual_len].decode("utf-16le", errors="replace").rstrip("\x00")
                    table[s_key] = val_str
                    s_pos = _align4(s_end)
                result["string_file_info"][st_key] = table
                st_pos = _align4(st_end)

        elif ch_key == "VarFileInfo":
            v_pos = _align4(ch_val_pos + ch_val_len)
            while v_pos < ch_end:
                v_hdr = _parse_version_node_header(blob, v_pos, ch_end)
                if v_hdr is None:
                    break
                v_len, v_val_len, _v_type, v_key, v_val_pos = v_hdr
                v_end = v_pos + v_len
                if v_key == "Translation":
                    for off in range(v_val_pos, min(v_end, v_val_pos + v_val_len) - 3, 4):
                        lang, cp = struct.unpack_from("<HH", blob, off)
                        result["translations"].append(f"{lang:04X}{cp:04X}")
                v_pos = _align4(v_end)

        child_pos = _align4(ch_end)

    return result


def parse_rsrc_version(pe: PEImage) -> Dict[str, Any]:
    """Locate RT_VERSION (type 16) in .rsrc and parse version metadata."""
    rsrc_rva, rsrc_sz = pe.data_dirs[2]
    if rsrc_rva == 0 or rsrc_sz == 0:
        return {"present": False}
    rsrc_base = pe.rva_to_offset(rsrc_rva)
    if rsrc_base is None:
        return {"present": False}

    def collect_data_entries(dir_rel: int, depth: int, path_ids: Tuple[int, ...]) -> List[Tuple[Tuple[int, ...], int, int]]:
        off = rsrc_base + dir_rel
        if off + 16 > pe.size:
            return []
        _chars, _ts, _maj, _min, n_named, n_id = struct.unpack_from("<IIHHHH", pe.data, off)
        total = n_named + n_id
        entries_off = off + 16
        out: List[Tuple[Tuple[int, ...], int, int]] = []
        for idx in range(total):
            eoff = entries_off + idx * 8
            if eoff + 8 > pe.size:
                break
            name_or_id, data_or_sub = struct.unpack_from("<II", pe.data, eoff)
            if depth == 0 and (name_or_id & 0x80000000 or name_or_id != 16):
                continue
            is_dir = bool(data_or_sub & 0x80000000)
            rel = data_or_sub & 0x7FFFFFFF
            if is_dir:
                out.extend(collect_data_entries(rel, depth + 1, path_ids + (name_or_id,)))
            else:
                de_off = rsrc_base + rel
                if de_off + 16 <= pe.size:
                    data_rva, data_size, _cp, _res = struct.unpack_from("<IIII", pe.data, de_off)
                    out.append((path_ids + (name_or_id,), data_rva, data_size))
        return out

    version_entries = collect_data_entries(0, 0, ())
    if not version_entries:
        return {"present": False}

    _ids, data_rva, data_size = version_entries[0]
    data_off = pe.rva_to_offset(data_rva)
    if data_off is None or data_off + data_size > pe.size:
        return {"present": False}

    parsed = parse_version_info_blob(pe.data[data_off : data_off + data_size])
    string_tables = parsed["string_file_info"]
    flat_strings: Dict[str, str] = {}
    for table in string_tables.values():
        for k, v in table.items():
            if k not in flat_strings or (not flat_strings[k] and v):
                flat_strings[k] = v

    return {
        "present": True,
        "resource_rva": data_rva,
        "resource_offset": data_off,
        "resource_size": data_size,
        "fixed_file_info": parsed["fixed_file_info"],
        "string_file_info": string_tables,
        "translations": parsed["translations"],
        "summary": {
            "FileVersion": flat_strings.get("FileVersion")
            or (parsed["fixed_file_info"]["file_version"] if parsed["fixed_file_info"] else ""),
            "ProductVersion": flat_strings.get("ProductVersion")
            or (parsed["fixed_file_info"]["product_version"] if parsed["fixed_file_info"] else ""),
            "OriginalFilename": flat_strings.get("OriginalFilename", ""),
            "InternalName": flat_strings.get("InternalName", ""),
            "FileDescription": flat_strings.get("FileDescription", ""),
            "CompanyName": flat_strings.get("CompanyName", ""),
            "ProductName": flat_strings.get("ProductName", ""),
        },
    }


def _read_thunk_symbols(pe: PEImage, thunk_rva: int) -> List[str]:
    symbols: List[str] = []
    toff = pe.rva_to_offset(thunk_rva)
    if toff is None:
        return symbols
    step = 8 if pe.is_pe64 else 4
    fmt = "<Q" if pe.is_pe64 else "<I"
    ord_flag = (1 << 63) if pe.is_pe64 else (1 << 31)
    idx = 0
    while toff + (idx + 1) * step <= pe.size:
        val = struct.unpack_from(fmt, pe.data, toff + idx * step)[0]
        if val == 0:
            break
        if val & ord_flag:
            symbols.append(f"ORD#{val & 0xFFFF}")
        else:
            hint_rva = val & 0x7FFFFFFF
            hint_off = pe.rva_to_offset(hint_rva)
            if hint_off is not None and hint_off + 2 < pe.size:
                symbols.append(pe.read_cstr(hint_off + 2))
            else:
                symbols.append(f"RVA#0x{hint_rva:08X}")
        idx += 1
    return symbols


def parse_imports(pe: PEImage) -> Dict[str, Any]:
    """Parse standard import table (DD[1]) and delay-load import table (DD[13])."""
    dlls: List[Dict[str, Any]] = []
    imp_rva, imp_sz = pe.data_dirs[1]
    if imp_rva and imp_sz:
        imp_off = pe.rva_to_offset(imp_rva)
        if imp_off is not None:
            idx = 0
            while imp_off + (idx + 1) * 20 <= pe.size:
                ilt_rva, _tds, _fchain, name_rva, iat_rva = struct.unpack_from("<IIIII", pe.data, imp_off + idx * 20)
                if not (ilt_rva or _tds or _fchain or name_rva or iat_rva):
                    break
                dll_name = pe.read_cstr(pe.rva_to_offset(name_rva))
                symbols = _read_thunk_symbols(pe, ilt_rva or iat_rva)
                dlls.append(
                    {
                        "dll": dll_name,
                        "stem": os.path.splitext(dll_name)[0].lower(),
                        "delay_load": False,
                        "count": len(symbols),
                        "symbols": symbols,
                    }
                )
                idx += 1

    delay_rva, delay_sz = pe.data_dirs[13]
    if delay_rva and delay_sz:
        doff = pe.rva_to_offset(delay_rva)
        if doff is not None:
            idx = 0
            while doff + (idx + 1) * 32 <= pe.size:
                attrs, name_rva, _hmod, _iat, int_rva, _biat, _uiat, _ts = struct.unpack_from(
                    "<8I", pe.data, doff + idx * 32
                )
                if not (attrs or name_rva or int_rva):
                    break
                # Attribute bit 0 == 1 means RVAs; 0 means VAs (convert by subtracting ImageBase).
                is_rva = bool(attrs & 1)
                nrva = name_rva if is_rva else max(0, name_rva - pe.image_base)
                irva = int_rva if is_rva else max(0, int_rva - pe.image_base)
                dll_name = pe.read_cstr(pe.rva_to_offset(nrva))
                symbols = _read_thunk_symbols(pe, irva)
                dlls.append(
                    {
                        "dll": dll_name,
                        "stem": os.path.splitext(dll_name)[0].lower(),
                        "delay_load": True,
                        "count": len(symbols),
                        "symbols": symbols,
                    }
                )
                idx += 1

    by_stem = {entry["stem"]: entry for entry in dlls}
    highlighted: Dict[str, Any] = {}
    for stem in HIGHLIGHT_IMPORT_STEMS:
        entry = by_stem.get(stem)
        if entry is not None:
            key_syms = [
                s for s in entry["symbols"] if any(s.startswith(pfx) for pfx in KEY_KERNEL_SYM_PREFIXES)
            ]
            if not key_syms:
                key_syms = entry["symbols"][:8]
            highlighted[stem] = {
                "present": True,
                "dll": entry["dll"],
                "delay_load": entry["delay_load"],
                "count": entry["count"],
                "key_symbols": key_syms[:12],
            }
        else:
            highlighted[stem] = {"present": False}

    return {"dlls": dlls, "highlighted": highlighted}


def extract_strings(pe: PEImage) -> List[Dict[str, Any]]:
    """Extract ASCII and UTF-16LE printable strings in a single linear pass."""
    entries: List[Dict[str, Any]] = []
    data = pe.data

    for m in ASCII_RUN_RE.finditer(data):
        start, end = m.start(), m.end()
        sec, rva = pe.offset_to_rva(start)
        entries.append(
            {
                "encoding": "ASCII",
                "offset": start,
                "rva": rva,
                "section": sec,
                "text": m.group().decode("ascii", errors="replace"),
                "lower": m.group().decode("ascii", errors="replace").lower(),
            }
        )

    for m in UTF16_RUN_RE.finditer(data):
        start, end = m.start(), m.end()
        # Avoid consuming the final byte of an adjacent NUL-terminated ASCII string
        # (e.g. "...Authenticate\x00\\\x00C\x00..." -> "e\x00" before "\\Callback...").
        if start > 0 and 0x20 <= data[start - 1] < 0x7F:
            start += 2
        if end - start < 8:
            continue
        sec, rva = pe.offset_to_rva(start)
        text = data[start:end].decode("utf-16le", errors="replace")
        entries.append(
            {
                "encoding": "UTF-16LE",
                "offset": start,
                "rva": rva,
                "section": sec,
                "text": text,
                "lower": text.lower(),
            }
        )

    entries.sort(key=lambda item: item["offset"])
    return entries


def query_key_strings(all_strings: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    """Match requested key string/table patterns against extracted ASCII and UTF-16LE strings."""
    results: Dict[str, Any] = {}
    for cat_id, label, qtype, terms in STRING_SPECS:
        matches: List[Dict[str, Any]] = []
        excluded_substrings = 0
        for item in all_strings:
            low = item["lower"]
            text = item["text"]
            hit = False
            if qtype == "exact":
                hit = low in terms
            elif qtype == "substr":
                hit = any(t in low for t in terms)
            elif qtype == "dsi_clean":
                if "dsi" in low:
                    if DSI_CLEAN_RE.search(text):
                        hit = True
                    else:
                        excluded_substrings += 1
            elif qtype == "mdp_clean":
                if "mdp" in low:
                    if MDP_CLEAN_RE.search(text):
                        hit = True
                    else:
                        excluded_substrings += 1
            if hit:
                matches.append(
                    {
                        "encoding": item["encoding"],
                        "section": item["section"],
                        "rva": item["rva"],
                        "offset": item["offset"],
                        "text": text,
                    }
                )
        results[cat_id] = {
            "label": label,
            "count": len(matches),
            "excluded_substring_count": excluded_substrings,
            "matches": matches,
        }
    return results


def parse_pdata_functions(pe: PEImage) -> Tuple[List[int], List[Tuple[int, int]]]:
    """Parse ARM64 .pdata RUNTIME_FUNCTION entries into sorted (begins, [(begin, end)])."""
    pdata_rva, pdata_sz = pe.data_dirs[3]
    if pdata_rva == 0 or pdata_sz == 0:
        return [], []
    pdata_off = pe.rva_to_offset(pdata_rva)
    if pdata_off is None:
        return [], []

    funcs: List[Tuple[int, int]] = []
    max_off = min(pe.size, pdata_off + pdata_sz)
    for off in range(pdata_off, max_off - 7, 8):
        begin_rva, unwind = struct.unpack_from("<II", pe.data, off)
        if begin_rva == 0:
            break
        flag = unwind & 0x3
        if flag != 0:
            func_len = ((unwind >> 2) & 0x7FF) * 4
        else:
            xoff = pe.rva_to_offset(unwind)
            if xoff is not None and xoff + 4 <= pe.size:
                hdr = struct.unpack_from("<I", pe.data, xoff)[0]
                func_len = (hdr & 0x3FFFF) * 4
            else:
                func_len = 0
        end_rva = begin_rva + max(func_len, 4)
        funcs.append((begin_rva, end_rva))

    funcs.sort(key=lambda item: item[0])
    begins = [item[0] for item in funcs]
    return begins, funcs


def lookup_pdata_func(begins: Sequence[int], funcs: Sequence[Tuple[int, int]], rva: int) -> Optional[Tuple[int, int]]:
    idx = bisect.bisect_right(begins, rva) - 1
    if idx >= 0:
        b, e = funcs[idx]
        if b <= rva < e:
            return b, e
    return None


def _sign_extend(val: int, bits: int) -> int:
    sign_bit = 1 << (bits - 1)
    if val & sign_bit:
        return val - (1 << bits)
    return val


def scan_arm64_xrefs(
    pe: PEImage,
    target_strings_by_rva: Dict[int, List[Dict[str, Any]]],
    pdata_begins: Sequence[int],
    pdata_funcs: Sequence[Tuple[int, int]],
) -> List[Dict[str, Any]]:
    """Scan executable sections for AArch64 ADR, ADRP+ADD, and ADRP+LDR targeting key string RVAs."""
    if pe.machine != 0xAA64 or not target_strings_by_rva:
        return []

    # Build map of indirect 64-bit pointer RVAs in readable non-exec data sections -> target string RVA.
    indirect_ptr_targets: Dict[int, int] = {}
    target_vas = {pe.image_base + rva: rva for rva in target_strings_by_rva}
    for sec in pe.sections:
        if sec["characteristics"] & 0x20000000:
            continue
        rptr = sec["pointer_to_raw_data"]
        rsz = sec["size_of_raw_data"]
        va = sec["virtual_address"]
        if rptr == 0 or rsz < 8 or rptr + rsz > pe.size:
            continue
        for rel in range(0, rsz - 7, 8):
            ptr_val = struct.unpack_from("<Q", pe.data, rptr + rel)[0]
            if ptr_val in target_vas:
                indirect_ptr_targets[va + rel] = target_vas[ptr_val]

    xrefs: List[Dict[str, Any]] = []
    seen_keys: Set[Tuple[int, int, str]] = set()

    def record_xref(
        sec_name: str,
        callsite_rva: int,
        adrp_rva: Optional[int],
        insn_kind: str,
        reg_desc: str,
        str_rva: int,
        ptr_slot_rva: Optional[int] = None,
    ) -> None:
        uniq = (callsite_rva, str_rva, insn_kind)
        if uniq in seen_keys:
            return
        seen_keys.add(uniq)
        callsite_off = pe.rva_to_offset(callsite_rva)
        fn = lookup_pdata_func(pdata_begins, pdata_funcs, callsite_rva)
        strs = target_strings_by_rva[str_rva]
        xrefs.append(
            {
                "section": sec_name,
                "callsite_rva": callsite_rva,
                "callsite_offset": callsite_off,
                "adrp_rva": adrp_rva,
                "kind": insn_kind,
                "registers": reg_desc,
                "func_begin_rva": fn[0] if fn else None,
                "func_end_rva": fn[1] if fn else None,
                "target_rva": str_rva,
                "ptr_slot_rva": ptr_slot_rva,
                "target_strings": [s["text"] for s in strs],
                "categories": sorted({s["category"] for s in strs}),
            }
        )

    for sec in pe.sections:
        if not (sec["characteristics"] & 0x20000000):
            continue
        va = sec["virtual_address"]
        rptr = sec["pointer_to_raw_data"]
        rsz = sec["size_of_raw_data"]
        if rptr == 0 or rsz < 4 or rptr + rsz > pe.size:
            continue
        code = pe.data[rptr : rptr + rsz]

        # Track per-register (adrp_rva, page_rva) within a tight instruction window.
        adrp_state: Dict[int, Tuple[int, int]] = {}
        for off in range(0, len(code) - 3, 4):
            insn = struct.unpack_from("<I", code, off)[0]
            pc = va + off

            # Expire stale ADRP entries beyond 128 bytes (32 instructions).
            if adrp_state:
                stale = [r for r, (ap, _) in adrp_state.items() if pc - ap > 128]
                for r in stale:
                    del adrp_state[r]

            # 1. ADR Xd, #imm21
            if (insn & 0x9F000000) == 0x10000000:
                immlo = (insn >> 29) & 0x3
                immhi = (insn >> 5) & 0x7FFFF
                imm21 = _sign_extend((immhi << 2) | immlo, 21)
                rd = insn & 0x1F
                target = pc + imm21
                if target in target_strings_by_rva:
                    record_xref(sec["name"], pc, None, "ADR", f"X{rd}", target)
                adrp_state.pop(rd, None)
                continue

            # 2. ADRP Xd, #imm33
            if (insn & 0x9F000000) == 0x90000000:
                immlo = (insn >> 29) & 0x3
                immhi = (insn >> 5) & 0x7FFFF
                imm33 = _sign_extend(((immhi << 2) | immlo) << 12, 33)
                rd = insn & 0x1F
                if rd != 31:
                    page = (pc & ~0xFFF) + imm33
                    adrp_state[rd] = (pc, page)
                continue

            # 3. 64-bit ADD (immediate): sf=1, op=0, S=0, bits[28:23]=100010
            if (insn & 0xFF800000) == 0x91000000:
                sh = (insn >> 22) & 0x1
                imm12 = (insn >> 10) & 0xFFF
                rn = (insn >> 5) & 0x1F
                rd = insn & 0x1F
                if rn != 31 and rn in adrp_state:
                    adrp_pc, page = adrp_state[rn]
                    target = page + (imm12 << (12 if sh else 0))
                    if target in target_strings_by_rva:
                        rd_name = "SP" if rd == 31 else f"X{rd}"
                        record_xref(
                            sec["name"],
                            pc,
                            adrp_pc,
                            "ADRP+ADD",
                            f"X{rn}->{rd_name}",
                            target,
                        )
                if rd != 31:
                    adrp_state.pop(rd, None)
                continue

            # 4. Load/Store unsigned immediate: bits[29:27]=111, bits[25:24]=01
            if (insn & 0x3B000000) == 0x39000000:
                size = (insn >> 30) & 0x3
                v = (insn >> 26) & 0x1
                opc = (insn >> 22) & 0x3
                imm12 = (insn >> 10) & 0xFFF
                rn = (insn >> 5) & 0x1F
                rt = insn & 0x1F

                is_load = False
                scale = size
                if v == 0:
                    if opc == 1 or (opc == 2 and size in (0, 1, 2)) or (opc == 3 and size in (0, 1)):
                        is_load = True
                else:
                    if opc == 1:
                        is_load = True
                    elif opc == 3 and size == 0:
                        is_load = True
                        scale = 4

                if is_load and rn != 31 and rn in adrp_state:
                    adrp_pc, page = adrp_state[rn]
                    target = page + (imm12 << scale)
                    if target in target_strings_by_rva:
                        rt_name = ("V" if v else "X") + str(rt)
                        record_xref(
                            sec["name"],
                            pc,
                            adrp_pc,
                            "ADRP+LDR",
                            f"X{rn}->{rt_name}",
                            target,
                        )
                    elif v == 0 and size == 3 and opc == 1 and target in indirect_ptr_targets:
                        str_rva = indirect_ptr_targets[target]
                        record_xref(
                            sec["name"],
                            pc,
                            adrp_pc,
                            "ADRP+LDR(ptr)",
                            f"X{rn}->X{rt}",
                            str_rva,
                            ptr_slot_rva=target,
                        )

                if v == 0 and is_load and rt != 31:
                    adrp_state.pop(rt, None)
                continue

            # 5. MOV Xd, Xm (ORR Xd, XZR, Xm): sf=1, opc=01, N=0, shift=00, imm6=0, Rn=31
            if (insn & 0xFFE0FFE0) == 0xAA0003E0:
                rm = (insn >> 16) & 0x1F
                rd = insn & 0x1F
                if rd != 31:
                    if rm != 31 and rm in adrp_state:
                        adrp_state[rd] = adrp_state[rm]
                    else:
                        adrp_state.pop(rd, None)
                continue

            # 6. Control-flow invalidation: clear all on unconditional B/BR/RET,
            # clear caller-saved X0..X18 on BL/BLR.
            if (insn & 0xFC000000) == 0x14000000 or (insn & 0xFEFFF000) in (0xD61F0000, 0xD65F0000):
                adrp_state.clear()
                continue
            if (insn & 0xFC000000) == 0x94000000 or (insn & 0xFFFFFC1F) == 0xD63F0000:
                for r in range(19):
                    adrp_state.pop(r, None)
                continue

            # 7. Other common integer rd-clobbering immediate instructions (SUB/MOVZ/MOVN/MOVK)
            if (insn & 0x7F800000) == 0x51000000 or (insn & 0x1F800000) == 0x12800000:
                rd = insn & 0x1F
                if rd != 31:
                    adrp_state.pop(rd, None)

    xrefs.sort(key=lambda item: item["callsite_rva"])
    return xrefs


def analyze_pe(path: str) -> Dict[str, Any]:
    """Run full read-only PE, version, import, string, and ARM64 xref analysis."""
    pe = PEImage(path)
    version_info = parse_rsrc_version(pe)
    imports = parse_imports(pe)
    pdata_begins, pdata_funcs = parse_pdata_functions(pe)
    ep_func = lookup_pdata_func(pdata_begins, pdata_funcs, pe.entry_point_rva)
    ep_sec, ep_off = pe.offset_to_rva(pe.rva_to_offset(pe.entry_point_rva) or -1)

    all_strings = extract_strings(pe)
    key_strings = query_key_strings(all_strings)

    target_strings_by_rva: Dict[int, List[Dict[str, Any]]] = {}
    for cat_id, cat_info in key_strings.items():
        for m in cat_info["matches"]:
            rva = m["rva"]
            if rva is not None:
                target_strings_by_rva.setdefault(rva, []).append(
                    {"category": cat_id, "text": m["text"]}
                )

    xrefs = scan_arm64_xrefs(pe, target_strings_by_rva, pdata_begins, pdata_funcs)

    xrefs_by_cat: Dict[str, List[Dict[str, Any]]] = {}
    for xr in xrefs:
        for cat in xr["categories"]:
            xrefs_by_cat.setdefault(cat, []).append(xr)

    return {
        "path": os.path.abspath(path),
        "filename": os.path.basename(path),
        "file_size": pe.size,
        "sha256": pe.sha256,
        "header": {
            "format": "PE32+" if pe.is_pe64 else "PE32",
            "machine": pe.machine,
            "machine_name": MACHINE_NAMES.get(pe.machine, f"0x{pe.machine:04X}"),
            "time_date_stamp": pe.time_date_stamp,
            "time_date_stamp_utc": format_utc(pe.time_date_stamp),
            "address_of_entry_point_rva": pe.entry_point_rva,
            "entry_point_section": ep_sec if ep_off is not None else None,
            "entry_point_func_range": [ep_func[0], ep_func[1]] if ep_func else None,
            "image_base": pe.image_base,
            "size_of_image": pe.size_of_image,
            "characteristics": pe.characteristics,
            "pdata_function_count": len(pdata_funcs),
        },
        "sections": pe.sections,
        "version_info": version_info,
        "imports": imports,
        "key_strings": key_strings,
        "xrefs": xrefs,
        "xrefs_by_category": xrefs_by_cat,
    }


def _fmt_hex(val: Optional[int], width: int = 8) -> str:
    if val is None:
        return "None"
    return f"0x{val:0{width}X}"


def format_report(report: Dict[str, Any], max_hits: int = 12) -> str:
    """Format a concise human-readable report for a single analyzed PE."""
    lines: List[str] = []
    hdr = report["header"]
    lines.append("=" * 80)
    lines.append(f"PE: {report['path']}")
    lines.append("=" * 80)
    lines.append(f"FileSize    : {report['file_size']} bytes ({report['file_size'] / (1024 * 1024):.2f} MiB)")
    lines.append(f"SHA-256     : {report['sha256']}")
    lines.append(f"Format      : {hdr['format']} | Machine: 0x{hdr['machine']:04X} ({hdr['machine_name']})")
    lines.append(
        f"TimeStamp   : 0x{hdr['time_date_stamp']:08X} ({hdr['time_date_stamp_utc']})"
    )
    ep_extra = ""
    if hdr["entry_point_func_range"]:
        fb, fe = hdr["entry_point_func_range"]
        ep_extra = f" [func 0x{fb:08X}..0x{fe:08X}]"
    lines.append(
        f"EntryPoint  : 0x{hdr['address_of_entry_point_rva']:08X} (sec={hdr['entry_point_section']}){ep_extra}"
    )
    lines.append(
        f"ImageBase   : 0x{hdr['image_base']:016X} | SizeOfImage: 0x{hdr['size_of_image']:08X} | .pdata funcs: {hdr['pdata_function_count']}"
    )

    lines.append("\n[Sections]")
    lines.append("  Name       VirtAddr    VirtSize    RawPtr      RawSize     Chars       Flags")
    for sec in report["sections"]:
        lines.append(
            f"  {sec['name']:<9s}  0x{sec['virtual_address']:08X}  0x{sec['virtual_size']:08X}  "
            f"0x{sec['pointer_to_raw_data']:08X}  0x{sec['size_of_raw_data']:08X}  "
            f"0x{sec['characteristics']:08X}  {sec['characteristics_flags']}"
        )

    lines.append("\n[Version Info (.rsrc)]")
    vi = report["version_info"]
    if not vi.get("present"):
        lines.append("  RT_VERSION not present")
    else:
        ffi = vi.get("fixed_file_info")
        if ffi:
            lines.append(
                f"  VS_FIXEDFILEINFO : FileVersion={ffi['file_version']} | ProductVersion={ffi['product_version']} "
                f"(sig={ffi['signature']}, OS={ffi['file_os']}, type={ffi['file_type']})"
            )
        summary = vi.get("summary", {})
        lines.append(
            f"  StringFileInfo   : FileVersion={summary.get('FileVersion')!r} | "
            f"ProductVersion={summary.get('ProductVersion')!r} | "
            f"OriginalFilename={summary.get('OriginalFilename')!r} | "
            f"InternalName={summary.get('InternalName')!r}"
        )
        if summary.get("FileDescription"):
            lines.append(f"  FileDescription  : {summary['FileDescription']!r}")
        if summary.get("CompanyName"):
            lines.append(f"  CompanyName      : {summary['CompanyName']!r}")

    lines.append("\n[Import Table]")
    imps = report["imports"]
    for dll in imps["dlls"]:
        tag = " (delay)" if dll["delay_load"] else ""
        preview = ", ".join(dll["symbols"][:6])
        more = f", ... (+{dll['count'] - 6})" if dll["count"] > 6 else ""
        lines.append(f"  {dll['dll']}{tag}: {dll['count']} imports -> {preview}{more}")
    lines.append("  Highlighted DLL Check:")
    for stem in HIGHLIGHT_IMPORT_STEMS:
        hl = imps["highlighted"][stem]
        if hl["present"]:
            lines.append(
                f"    {stem:<11s}: PRESENT ({hl['dll']}, {hl['count']} syms; key: {', '.join(hl['key_symbols'][:6])})"
            )
        else:
            lines.append(f"    {stem:<11s}: NOT statically imported")

    lines.append("\n[Key Strings & Tables]")
    for cat_id, _label, _qtype, _terms in STRING_SPECS:
        cat = report["key_strings"][cat_id]
        excl = cat.get("excluded_substring_count", 0)
        extra = f" (excluded {excl} false-substring hits)" if excl else ""
        lines.append(f"  {cat['label']}: {cat['count']} hits{extra}")
        shown = cat["matches"] if max_hits <= 0 else cat["matches"][:max_hits]
        for m in shown:
            txt = m["text"] if len(m["text"]) <= 96 else m["text"][:93] + "..."
            lines.append(
                f"    [{m['encoding']:8s}] sec={m['section']:<8s} RVA={_fmt_hex(m['rva'])} Off={_fmt_hex(m['offset'])} {txt!r}"
            )
        if max_hits > 0 and cat["count"] > max_hits:
            lines.append(f"    ... ({cat['count'] - max_hits} more; pass --verbose or --json to view all)")

    lines.append(f"\n[ARM64 Cross-References ({len(report['xrefs'])} total hits)]")
    if not report["xrefs"]:
        lines.append("  No ADR / ADRP+ADD / ADRP+LDR references matched target string RVAs.")
    else:
        for cat_id, _label, _qtype, _terms in STRING_SPECS:
            cat_xrefs = report["xrefs_by_category"].get(cat_id, [])
            if not cat_xrefs:
                continue
            lines.append(f"  Category: {report['key_strings'][cat_id]['label']} ({len(cat_xrefs)} xrefs)")
            shown = cat_xrefs if max_hits <= 0 else cat_xrefs[:max_hits]
            for xr in shown:
                fn_str = (
                    f"func=0x{xr['func_begin_rva']:08X}..0x{xr['func_end_rva']:08X}"
                    if xr["func_begin_rva"] is not None
                    else "func=unknown"
                )
                adrp_str = f"adrp=0x{xr['adrp_rva']:08X} " if xr["adrp_rva"] is not None else ""
                ptr_str = f" via ptr@0x{xr['ptr_slot_rva']:08X}" if xr["ptr_slot_rva"] is not None else ""
                t_preview = xr["target_strings"][0]
                if len(t_preview) > 72:
                    t_preview = t_preview[:69] + "..."
                lines.append(
                    f"    {xr['kind']:13s} sec={xr['section']:<6s} callsite={_fmt_hex(xr['callsite_rva'])} "
                    f"(off={_fmt_hex(xr['callsite_offset'])}) {adrp_str}{xr['registers']} ({fn_str}) "
                    f"-> RVA=0x{xr['target_rva']:08X}{ptr_str} {t_preview!r}"
                )
            if max_hits > 0 and len(cat_xrefs) > max_hits:
                lines.append(f"    ... ({len(cat_xrefs) - max_hits} more; pass --verbose or --json to view all)")

    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "paths",
        nargs="*",
        help="One or more PE/.sys paths (defaults to staged qcdxkm8250.sys and qcdxkmrs38250.sys).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit full analysis results as JSON to stdout.",
    )
    parser.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Show all string matches and ARM64 xrefs instead of truncating per category.",
    )
    parser.add_argument(
        "--max-hits",
        type=int,
        default=12,
        help="Max string/xref rows printed per category in text mode (default: 12; 0 = unlimited).",
    )
    args = parser.parse_args(argv)

    targets = list(args.paths) if args.paths else list(DEFAULT_PE_PATHS)
    reports: List[Dict[str, Any]] = []
    for path in targets:
        if not os.path.isfile(path):
            print(f"error: file not found: {path}", file=sys.stderr)
            return 2
        try:
            reports.append(analyze_pe(path))
        except (OSError, struct.error, ValueError) as exc:
            print(f"error: failed to analyze {path}: {exc}", file=sys.stderr)
            return 1

    if args.json:
        print(json.dumps(reports, indent=2))
    else:
        limit = 0 if args.verbose else args.max_hits
        for idx, rep in enumerate(reports):
            if idx:
                print()
            print(format_report(rep, max_hits=limit))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
