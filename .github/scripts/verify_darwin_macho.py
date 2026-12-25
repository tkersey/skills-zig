#!/usr/bin/env python3
"""Verify cross-compiled Darwin arm64 Mach-O release binaries on any host OS.

Checks:
1. 64-bit ARM64 Mach-O MH_EXECUTE header with baseline CPU subtype.
2. LC_BUILD_VERSION targeting PLATFORM_MACOS with minos 15.0.0.
3. Dynamic imports restricted strictly to /usr/lib/libSystem.B.dylib.
4. Embedded Apple Silicon ad-hoc LC_CODE_SIGNATURE (SHA-256 CodeDirectory)
   with every code-page SHA-256 digest cryptographically verified against the
   binary bytes up to codeLimit.
5. Embedded CLI version string and absence of forbidden domain vocabulary.
"""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
CPU_SUBTYPE_ARM64_ALL = 0
MH_EXECUTE = 2

LC_LOAD_DYLIB = 0x0C
LC_CODE_SIGNATURE = 0x1D
LC_LAZY_LOAD_DYLIB = 0x20
LC_BUILD_VERSION = 0x32
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_LOAD_UPWARD_DYLIB = 0x80000023
DYLIB_COMMANDS = {
    LC_LOAD_DYLIB,
    LC_LAZY_LOAD_DYLIB,
    LC_LOAD_WEAK_DYLIB,
    LC_REEXPORT_DYLIB,
    LC_LOAD_UPWARD_DYLIB,
}

PLATFORM_MACOS = 1
EXPECTED_MINOS = 0x000F0000  # macOS 15.0.0
ALLOWED_DYLIB = "/usr/lib/libSystem.B.dylib"

CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSSLOT_CODEDIRECTORY = 0
CS_ADHOC = 0x00000002
CS_HASHTYPE_SHA256 = 2

MAX_BINARY_BYTES = 256 * 1024 * 1024
MAX_VERSION_FILE_BYTES = 1024
MAX_LOAD_COMMANDS = 4096
MAX_SUPERBLOB_SLOTS = 64
MAX_CODE_SLOTS = (MAX_BINARY_BYTES + 4095) // 4096


class VerificationError(Exception):
    pass


def fail(message: str) -> None:
    raise VerificationError(message)


def locate_code_directory(sig: bytes, datasize: int) -> bytes:
    sb_magic, sb_length, sb_count = struct.unpack_from(">III", sig, 0)
    if sb_magic != CSMAGIC_EMBEDDED_SIGNATURE:
        fail(f"unexpected SuperBlob magic: 0x{sb_magic:08x}")
    if sb_count > MAX_SUPERBLOB_SLOTS:
        fail(f"SuperBlob slot count exceeds bound: {sb_count}")
    if sb_length > datasize or sb_length < 12 + sb_count * 8:
        fail(f"invalid SuperBlob length={sb_length} count={sb_count} datasize={datasize}")

    cd_offset = None
    for idx in range(sb_count):
        slot_type, blob_offset = struct.unpack_from(">II", sig, 12 + idx * 8)
        if slot_type == CSSLOT_CODEDIRECTORY:
            cd_offset = blob_offset
            break
    if cd_offset is None:
        fail("SuperBlob missing CSSLOT_CODEDIRECTORY")
    if cd_offset + 44 > sb_length:
        fail(f"CodeDirectory offset out of bounds: {cd_offset}")

    cd_magic, cd_length = struct.unpack_from(">II", sig, cd_offset)
    if cd_magic != CSMAGIC_CODEDIRECTORY:
        fail(f"unexpected CodeDirectory magic: 0x{cd_magic:08x}")
    if cd_offset + cd_length > sb_length or cd_length < 44:
        fail(f"invalid CodeDirectory length: {cd_length}")
    return sig[cd_offset : cd_offset + cd_length]


def verify_code_signature(data: bytes, dataoff: int, datasize: int) -> dict[str, object]:
    if dataoff <= 0 or datasize < 12 or dataoff + datasize > len(data):
        fail(f"invalid LC_CODE_SIGNATURE bounds: offset={dataoff} size={datasize} len={len(data)}")

    cd = locate_code_directory(data[dataoff : dataoff + datasize], datasize)
    (
        _cd_magic,
        cd_length,
        cd_version,
        cd_flags,
        hash_offset,
        ident_offset,
        n_special_slots,
        n_code_slots,
        code_limit32,
        hash_size,
        hash_type,
        _platform,
        page_size_shift,
        _spare2,
    ) = struct.unpack_from(">9IBBBBI", cd, 0)

    if (cd_flags & CS_ADHOC) == 0:
        fail(f"CodeDirectory is not ad-hoc signed: flags=0x{cd_flags:08x}")
    if hash_type != CS_HASHTYPE_SHA256 or hash_size != 32:
        fail(f"CodeDirectory must use SHA-256 (got type={hash_type} size={hash_size})")
    if page_size_shift < 12 or page_size_shift > 16:
        fail(f"unexpected CodeDirectory pageSizeShift={page_size_shift}")
    if n_code_slots > MAX_CODE_SLOTS:
        fail(f"CodeDirectory nCodeSlots exceeds bound: {n_code_slots}")

    code_limit = code_limit32
    if cd_version >= 0x20300 and cd_length >= 64:
        (code_limit64,) = struct.unpack_from(">Q", cd, 56)
        if code_limit64 != 0:
            code_limit = code_limit64
    if code_limit <= 0 or code_limit > dataoff:
        fail(f"invalid CodeDirectory codeLimit={code_limit} (dataoff={dataoff})")

    page_size = 1 << page_size_shift
    expected_slots = (code_limit + page_size - 1) // page_size
    if n_code_slots != expected_slots:
        fail(f"CodeDirectory nCodeSlots={n_code_slots}, expected {expected_slots}")
    if ident_offset >= len(cd) or b"\x00" not in cd[ident_offset:]:
        fail("CodeDirectory missing NUL-terminated identifier")
    ident = cd[ident_offset : cd.index(b"\x00", ident_offset)].decode("utf-8", errors="replace")
    if hash_offset < n_special_slots * hash_size or hash_offset + n_code_slots * hash_size > len(cd):
        fail("CodeDirectory hash table bounds invalid")

    for slot in range(n_code_slots):
        start = slot * page_size
        end = min(start + page_size, code_limit)
        if hashlib.sha256(data[start:end]).digest() != cd[hash_offset + slot * 32 : hash_offset + (slot + 1) * 32]:
            fail(f"CodeDirectory SHA-256 mismatch at page slot {slot} ({start}..{end})")

    return {
        "identifier": ident,
        "version": f"0x{cd_version:x}",
        "code_slots": n_code_slots,
        "page_size": page_size,
    }


def scan_load_commands(
    data: bytes, ncmds: int, sizeofcmds: int
) -> tuple[list[tuple[int, int, int]], list[str], list[tuple[int, int]]]:
    if ncmds > MAX_LOAD_COMMANDS:
        fail(f"load command count exceeds bound: {ncmds}")
    offset = 32
    end_cmds = 32 + sizeofcmds
    build_versions: list[tuple[int, int, int]] = []
    dylibs: list[str] = []
    code_sigs: list[tuple[int, int]] = []

    for idx in range(ncmds):
        if offset + 8 > end_cmds:
            fail(f"load command {idx} header truncated")
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > end_cmds:
            fail(f"load command {idx} (0x{cmd:x}) invalid cmdsize={cmdsize}")
        if cmd == LC_BUILD_VERSION:
            if cmdsize < 24:
                fail(f"LC_BUILD_VERSION too small: {cmdsize}")
            platform, minos, sdk, _ntools = struct.unpack_from("<IIII", data, offset + 8)
            build_versions.append((platform, minos, sdk))
        elif cmd in DYLIB_COMMANDS:
            if cmdsize < 24:
                fail(f"dylib command 0x{cmd:x} too small: {cmdsize}")
            (name_offset,) = struct.unpack_from("<I", data, offset + 8)
            if name_offset < 24 or name_offset >= cmdsize:
                fail(f"dylib name offset out of range: {name_offset}")
            raw_name = data[offset + name_offset : offset + cmdsize]
            nul = raw_name.find(b"\x00")
            if nul == -1:
                fail("unterminated dylib install name")
            dylibs.append(raw_name[:nul].decode("utf-8", errors="replace"))
        elif cmd == LC_CODE_SIGNATURE:
            if cmdsize != 16:
                fail(f"unexpected LC_CODE_SIGNATURE cmdsize={cmdsize}")
            code_sigs.append(struct.unpack_from("<II", data, offset + 8))
        offset += cmdsize

    if offset != end_cmds:
        fail(f"load commands did not consume sizeofcmds ({offset} != {end_cmds})")
    return build_versions, dylibs, code_sigs


def format_darwin_version(packed: int) -> str:
    return f"{(packed >> 16) & 0xFFFF}.{(packed >> 8) & 0xFF}.{packed & 0xFF}"


def verify_macho_bytes(
    data: bytes,
    *,
    expected_version: str | None = None,
    forbidden: list[str] | None = None,
    expected_minos: int = EXPECTED_MINOS,
) -> dict[str, object]:
    if len(data) < 32 or len(data) > MAX_BINARY_BYTES:
        fail(f"invalid Mach-O byte size ({len(data)} bytes)")

    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack_from(
        "<IIIIIIII", data, 0
    )
    if magic != MH_MAGIC_64:
        fail(f"not a 64-bit little-endian Mach-O file (magic=0x{magic:08x})")
    if cputype != CPU_TYPE_ARM64:
        fail(f"expected CPU_TYPE_ARM64 (0x{CPU_TYPE_ARM64:08x}), got 0x{cputype:08x}")
    if (cpusubtype & ~0x80000000) != CPU_SUBTYPE_ARM64_ALL:
        fail(f"expected baseline ARM64 cpusubtype 0, got 0x{cpusubtype:08x}")
    if filetype != MH_EXECUTE:
        fail(f"expected MH_EXECUTE (2), got {filetype}")
    if 32 + sizeofcmds > len(data):
        fail(f"load commands exceed file size ({32 + sizeofcmds} > {len(data)})")

    build_versions, dylibs, code_sigs = scan_load_commands(data, ncmds, sizeofcmds)
    if len(build_versions) != 1:
        fail(f"expected exactly 1 LC_BUILD_VERSION command, found {len(build_versions)}")
    platform, minos, _sdk = build_versions[0]
    if platform != PLATFORM_MACOS:
        fail(f"expected PLATFORM_MACOS (1), got {platform}")
    if minos != expected_minos:
        fail(
            f"LC_BUILD_VERSION minos={format_darwin_version(minos)} "
            f"(expected {format_darwin_version(expected_minos)})"
        )
    if not dylibs:
        fail("expected /usr/lib/libSystem.B.dylib import, found none")
    disallowed = [d for d in dylibs if d != ALLOWED_DYLIB]
    if disallowed:
        fail(f"disallowed dynamic library dependency: {disallowed}")
    if len(code_sigs) != 1:
        fail(f"expected exactly 1 LC_CODE_SIGNATURE command, found {len(code_sigs)}")
    sig_info = verify_code_signature(data, code_sigs[0][0], code_sigs[0][1])

    if expected_version is not None:
        token = expected_version.strip().encode("utf-8")
        if not token or token not in data:
            fail(f"expected version string {expected_version.strip()!r} not found in binary")
    for word in forbidden or []:
        if word.encode("utf-8") in data:
            fail(f"binary exposes forbidden domain vocabulary: {word}")

    return {"minos": format_darwin_version(minos), "dylibs": dylibs, "signature": sig_info}


def read_bounded_bytes(path: Path, limit: int, label: str) -> bytes:
    size = path.stat().st_size
    if size > limit:
        fail(f"{label} exceeds {limit} bytes ({size} bytes)")
    data = path.read_bytes()
    if len(data) > limit:
        fail(f"{label} exceeds {limit} bytes ({len(data)} bytes)")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="Path to Darwin arm64 Mach-O executable")
    parser.add_argument("--version-file", type=Path, help="Path to expected VERSION file")
    parser.add_argument("--forbid", nargs="*", default=[], help="Forbidden domain vocabulary")
    args = parser.parse_args(argv)

    if not args.binary.is_file():
        print(f"binary not found: {args.binary}", file=sys.stderr)
        return 1

    try:
        expected_version = None
        if args.version_file is not None:
            raw_ver = read_bounded_bytes(args.version_file, MAX_VERSION_FILE_BYTES, "version file")
            expected_version = raw_ver.decode("utf-8").strip()
        binary_bytes = read_bounded_bytes(args.binary, MAX_BINARY_BYTES, "Mach-O binary")
        info = verify_macho_bytes(
            binary_bytes, expected_version=expected_version, forbidden=args.forbid
        )
    except VerificationError as exc:
        print(f"Darwin Mach-O verification failed for {args.binary}: {exc}", file=sys.stderr)
        return 1

    sig = info["signature"]
    print(
        f"Darwin Mach-O gate passed for {args.binary} "
        f"(arm64, minos={info['minos']}, adhoc sha256 pages={sig['code_slots']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
