# scripts/patch_unity_antiban.py
"""Verify and patch UnityFramework antiban vectors (specifically [17] ReportEventPlayerInfo)."""
from __future__ import annotations

import argparse
import shutil
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19

REPORT_EVENT_RVA = 0x05B78370
REPORT_EVENT_ORIG = 0xD10383FF  # sub sp, sp, #0xe0
REPORT_EVENT_PATCH = 0xD65F03C0  # ret

INSN_RET = 0xD65F03C0
INSN_MOV_X0_0 = 0xD2800000
INSN_MOV_W0_0 = 0x52800000


@dataclass(frozen=True)
class VectorSpec:
    index: int
    name: str
    rva: int
    expected_kind: str  # "suppressed_ret" | "suppressed_mov0_ret" | "suppressed_movw0_ret" | "hooked_adrp_add_br" | "hooked_b" | "intact_exact" | "target_patch"
    min_bytes: int
    exact_words: tuple[int, ...] = ()


ANTIBAN_VECTORS: tuple[VectorSpec, ...] = (
    VectorSpec(9, "CChatNetUT::On_Chat_Complaint_NTF", 0x00F1997C, "intact_exact", 4, (0xA9BE4FF4,)),
    VectorSpec(10, "CmdPkg::get_PrmPlayerCheat", 0x0041F6B4, "intact_exact", 8, (0xF9407000, INSN_RET)),
    VectorSpec(11, "CSDT_CHEATCMD_DETAIL::get_stCheatPushMsgToFirebase", 0x008D3138, "suppressed_mov0_ret", 8, (INSN_MOV_X0_0, INSN_RET)),
    VectorSpec(12, "LFrameSyncBattleLogic::SampleAndSendFrameSyncData", 0x04BF931C, "hooked_adrp_add_br", 12),
    VectorSpec(13, "LFramework::get_SynchrReport", 0x04E05A3C, "intact_exact", 8, (0xF9403800, INSN_RET)),
    VectorSpec(14, "EchoPing::ReportSvrStateToSvr", 0x05CC2888, "hooked_b", 4),
    VectorSpec(15, "LobbyMsgHandler::onTriggerSecurityDataReport", 0x0677E2A4, "suppressed_ret", 4, (INSN_RET,)),
    VectorSpec(16, "LobbyMsgHandler::onGameLoginAntidataEvent", 0x0677E424, "suppressed_ret", 4, (INSN_RET,)),
    VectorSpec(17, "ApolloEventReport::ReportEventPlayerInfo", REPORT_EVENT_RVA, "target_patch", 4, (REPORT_EVENT_ORIG,)),
    VectorSpec(18, "LFrameSynchr::UpdateFrameLater", 0x04D9A59C, "hooked_adrp_add_br", 12),
    VectorSpec(19, "LFrameSyncBattleLogic::SendSyncData", 0x04BF95B8, "suppressed_ret", 4, (INSN_RET,)),
    VectorSpec(20, "DualChannelHelper::CheckDeviceInBlackList", 0x05B7DDD8, "suppressed_movw0_ret", 8, (INSN_MOV_W0_0, INSN_RET)),
)


def parse_text_segment(data: bytes | bytearray) -> tuple[int, int, int, int]:
    """Validate 64-bit Mach-O header and return __TEXT (vmaddr, vmsize, fileoff, filesize)."""
    if len(data) < 32:
        raise ValueError(f"Binary too small for Mach-O header: {len(data)} bytes")

    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<8I", data, 0)
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic: 0x{magic:08x} (expected 0x{MH_MAGIC_64:08x})")
    if 32 + sizeofcmds > len(data):
        raise ValueError("Mach-O load commands extend past end of file")

    pos = 32
    end = 32 + sizeofcmds
    for _ in range(ncmds):
        if pos + 8 > end:
            raise ValueError("Truncated Mach-O load command")
        cmd, cmdsize = struct.unpack_from("<II", data, pos)
        if cmdsize < 8 or pos + cmdsize > end:
            raise ValueError("Invalid Mach-O load command size")
        if cmd == LC_SEGMENT_64 and cmdsize >= 56:
            segname = bytes(data[pos + 8 : pos + 24]).split(b"\x00", 1)[0]
            if segname == b"__TEXT":
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<4Q", data, pos + 24)
                if vmaddr != 0 or fileoff != 0:
                    raise ValueError(
                        f"Unexpected __TEXT layout: vmaddr=0x{vmaddr:x}, fileoff=0x{fileoff:x} (expected 0)"
                    )
                if filesize == 0 or fileoff + filesize > len(data):
                    raise ValueError(
                        f"__TEXT segment out of file bounds: fileoff=0x{fileoff:x}, filesize=0x{filesize:x}, len=0x{len(data):x}"
                    )
                return vmaddr, vmsize, fileoff, filesize
        pos += cmdsize

    raise ValueError("__TEXT LC_SEGMENT_64 not found")


def _is_adrp_x17(op: int) -> bool:
    return (op & 0x9F00001F) == 0x90000011


def _is_add_x17_imm12(op: int) -> bool:
    return (op & 0xFF8003FF) == 0x91000231


def _is_br_x17(op: int) -> bool:
    return op == 0xD61F0220


def _is_b_imm26(op: int) -> bool:
    return (op & 0xFC000000) == 0x14000000


def _decode_adrp_add_target(rva: int, op0: int, op1: int) -> int:
    immlo = (op0 >> 29) & 0x3
    immhi = (op0 >> 5) & 0x7FFFF
    imm21 = (immhi << 2) | immlo
    if imm21 & (1 << 20):
        imm21 -= 1 << 21
    page = (rva & ~0xFFF) + (imm21 << 12)
    imm12 = (op1 >> 10) & 0xFFF
    shift = 12 if ((op1 >> 22) & 0x3) == 1 else 0
    return page + (imm12 << shift)


def _decode_b_target(rva: int, op0: int) -> int:
    imm26 = op0 & 0x03FFFFFF
    if imm26 & (1 << 25):
        imm26 -= 1 << 26
    return rva + (imm26 << 2)


def inspect_antiban_vectors(data: bytes | bytearray) -> tuple[str, list[str]]:
    """
    Validate Mach-O __TEXT bounds and all 12 antiban vectors.
    Returns (target_state, summary_lines) where target_state is 'unpatched' or 'patched'.
    Raises RuntimeError/ValueError on any bounds error, unknown bytes, or regression.
    """
    _, _, text_fileoff, text_filesize = parse_text_segment(data)
    text_end = text_fileoff + text_filesize

    target_state = ""
    lines: list[str] = []

    for vec in ANTIBAN_VECTORS:
        if vec.rva < text_fileoff or vec.rva + vec.min_bytes > text_end or vec.rva + vec.min_bytes > len(data):
            raise ValueError(f"[{vec.index}] {vec.name} RVA 0x{vec.rva:08x} outside __TEXT bounds")

        words = struct.unpack_from(f"<{vec.min_bytes // 4}I", data, vec.rva)
        if vec.expected_kind == "target_patch":
            op0 = words[0]
            if op0 == REPORT_EVENT_PATCH:
                target_state = "patched"
                lines.append(f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: PATCHED (0x{op0:08x} RET)")
            elif op0 == REPORT_EVENT_ORIG:
                target_state = "unpatched"
                lines.append(f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: UNPATCHED (0x{op0:08x})")
            else:
                raise RuntimeError(
                    f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: unexpected opcode 0x{op0:08x} "
                    f"(expected 0x{REPORT_EVENT_ORIG:08x} or 0x{REPORT_EVENT_PATCH:08x})"
                )
        elif vec.expected_kind in ("suppressed_ret", "suppressed_mov0_ret", "suppressed_movw0_ret", "intact_exact"):
            if words != vec.exact_words:
                found_hex = " ".join(f"0x{w:08x}" for w in words)
                exp_hex = " ".join(f"0x{w:08x}" for w in vec.exact_words)
                raise RuntimeError(
                    f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: mismatch (found {found_hex}, expected {exp_hex})"
                )
            tag = "INTACT" if vec.expected_kind == "intact_exact" else "SUPPRESSED"
            lines.append(f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: {tag}")
        elif vec.expected_kind == "hooked_adrp_add_br":
            op0, op1, op2 = words
            if not (_is_adrp_x17(op0) and _is_add_x17_imm12(op1) and _is_br_x17(op2)):
                raise RuntimeError(
                    f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: invalid ADRP+ADD+BR X17 trampoline "
                    f"(0x{op0:08x} 0x{op1:08x} 0x{op2:08x})"
                )
            dst = _decode_adrp_add_target(vec.rva, op0, op1)
            lines.append(f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: HOOKED -> 0x{dst:08x}")
        elif vec.expected_kind == "hooked_b":
            op0 = words[0]
            if not _is_b_imm26(op0):
                raise RuntimeError(
                    f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: invalid B immediate trampoline (0x{op0:08x})"
                )
            dst = _decode_b_target(vec.rva, op0)
            lines.append(f"[{vec.index}] {vec.name} @ 0x{vec.rva:08x}: HOOKED -> 0x{dst:08x}")

    return target_state, lines


def patch_unity_bytes(data: bytearray, dry_run: bool = False) -> tuple[bool, list[str]]:
    """
    Verify all 12 vectors and patch [17] ReportEventPlayerInfo (0x05B78370 -> RET).
    Returns (changed, summary_lines). Idempotent if already patched.
    """
    target_state, lines = inspect_antiban_vectors(data)
    if target_state == "patched":
        return False, lines
    if not dry_run:
        struct.pack_into("<I", data, REPORT_EVENT_RVA, REPORT_EVENT_PATCH)
    return True, lines


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify UnityFramework antiban vectors and patch ReportEventPlayerInfo (0x05B78370 -> RET)."
    )
    parser.add_argument("binary", type=Path, help="Path to UnityFramework Mach-O binary")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--verify", action="store_true", help="Verify [17] is patched and all 11 other vectors match")
    mode.add_argument("--dry-run", action="store_true", help="Validate binary and report patch status without writing")
    mode.add_argument("--in-place", action="store_true", help="Patch binary in-place (idempotent)")
    mode.add_argument("--out", type=Path, help="Write patched binary to destination path")
    args = parser.parse_args(argv)

    if not args.binary.exists():
        print(f"ERROR: binary not found: {args.binary}", file=sys.stderr)
        return 1

    raw = bytearray(args.binary.read_bytes())

    try:
        if args.verify or (not args.dry_run and not args.in_place and args.out is None):
            target_state, lines = inspect_antiban_vectors(raw)
            for line in lines:
                print(line)
            if target_state != "patched":
                print("VERIFY FAILED: [17] ReportEventPlayerInfo is still unpatched.", file=sys.stderr)
                return 1
            print("VERIFY PASSED: all 12 antiban vectors verified.")
            return 0

        if args.dry_run:
            would_change, lines = patch_unity_bytes(raw, dry_run=True)
            for line in lines:
                print(line)
            if would_change:
                print(f"DRY-RUN: would patch 0x{REPORT_EVENT_RVA:08x} (0x{REPORT_EVENT_ORIG:08x} -> 0x{REPORT_EVENT_PATCH:08x}).")
            else:
                print(f"DRY-RUN: already patched at 0x{REPORT_EVENT_RVA:08x}.")
            return 0

        changed, lines = patch_unity_bytes(raw, dry_run=False)
        for line in lines:
            print(line)

        if args.in_place:
            if changed:
                args.binary.write_bytes(raw)
                print(f"Patched 0x{REPORT_EVENT_RVA:08x} in-place -> 0x{REPORT_EVENT_PATCH:08x}.")
            else:
                print(f"Already patched at 0x{REPORT_EVENT_RVA:08x} (0 changes written).")
            return 0

        assert args.out is not None
        args.out.parent.mkdir(parents=True, exist_ok=True)
        if changed:
            args.out.write_bytes(raw)
            print(f"Wrote patched binary to {args.out}.")
        else:
            if args.out.resolve() != args.binary.resolve():
                shutil.copy2(args.binary, args.out)
            print(f"Already patched at 0x{REPORT_EVENT_RVA:08x}; copied to {args.out}.")
        return 0
    except (ValueError, RuntimeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
