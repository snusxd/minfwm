#!/usr/bin/env python3
"""Embed compiled loader (__TEXT,__text) and payload Mach-O bytes into a C header."""
import argparse
import struct
from pathlib import Path


def extract_macho_text_and_pthread_offset(obj_path: Path) -> tuple[bytes, int]:
    data = obj_path.read_bytes()
    magic, = struct.unpack_from("<I", data, 0)
    if magic != 0xFEEDFACF:
        raise ValueError(f"{obj_path}: expected 64-bit Mach-O object (0xFEEDFACF), got 0x{magic:08x}")
    ncmds, _ = struct.unpack_from("<II", data, 16)
    offset = 32
    text_bytes = None
    text_addr = 0
    symoff = nsyms = stroff = strsize = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmd == 0x19:  # LC_SEGMENT_64
            nsects, = struct.unpack_from("<I", data, offset + 64)
            sect_off = offset + 72
            for _ in range(nsects):
                sectname = data[sect_off:sect_off + 16].split(b"\x00", 1)[0]
                segname = data[sect_off + 16:sect_off + 32].split(b"\x00", 1)[0]
                if segname == b"__TEXT" and sectname == b"__text":
                    text_addr, size, fileoff = struct.unpack_from("<QQI", data, sect_off + 32)
                    text_bytes = data[fileoff:fileoff + size]
                sect_off += 80
        elif cmd == 0x02:  # LC_SYMTAB
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, offset + 8)
        offset += cmdsize
    if text_bytes is None:
        raise ValueError(f"{obj_path}: __TEXT,__text section not found")

    strtab = data[stroff:stroff + strsize]
    pthread_offset = None
    for i in range(nsyms):
        n_strx, _, _, _, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        name = strtab[n_strx:].split(b"\x00", 1)[0]
        if name == b"_pthread_entry":
            pthread_offset = n_value - text_addr
            break
    if pthread_offset is None:
        raise ValueError(f"{obj_path}: _pthread_entry symbol not found")
    return text_bytes, pthread_offset


def format_array(name: str, payload: bytes) -> str:
    lines = [f"static const uint8_t {name}[] = {{"]
    for i in range(0, len(payload), 16):
        chunk = ", ".join(f"0x{b:02x}" for b in payload[i:i + 16])
        lines.append(f"    {chunk},")
    lines.append("};")
    lines.append(f"static const size_t {name}_len = sizeof({name});")
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--loader", type=Path)
    parser.add_argument("--injector", type=Path)
    parser.add_argument("--payload", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    sections = [
        "#pragma once",
        "#include <stddef.h>",
        "#include <stdint.h>",
        "",
    ]
    if args.loader is not None:
        loader_text, pthread_offset = extract_macho_text_and_pthread_offset(args.loader)
        sections.extend([
            f"static const size_t minfwm_sa_pthread_entry_offset = {pthread_offset}u;",
            "",
            format_array("minfwm_sa_loader_bytes", loader_text),
            "",
        ])
    if args.injector is not None:
        sections.extend([
            format_array("minfwm_sa_injector_bytes", args.injector.read_bytes()),
            "",
        ])
    if args.payload is not None:
        sections.extend([
            format_array("minfwm_sa_payload_bytes", args.payload.read_bytes()),
            "",
        ])

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text("\n".join(sections), encoding="utf-8")


if __name__ == "__main__":
    main()
