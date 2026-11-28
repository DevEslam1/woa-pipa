#!/usr/bin/env python3
"""Squash Qualcomm split PIL firmware (<name>.mdt + <name>.bNN) into a single ELF .mbn.

Reimplements linux-msm/pil-squasher in pure Python 3 (supporting both ELF32 and ELF64)
for converting Xiaomi-signed split firmware (e.g. a650_zap.mdt + .b00..b02 -> qcdxkmsuc8250.mbn,
or venus.mdt + .b00..bNN -> qcvss8250.mbn).
"""
import argparse
import hashlib
import os
import struct
import sys

ELF_MAGIC = b"\x7fELF"
ELFCLASS32 = 1
ELFCLASS64 = 2
PT_LOAD = 1
QCOM_SEG_HASH = 2  # (p_flags >> 24) & 7 == 2


def parse_ehdr(data: bytes):
    if data[:4] != ELF_MAGIC:
        raise ValueError("Not an ELF file")
    e_class = data[4]
    e_data = data[5]
    if e_data != 1:
        raise ValueError(f"Unsupported ELF endianness: {e_data}")
    if e_class == ELFCLASS32:
        ehdr_fmt = "<16s2H5I6H"
        ehdr_sz = struct.calcsize(ehdr_fmt)
        fields = struct.unpack_from(ehdr_fmt, data, 0)
        # e_phoff=fields[5], e_phentsize=fields[9], e_phnum=fields[10]
        return False, ehdr_sz, fields[5], fields[9], fields[10]
    elif e_class == ELFCLASS64:
        ehdr_fmt = "<16s2HI3QI6H"
        ehdr_sz = struct.calcsize(ehdr_fmt)
        fields = struct.unpack_from(ehdr_fmt, data, 0)
        # e_phoff=fields[5], e_phentsize=fields[9], e_phnum=fields[10]
        return True, ehdr_sz, fields[5], fields[9], fields[10]
    else:
        raise ValueError(f"Unsupported ELF class: {e_class}")


def parse_phdr(data: bytes, offset: int, is_64: bool):
    if is_64:
        # Elf64_Phdr: p_type(I), p_flags(I), p_offset(Q), p_vaddr(Q), p_paddr(Q), p_filesz(Q), p_memsz(Q), p_align(Q)
        p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, _ = struct.unpack_from(
            "<2I6Q", data, offset
        )
    else:
        # Elf32_Phdr: p_type(I), p_offset(I), p_vaddr(I), p_paddr(I), p_filesz(I), p_memsz(I), p_flags(I), p_align(I)
        p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_flags, _ = struct.unpack_from(
            "<8I", data, offset
        )
    return p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz


def squash(mdt_path: str, out_path: str) -> None:
    if not mdt_path.endswith(".mdt"):
        raise ValueError(f"Expected a .mdt header file, got: {mdt_path}")
    prefix = mdt_path[:-4]
    with open(mdt_path, "rb") as f:
        mdt_data = f.read()

    is_64, ehdr_sz, phoff, phentsize, phnum = parse_ehdr(mdt_data)
    if phnum == 0:
        raise ValueError("ELF has 0 program headers")

    ph0 = parse_phdr(mdt_data, phoff, is_64)
    hash_offset = ph0[5]  # phdr[0].p_filesz

    phdrs = [parse_phdr(mdt_data, phoff + i * phentsize, is_64) for i in range(phnum)]
    max_end = max(
        [ehdr_sz, phoff + phnum * phentsize]
        + [p_offset + p_filesz for (_, _, p_offset, _, _, p_filesz, _) in phdrs if p_filesz > 0]
    )

    out = bytearray(max_end)
    out[:ehdr_sz] = mdt_data[:ehdr_sz]
    out[phoff : phoff + phnum * phentsize] = mdt_data[phoff : phoff + phnum * phentsize]

    print(
        f"Squashing {mdt_path} (ELF{64 if is_64 else 32}, {phnum} segments) -> {out_path}"
    )
    for i, (p_type, p_flags, p_offset, p_vaddr, _, p_filesz, _) in enumerate(phdrs):
        if p_filesz == 0:
            print(f"  seg[{i:02d}] flags={p_flags:#010x} p_filesz=0 (skip)")
            continue
        seg_type = (p_flags >> 24) & 7
        seg = b""
        src_desc = ""
        if seg_type == QCOM_SEG_HASH and hash_offset < len(mdt_data):
            seg = mdt_data[hash_offset : hash_offset + p_filesz]
            if len(seg) == p_filesz:
                src_desc = f"mdt@{hash_offset:#x}"
                hash_offset += p_filesz
            else:
                raise IOError(
                    f"Segment {i}: hash slice truncated in .mdt ({len(seg)} != {p_filesz})"
                )
        if not seg:
            bxx_path = f"{prefix}.b{i:02d}"
            if not os.path.isfile(bxx_path):
                raise FileNotFoundError(f"Missing segment file: {bxx_path}")
            with open(bxx_path, "rb") as bf:
                seg = bf.read()
            if len(seg) < p_filesz:
                raise IOError(
                    f"{bxx_path} smaller than p_filesz ({len(seg)} < {p_filesz})"
                )
            if len(seg) != p_filesz:
                seg = seg[:p_filesz]
            src_desc = os.path.basename(bxx_path)
        out[p_offset : p_offset + p_filesz] = seg
        print(
            f"  seg[{i:02d}] type={p_type} flags={p_flags:#010x} off={p_offset:#08x} "
            f"sz={p_filesz:#08x} <- {src_desc}"
        )

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(out)

    sha256 = hashlib.sha256(out).hexdigest()
    print(f"Wrote {out_path} ({len(out)} bytes, sha256={sha256})")


def validate_elf(mbn_path: str) -> None:
    with open(mbn_path, "rb") as f:
        data = f.read()
    is_64, _, phoff, phentsize, phnum = parse_ehdr(data)
    for i in range(phnum):
        p_type, _, p_offset, _, _, p_filesz, _ = parse_phdr(
            data, phoff + i * phentsize, is_64
        )
        if p_filesz > 0 and p_offset + p_filesz > len(data):
            raise ValueError(
                f"Segment {i} out of file bounds: {p_offset}+{p_filesz} > {len(data)}"
            )


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("mdt", help="Input .mdt header file")
    ap.add_argument("output", help="Output squashed .mbn file")
    args = ap.parse_args()
    squash(args.mdt, args.output)
    validate_elf(args.output)


if __name__ == "__main__":
    main()
