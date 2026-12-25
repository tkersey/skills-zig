#!/usr/bin/env python3
"""Unit tests for verify_darwin_macho.py covering positive and negative space."""
from __future__ import annotations

import hashlib
import struct
import unittest

from verify_darwin_macho import (
    ALLOWED_DYLIB,
    CPU_SUBTYPE_ARM64_ALL,
    CPU_TYPE_ARM64,
    CS_ADHOC,
    CS_HASHTYPE_SHA256,
    CSMAGIC_CODEDIRECTORY,
    CSMAGIC_EMBEDDED_SIGNATURE,
    CSSLOT_CODEDIRECTORY,
    EXPECTED_MINOS,
    LC_BUILD_VERSION,
    LC_CODE_SIGNATURE,
    LC_LOAD_DYLIB,
    MH_EXECUTE,
    MH_MAGIC_64,
    PLATFORM_MACOS,
    VerificationError,
    verify_macho_bytes,
)


def build_synthetic_macho(
    *,
    cputype: int = CPU_TYPE_ARM64,
    cpusubtype: int = CPU_SUBTYPE_ARM64_ALL,
    filetype: int = MH_EXECUTE,
    platform: int = PLATFORM_MACOS,
    minos: int = EXPECTED_MINOS,
    dylib: str = ALLOWED_DYLIB,
    payload: bytes = b"tool-version 1.2.3\x00",
    adhoc: bool = True,
    include_sig: bool = True,
    corrupt_code_byte: bool = False,
) -> bytes:
    build_cmd = struct.pack("<IIIIII", LC_BUILD_VERSION, 24, platform, minos, 0x001B0000, 0)

    raw_name = dylib.encode("utf-8") + b"\x00"
    pad = (8 - ((24 + len(raw_name)) % 8)) % 8
    dylib_size = 24 + len(raw_name) + pad
    dylib_cmd = struct.pack("<IIIIII", LC_LOAD_DYLIB, dylib_size, 24, 2, 0x054F0000, 0x00010000)
    dylib_cmd += raw_name + (b"\x00" * pad)

    code_limit = 4096
    sig_cmd = struct.pack("<IIII", LC_CODE_SIGNATURE, 16, code_limit, 0) if include_sig else b""

    cmds = build_cmd + dylib_cmd + sig_cmd
    ncmds = 2 + (1 if include_sig else 0)
    header = struct.pack(
        "<IIIIIIII",
        MH_MAGIC_64,
        cputype,
        cpusubtype,
        filetype,
        ncmds,
        len(cmds),
        0,
        0,
    )
    prefix = header + cmds + payload
    assert len(prefix) <= code_limit
    code = bytearray(prefix.ljust(code_limit, b"\x00"))

    if not include_sig:
        return bytes(code)

    ident = b"test-cli\x00"
    ident_offset = 44
    hash_offset = ident_offset + len(ident)
    page_hash = hashlib.sha256(bytes(code)).digest()
    cd_length = hash_offset + 32
    cd_header = struct.pack(
        ">9IBBBBI",
        CSMAGIC_CODEDIRECTORY,
        cd_length,
        0x20200,
        CS_ADHOC if adhoc else 0,
        hash_offset,
        ident_offset,
        0,
        1,
        code_limit,
        32,
        CS_HASHTYPE_SHA256,
        0,
        12,  # 1 << 12 = 4096
        0,
    )
    cd_blob = cd_header + ident + page_hash
    super_blob = struct.pack(">IIIII", CSMAGIC_EMBEDDED_SIGNATURE, 20 + len(cd_blob), 1, CSSLOT_CODEDIRECTORY, 20) + cd_blob

    sig_cmd_real = struct.pack("<IIII", LC_CODE_SIGNATURE, 16, code_limit, len(super_blob))
    cmds_real = build_cmd + dylib_cmd + sig_cmd_real
    prefix_real = header + cmds_real + payload
    code_real = bytearray(prefix_real.ljust(code_limit, b"\x00"))
    page_hash_real = hashlib.sha256(bytes(code_real)).digest()
    cd_blob_real = cd_header + ident + page_hash_real
    super_blob_real = (
        struct.pack(
            ">IIIII",
            CSMAGIC_EMBEDDED_SIGNATURE,
            20 + len(cd_blob_real),
            1,
            CSSLOT_CODEDIRECTORY,
            20,
        )
        + cd_blob_real
    )
    if corrupt_code_byte:
        code_real[-1] ^= 0xFF
    return bytes(code_real) + super_blob_real


class VerifyDarwinMachoTests(unittest.TestCase):
    def test_valid_arm64_sequoia_adhoc_binary_passes(self) -> None:
        binary = build_synthetic_macho()
        info = verify_macho_bytes(binary, expected_version="1.2.3", forbidden=["learnings"])
        self.assertEqual(info["minos"], "15.0.0")
        self.assertEqual(info["dylibs"], [ALLOWED_DYLIB])

    def test_corrupted_code_page_fails_sha256_verification(self) -> None:
        binary = build_synthetic_macho(corrupt_code_byte=True)
        with self.assertRaisesRegex(VerificationError, "SHA-256 mismatch"):
            verify_macho_bytes(binary)

    def test_unsigned_binary_fails(self) -> None:
        binary = build_synthetic_macho(include_sig=False)
        with self.assertRaisesRegex(VerificationError, "LC_CODE_SIGNATURE"):
            verify_macho_bytes(binary)

    def test_non_adhoc_signature_fails(self) -> None:
        binary = build_synthetic_macho(adhoc=False)
        with self.assertRaisesRegex(VerificationError, "ad-hoc"):
            verify_macho_bytes(binary)

    def test_wrong_minos_fails(self) -> None:
        binary = build_synthetic_macho(minos=0x000E0000)  # 14.0.0
        with self.assertRaisesRegex(VerificationError, "minos=14.0.0"):
            verify_macho_bytes(binary)

    def test_wrong_architecture_fails(self) -> None:
        binary = build_synthetic_macho(cputype=0x01000007)  # x86_64
        with self.assertRaisesRegex(VerificationError, "CPU_TYPE_ARM64"):
            verify_macho_bytes(binary)

    def test_non_baseline_cpusubtype_fails(self) -> None:
        binary = build_synthetic_macho(cpusubtype=2)
        with self.assertRaisesRegex(VerificationError, "baseline ARM64"):
            verify_macho_bytes(binary)

    def test_host_homebrew_dylib_leak_fails(self) -> None:
        binary = build_synthetic_macho(dylib="/opt/homebrew/lib/libfoo.dylib")
        with self.assertRaisesRegex(VerificationError, "disallowed dynamic library"):
            verify_macho_bytes(binary)

    def test_missing_version_or_forbidden_vocabulary_fails(self) -> None:
        binary = build_synthetic_macho(payload=b"1.2.3 secret-learnings\x00")
        with self.assertRaisesRegex(VerificationError, "version string"):
            verify_macho_bytes(binary, expected_version="9.9.9")
        with self.assertRaisesRegex(VerificationError, "forbidden domain vocabulary"):
            verify_macho_bytes(binary, expected_version="1.2.3", forbidden=["learnings"])


if __name__ == "__main__":
    unittest.main()
