#!/usr/bin/env python3
"""Repack a Rockchip RSCE resource.img with custom U-Boot and Linux boot splashes.

Reads the target device's own 55-block (112,640-byte) RSCE container extracted
from /dev/block/by-name/boot (offset 3219, bs=2048), preserves its rk-kernel.dtb
(and any other non-logo entries) untouched, replaces logo.bmp and
logo_kernel.bmp with OpenMixPad's 8-bit BI_RLE8 bitmaps, and writes an exact
112,640-byte output image.

Pure Python stdlib — no external tools or libraries required.
"""

from __future__ import annotations

import hashlib
import os
import struct
import sys

BUDGET_BYTES = 55 * 2048  # 112,640 bytes (exact 55-block slot in boot partition)


def unpack_rsce(data: bytes) -> list[tuple[str, bytes]]:
    if len(data) < 512 or data[0:4] != b"RSCE":
        raise ValueError("input is not a valid Rockchip RSCE image (missing RSCE magic)")
    n_entries = struct.unpack_from("<I", data, 12)[0]
    if n_entries == 0 or 512 * (1 + n_entries) > len(data):
        raise ValueError(f"invalid RSCE entry count: {n_entries}")
    entries: list[tuple[str, bytes]] = []
    for i in range(n_entries):
        off = 512 * (1 + i)
        ent = data[off : off + 512]
        if ent[0:4] != b"ENTR":
            raise ValueError(f"entry {i} missing ENTR magic")
        name = ent[4:0xE0].split(b"\x00", 1)[0].decode("ascii", errors="strict")
        _, blk, sz = struct.unpack_from("<III", ent, 0x100)
        start = blk * 512
        end = start + sz
        if end > len(data):
            raise ValueError(f"entry '{name}' exceeds image bounds ({end} > {len(data)})")
        entries.append((name, data[start:end]))
    return entries


def pack_rsce(files: list[tuple[str, bytes]], budget: int = BUDGET_BYTES) -> bytes:
    hdr = bytearray(512)
    hdr[0:4] = b"RSCE"
    struct.pack_into("<HH", hdr, 4, 0, 0)
    hdr[8] = 1  # blksz (512B)
    hdr[9] = 1  # tbl_offset
    hdr[10] = 1  # tbl_ent_sz
    hdr[11] = 0
    struct.pack_into("<I", hdr, 12, len(files))

    entry_blocks: list[bytes] = []
    payload = bytearray()
    current_block = 1 + len(files)

    for name, blob in files:
        name_bytes = name.encode("ascii")
        if len(name_bytes) >= 0xDC:
            raise ValueError(f"entry name too long: {name}")
        ent = bytearray(512)
        ent[0:4] = b"ENTR"
        ent[4 : 4 + len(name_bytes)] = name_bytes
        ent[0xE0 : 0xE0 + 20] = hashlib.sha1(blob).digest()
        struct.pack_into("<III", ent, 0x100, 20, current_block, len(blob))
        entry_blocks.append(bytes(ent))

        pad = (512 - (len(blob) % 512)) % 512
        payload.extend(blob)
        payload.extend(b"\x00" * pad)
        current_block += (len(blob) + 511) // 512

    out = bytes(hdr) + b"".join(entry_blocks) + bytes(payload)
    if len(out) > budget:
        raise ValueError(
            f"repacked RSCE image ({len(out)} bytes) exceeds {budget}-byte boot slot budget"
        )
    if len(out) < budget:
        out += b"\x00" * (budget - len(out))
    return out


def main() -> int:
    if len(sys.argv) != 5:
        print(
            f"Usage: {sys.argv[0]} <orig_resource.img> <logo.bmp> <logo_kernel.bmp> <out_resource.img>",
            file=sys.stderr,
        )
        return 2

    orig_path, uboot_bmp_path, kernel_bmp_path, out_path = sys.argv[1:5]
    with open(orig_path, "rb") as fh:
        orig_data = fh.read()
    with open(uboot_bmp_path, "rb") as fh:
        uboot_bmp = fh.read()
    with open(kernel_bmp_path, "rb") as fh:
        kernel_bmp = fh.read()

    if uboot_bmp[0:2] != b"BM" or kernel_bmp[0:2] != b"BM":
        raise ValueError("logo.bmp and logo_kernel.bmp must be BMP files")

    orig_entries = unpack_rsce(orig_data)
    preserved = [(n, d) for (n, d) in orig_entries if n not in ("logo.bmp", "logo_kernel.bmp")]
    if not any(n == "rk-kernel.dtb" and len(d) > 0 for n, d in preserved):
        raise ValueError("rk-kernel.dtb not found in original RSCE image; refusing to repack")

    new_entries = preserved + [
        ("logo.bmp", uboot_bmp),
        ("logo_kernel.bmp", kernel_bmp),
    ]
    repacked = pack_rsce(new_entries)
    assert len(repacked) == BUDGET_BYTES

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as fh:
        fh.write(repacked)

    print(
        f"Repacked {out_path} ({len(repacked)} bytes, sha256={hashlib.sha256(repacked).hexdigest()[:16]}...)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
