# scripts/patch_anogs_antiban.py
"""Verify and patch clean App Store anogs.framework/anogs to match thamkhao's 40 RET suppressors."""
from __future__ import annotations

import argparse
import hashlib
import io
import shutil
import struct
import zipfile
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
INSN_RET = 0xD65F03C0

CLEAN_ANOGS_SHA256 = "c14d9116acc6940994bba52a680f537e66fb589882088d48e5b9c125bbd66e17"
STRAY_LOBBY_HEARTBEAT_OFFSET = 0x033B80
STRAY_LOBBY_HEARTBEAT_ORIG = 0xA9BA6FFC

# Exact 40 (offset, original_word, patched_word) differences between clean App Store anogs
# and thamkhao.ipa's anogs (0x001000..0x2c0000 __TEXT).
ANOGS_PATCH_SPEC: tuple[tuple[int, int, int], ...] = (
    (0x00FA3C, 0xB9400008, INSN_RET),
    (0x019228, 0xD10743FF, INSN_RET),
    (0x026FE4, 0xD107C3FF, INSN_RET),
    (0x036884, 0xA9BA6FFC, INSN_RET),
    (0x036DB0, 0xB9400008, INSN_RET),
    (0x0378C4, 0x6DB923E9, INSN_RET),
    (0x038A54, 0xD101C3FF, INSN_RET),
    (0x03C6F4, 0xA9BD57F6, INSN_RET),
    (0x03C788, 0xA9BE4FF4, INSN_RET),
    (0x03C7EC, 0xD100C3FF, INSN_RET),
    (0x03C9D8, 0x52800028, INSN_RET),
    (0x03CA0C, 0xD10083FF, INSN_RET),
    (0x03CA44, 0xD100C3FF, INSN_RET),
    (0x047910, 0xA9BE4FF4, INSN_RET),
    (0x0493D8, 0xA9BB6FFC, INSN_RET),
    (0x049D20, 0xD10583FF, INSN_RET),
    (0x05C0B4, 0xA9BC5FF8, INSN_RET),
    (0x06A2F8, 0xA9BD6FFC, INSN_RET),
    (0x06A524, 0xA9BE4FF4, INSN_RET),
    (0x06AAC0, 0xD10343FF, INSN_RET),
    (0x07CA44, 0xA9BE4FF4, INSN_RET),
    (0x082978, 0xD10343FF, INSN_RET),
    (0x089994, 0xD10143FF, INSN_RET),
    (0x08A4D8, 0xD10283FF, INSN_RET),
    (0x091C08, 0xA9BD57F6, INSN_RET),
    (0x0921C4, 0xA9BC6FFC, INSN_RET),
    (0x09B35C, 0xD10783FF, INSN_RET),
    (0x0D2B04, 0xA9BE4FF4, INSN_RET),
    (0x104E14, 0xD105C3FF, INSN_RET),
    (0x105134, 0xA9BE6FFC, INSN_RET),
    (0x10AEA4, 0xD10283FF, INSN_RET),
    (0x12C5CC, 0xA9BE6FFC, INSN_RET),
    (0x12CF10, 0xA9BE6FFC, INSN_RET),
    (0x12DF24, 0xA9BE6FFC, INSN_RET),
    (0x12F77C, 0xA9BE6FFC, INSN_RET),
    (0x13CB18, 0xD102C3FF, INSN_RET),
    (0x14AE78, 0xD10743FF, INSN_RET),
    (0x1B382C, 0xD10383FF, INSN_RET),
    (0x235BC4, 0xA9BC5FF8, INSN_RET),
    (0x239768, 0xA9BD6FFC, INSN_RET),
)


def parse_text_bounds(data: bytes | bytearray) -> tuple[int, int]:
    """Validate 64-bit Mach-O header and return __TEXT (fileoff, filesize)."""
    if len(data) < 32:
        raise ValueError(f"anogs binary too small: {len(data)} bytes")
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<8I", data, 0)
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic: 0x{magic:08x}")
    if 32 + sizeofcmds > len(data):
        raise ValueError("Mach-O load commands extend past EOF")
    pos = 32
    end = 32 + sizeofcmds
    for _ in range(ncmds):
        if pos + 8 > end:
            raise ValueError("Truncated Mach-O load command")
        cmd, cmdsize = struct.unpack_from("<II", data, pos)
        if cmdsize < 8 or pos + cmdsize > end:
            raise ValueError("Invalid Mach-O load command size")
        if cmd == LC_SEGMENT_64 and cmdsize >= 56:
            seg = bytes(data[pos + 8 : pos + 24]).split(b"\x00", 1)[0]
            if seg == b"__TEXT":
                vmaddr, _, fileoff, filesize = struct.unpack_from("<4Q", data, pos + 24)
                if vmaddr != 0 or fileoff != 0 or filesize == 0 or fileoff + filesize > len(data):
                    raise ValueError(f"Unexpected anogs __TEXT layout: vm=0x{vmaddr:x} off=0x{fileoff:x} size=0x{filesize:x}")
                return fileoff, filesize
        pos += cmdsize
    raise ValueError("__TEXT segment not found in anogs")


def inspect_anogs(data: bytes | bytearray) -> tuple[str, int, bool]:
    """
    Inspect anogs binary against the 40-patch spec and guard against stray 0x033b80 patch.
    Returns (state, patched_count, has_stray_033b80) where state is 'clean' | 'patched' | 'partial'.
    """
    text_off, text_size = parse_text_bounds(data)
    text_end = text_off + text_size
    if STRAY_LOBBY_HEARTBEAT_OFFSET + 4 > text_end:
        raise ValueError("anogs __TEXT smaller than expected")

    stray_word = struct.unpack_from("<I", data, STRAY_LOBBY_HEARTBEAT_OFFSET)[0]
    has_stray = stray_word == INSN_RET
    if stray_word not in (STRAY_LOBBY_HEARTBEAT_ORIG, INSN_RET):
        raise RuntimeError(
            f"Unexpected instruction at 0x{STRAY_LOBBY_HEARTBEAT_OFFSET:06x}: 0x{stray_word:08x}"
        )

    patched_count = 0
    for off, orig_word, ret_word in ANOGS_PATCH_SPEC:
        if off < text_off or off + 4 > text_end:
            raise ValueError(f"Patch offset 0x{off:06x} outside anogs __TEXT")
        cur = struct.unpack_from("<I", data, off)[0]
        if cur == ret_word:
            patched_count += 1
        elif cur != orig_word:
            raise RuntimeError(
                f"Mismatch at 0x{off:06x}: found 0x{cur:08x}, expected 0x{orig_word:08x} or 0x{ret_word:08x}"
            )

    if patched_count == len(ANOGS_PATCH_SPEC) and not has_stray:
        state = "patched"
    elif patched_count == 0 and not has_stray:
        state = "clean"
    else:
        state = "partial"
    return state, patched_count, has_stray


def patch_anogs_bytes(data: bytearray, revert_stray: bool = True) -> int:
    """Apply all 40 RET patches to clean/partial anogs bytes (idempotent)."""
    inspect_anogs(data)
    changed = 0
    if revert_stray:
        cur_stray = struct.unpack_from("<I", data, STRAY_LOBBY_HEARTBEAT_OFFSET)[0]
        if cur_stray == INSN_RET:
            struct.pack_into("<I", data, STRAY_LOBBY_HEARTBEAT_OFFSET, STRAY_LOBBY_HEARTBEAT_ORIG)
            changed += 1
    for off, _, ret_word in ANOGS_PATCH_SPEC:
        cur = struct.unpack_from("<I", data, off)[0]
        if cur != ret_word:
            struct.pack_into("<I", data, off, ret_word)
            changed += 1
    return changed


def extract_clean_anogs_from_mirror(mirror_zip: Path) -> bytes:
    """Extract clean App Store anogs.framework/anogs from AoVCheat.zip and validate it."""
    with zipfile.ZipFile(mirror_zip, "r") as zf:
        candidates = [n for n in zf.namelist() if n.endswith("/Frameworks/anogs.framework/anogs")]
        if len(candidates) != 1:
            raise FileNotFoundError(f"Expected 1 anogs binary inside {mirror_zip}, found {candidates}")
        raw = zf.read(candidates[0])
    digest = hashlib.sha256(raw).hexdigest()
    if digest != CLEAN_ANOGS_SHA256:
        raise RuntimeError(
            f"Clean mirror anogs SHA-256 mismatch: {digest} != {CLEAN_ANOGS_SHA256}"
        )
    return raw


def patch_anogs_file(
    bin_path: Path,
    in_place: bool = False,
    out_path: Path | None = None,
    verify_only: bool = False,
    revert_stray: bool = True,
) -> tuple[str, int]:
    """Verify or patch anogs Mach-O binary on disk."""
    raw = bytearray(bin_path.read_bytes())
    state, patched_count, has_stray = inspect_anogs(raw)
    if verify_only:
        return state, 0

    target = bin_path if in_place else (out_path or bin_path.with_suffix(".patched"))
    if not in_place and target != bin_path:
        shutil.copy2(bin_path, target)

    if state == "patched":
        return "already_patched", 0

    changed = patch_anogs_bytes(raw, revert_stray=revert_stray)
    target.write_bytes(raw)
    return "patched", changed


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify or apply thamkhao's 40 RET patches to anogs")
    parser.add_argument("binary", type=Path, help="Path to anogs Mach-O binary (or AoVCheat.zip with --from-mirror)")
    parser.add_argument("--verify-only", action="store_true", help="Only verify anogs patch state")
    parser.add_argument("--in-place", action="store_true", help="Modify input binary in-place")
    parser.add_argument("--out", type=Path, default=None, help="Output binary path")
    parser.add_argument("--from-mirror", action="store_true", help="Extract clean anogs from AoVCheat.zip and patch")
    args = parser.parse_args()

    if args.from_mirror:
        clean_bytes = bytearray(extract_clean_anogs_from_mirror(args.binary))
        changed = patch_anogs_bytes(clean_bytes, revert_stray=True)
        out = args.out or Path("anogs.patched")
        out.write_bytes(clean_bytes)
        print(f"[OK] Extracted clean anogs and applied {changed} patches -> {out}")
        return 0

    state, changed = patch_anogs_file(
        args.binary,
        in_place=args.in_place,
        out_path=args.out,
        verify_only=args.verify_only,
    )
    print(f"[OK] {args.binary}: state={state}, changed={changed}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
