# scripts/patch_ktaov_fullslot.py
import struct
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF

PATCH_SPEC = [
    (0x243C05C, 0x34FFE128, 0xD503201F, "Keep TDAutoEquipment switch state independent of fullslot"),
    (0x243CC38, 0x3900081B, 0xD503201F, "Do not overwrite config->fullslot when toggling TDAutoEquipment"),
    (0x243CC60, 0xA90827E8, 0xA90823E8, "Do not overwrite UserDefaults[fullslot] in toggle sync loop"),
    (0x243E108, 0x39000815, 0xD503201F, "Do not overwrite config->fullslot in defaults sync"),
    (0x243E138, 0xA916A7E8, 0xA916A3E8, "Do not overwrite UserDefaults[fullslot] in defaults sync loop"),
]


def patch_ktaov_bytes(data: bytearray) -> int:
    """Decouple KTAOV's fullslot flag from TDAutoEquipment main switch (idempotent)."""
    if len(data) < 4:
        raise ValueError(f"Unexpected KTAOV binary size: {len(data)}")
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != MH_MAGIC_64:
        raise ValueError(
            f"Unsupported Mach-O magic: 0x{magic:08x} (expected MH_MAGIC_64 0x{MH_MAGIC_64:08x})"
        )
    if len(data) < 0x2440000:
        raise ValueError(f"Unexpected KTAOV binary size: {len(data)}")
    applied = 0
    for off, orig_insn, new_insn, desc in PATCH_SPEC:
        cur = struct.unpack_from("<I", data, off)[0]
        if cur == new_insn:
            continue
        if cur != orig_insn:
            raise RuntimeError(
                f"Mismatch at 0x{off:x} ({desc}): found 0x{cur:08x}, expected 0x{orig_insn:08x}"
            )
        struct.pack_into("<I", data, off, new_insn)
        applied += 1
    return applied


def patch_ktaov_file(bin_path: Path) -> int:
    raw = bytearray(bin_path.read_bytes())
    applied = patch_ktaov_bytes(raw)
    if applied > 0:
        bin_path.write_bytes(raw)
    return applied


if __name__ == "__main__":
    import argparse

    p = argparse.ArgumentParser(description="Decouple KTAOV fullslot flag from TDAutoEquipment toggle")
    p.add_argument("binary", type=Path)
    args = p.parse_args()
    n = patch_ktaov_file(args.binary)
    print(f"Applied {n} patches to {args.binary}")
