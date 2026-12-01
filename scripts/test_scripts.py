# scripts/test_scripts.py
from __future__ import annotations

import plistlib
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

import pytest

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import inject_ipa  # noqa: E402
import patch_anogs_antiban  # noqa: E402
import patch_ktaov_fullslot  # noqa: E402
import patch_unity_antiban  # noqa: E402


def _make_macho64_with_rpaths(
    text_filesize: int = 4096,
    rpaths: list[str] | None = None,
) -> bytearray:
    """Create a synthetic 64-bit Mach-O binary with __TEXT (vmaddr=0, fileoff=0) and optional LC_RPATHs."""
    rpaths = rpaths or []
    rpath_cmds = bytearray()
    for rp in rpaths:
        raw = rp.encode("utf-8") + b"\x00"
        cmdsize = (12 + len(raw) + 7) & ~7
        rpath_cmds += struct.pack("<III", inject_ipa.LC_RPATH, cmdsize, 12)
        rpath_cmds += raw + b"\x00" * (cmdsize - 12 - len(raw))

    seg_cmdsize = 72 + 80
    ncmds = 1 + len(rpaths)
    sizeofcmds = seg_cmdsize + len(rpath_cmds)
    first_sect_off = max(2048, (32 + sizeofcmds + 512 + 0xFFF) & ~0xFFF)
    total_size = max(text_filesize, first_sect_off + 256)
    buf = bytearray(total_size)

    struct.pack_into("<8I", buf, 0, inject_ipa.MH_MAGIC_64, 0x0100000C, 0, 0x6, ncmds, sizeofcmds, 0, 0)
    struct.pack_into("<II", buf, 32, inject_ipa.LC_SEGMENT_64, seg_cmdsize)
    buf[40:46] = b"__TEXT"
    struct.pack_into("<QQQQIIII", buf, 56, 0, total_size, 0, total_size, 5, 5, 1, 0)

    buf[104:110] = b"__text"
    buf[120:126] = b"__TEXT"
    struct.pack_into("<QQIIII", buf, 136, first_sect_off, total_size - first_sect_off, first_sect_off, 2, 0, 0)

    buf[32 + seg_cmdsize : 32 + seg_cmdsize + len(rpath_cmds)] = rpath_cmds
    return buf


def _make_synthetic_unity_macho() -> bytearray:
    buf = _make_macho64_with_rpaths(text_filesize=0x06800000)
    # [9] CChatNetUT::On_Chat_Complaint_NTF (intact)
    struct.pack_into("<I", buf, 0x00F1997C, 0xA9BE4FF4)
    # [10] CmdPkg::get_PrmPlayerCheat (intact getter)
    struct.pack_into("<II", buf, 0x0041F6B4, 0xF9407000, 0xD65F03C0)
    # [11] CSDT_CHEATCMD_DETAIL::get_stCheatPushMsgToFirebase (suppressed)
    struct.pack_into("<II", buf, 0x008D3138, 0xD2800000, 0xD65F03C0)
    # [12] LFrameSyncBattleLogic::SampleAndSendFrameSyncData (ADRP X17; ADD X17, X17, #0xb4; BR X17)
    struct.pack_into("<III", buf, 0x04BF931C, 0x90047451, 0x9102D231, 0xD61F0220)
    # [13] LFramework::get_SynchrReport (intact getter)
    struct.pack_into("<II", buf, 0x04E05A3C, 0xF9403800, 0xD65F03C0)
    # [14] EchoPing::ReportSvrStateToSvr (B imm26 trampoline)
    struct.pack_into("<I", buf, 0x05CC2888, 0x15F6FA73)
    # [15] LobbyMsgHandler::onTriggerSecurityDataReport (RET)
    struct.pack_into("<I", buf, 0x0677E2A4, 0xD65F03C0)
    # [16] LobbyMsgHandler::onGameLoginAntidataEvent (RET)
    struct.pack_into("<I", buf, 0x0677E424, 0xD65F03C0)
    # [17] ApolloEventReport::ReportEventPlayerInfo (unpatched prologue)
    struct.pack_into("<I", buf, 0x05B78370, 0xD10383FF)
    # [18] LFrameSynchr::UpdateFrameLater (ADRP X17; ADD X17, X17, #0x310; BR X17)
    struct.pack_into("<III", buf, 0x04D9A59C, 0xF0046731, 0x910C4231, 0xD61F0220)
    # [19] LFrameSyncBattleLogic::SendSyncData (RET)
    struct.pack_into("<I", buf, 0x04BF95B8, 0xD65F03C0)
    # [20] DualChannelHelper::CheckDeviceInBlackList (MOV W0, #0; RET)
    struct.pack_into("<II", buf, 0x05B7DDD8, 0x52800000, 0xD65F03C0)
    return buf


def test_configure_framework_plist_normalizes_bundle_id(tmp_path: Path):
    fw_dir = tmp_path / "KeyAuthSDK.framework"
    fw_dir.mkdir()
    (fw_dir / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "ios-sdk.KeyAuthSDK",
                "CFBundleShortVersionString": "1.0",
            }
        )
    )

    inject_ipa.configure_framework_plist(
        fw_dir,
        server_url="https://auth.example.com/",
        public_key="PUBKEY_B64",
        title="KT AOV",
        subtitle="Enter key",
        get_key_url="https://get.example.com/",
    )

    plist_data = plistlib.loads((fw_dir / "Info.plist").read_bytes())
    assert plist_data["CFBundleIdentifier"] == "com.ktaov.KeyAuthSDK"
    assert plist_data["CFBundleExecutable"] == "KeyAuthSDK"
    assert plist_data["CFBundleName"] == "KeyAuthSDK"
    assert plist_data["CFBundlePackageType"] == "FMWK"
    assert plist_data["KeyAuthServerURL"] == "https://auth.example.com"
    assert plist_data["KeyAuthGetKeyURL"] == "https://get.example.com"


def test_build_ipa_rpath_fallback_uses_cfbundle_executable(tmp_path: Path):
    # .app directory name ("RenamedApp.app") differs from CFBundleExecutable ("kgvn")
    stage_in = tmp_path / "stage_in"
    app_root = stage_in / "Payload" / "RenamedApp.app"
    unity_dir = app_root / "Frameworks" / "UnityFramework.framework"
    unity_dir.mkdir(parents=True)

    app_root.joinpath("Info.plist").write_bytes(
        plistlib.dumps({"CFBundleExecutable": "kgvn", "CFBundleIdentifier": "com.test.aov"})
    )
    main_bin = app_root / "kgvn"
    main_bin.write_bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))
    main_bin.chmod(0o755)

    unity_bin = unity_dir / "UnityFramework"
    unity_bin.write_bytes(_make_macho64_with_rpaths(rpaths=[]))
    unity_bin.chmod(0o755)

    ipa_in = tmp_path / "in.ipa"
    inject_ipa._write_zip_preserving_attrs(stage_in, ipa_in)

    fw_in = tmp_path / "KeyAuthSDK.framework"
    fw_in.mkdir()
    (fw_in / "KeyAuthSDK").write_bytes(_make_macho64_with_rpaths())
    (fw_in / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "ios-sdk.KeyAuthSDK"}))

    ipa_out = tmp_path / "out.ipa"
    inject_ipa.build_ipa(
        ipa_path=ipa_in,
        framework_path=fw_in,
        server_url="https://auth.example.com/",
        public_key="PUBKEY",
        out_path=ipa_out,
        target_mode="unity",
        sign=False,
    )

    with zipfile.ZipFile(ipa_out, "r") as zf:
        patched_unity = zf.read("Payload/RenamedApp.app/Frameworks/UnityFramework.framework/UnityFramework")
        assert b"@rpath/KeyAuthSDK.framework/KeyAuthSDK" in patched_unity
        assert b"@executable_path/Frameworks/KeyAuthSDK.framework/KeyAuthSDK" not in patched_unity
        fw_info = plistlib.loads(zf.read("Payload/RenamedApp.app/Frameworks/KeyAuthSDK.framework/Info.plist"))
        assert fw_info["CFBundleIdentifier"] == "com.ktaov.KeyAuthSDK"


def test_auto_target_prefers_ktaov_leaving_unity_untouched(tmp_path: Path):
    stage_in = tmp_path / "stage_in"
    app_root = stage_in / "Payload" / "kgvn.app"
    unity_dir = app_root / "Frameworks" / "UnityFramework.framework"
    ktaov_dir = app_root / "Frameworks" / "KTAOV.framework"
    unity_dir.mkdir(parents=True)
    ktaov_dir.mkdir(parents=True)

    app_root.joinpath("Info.plist").write_bytes(
        plistlib.dumps({"CFBundleExecutable": "kgvn", "CFBundleIdentifier": "com.ktaov.aovx"})
    )
    main_bin = app_root / "kgvn"
    main_bin.write_bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))
    main_bin.chmod(0o755)

    unity_raw = bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))
    unity_bin = unity_dir / "UnityFramework"
    unity_bin.write_bytes(unity_raw)
    unity_bin.chmod(0o755)

    ktaov_bin = ktaov_dir / "KTAOV"
    ktaov_bin.write_bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))
    ktaov_bin.chmod(0o755)

    ipa_in = tmp_path / "in_ktaov.ipa"
    inject_ipa._write_zip_preserving_attrs(stage_in, ipa_in)

    fw_in = tmp_path / "KeyAuthSDK.framework"
    fw_in.mkdir()
    (fw_in / "KeyAuthSDK").write_bytes(_make_macho64_with_rpaths())
    (fw_in / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.ktaov.KeyAuthSDK"}))

    ipa_out = tmp_path / "out_ktaov.ipa"
    inject_ipa.build_ipa(
        ipa_path=ipa_in,
        framework_path=fw_in,
        server_url="https://auth.example.com/",
        public_key="PUBKEY",
        out_path=ipa_out,
        target_mode="auto",
        sign=False,
    )

    with zipfile.ZipFile(ipa_out, "r") as zf:
        out_unity = zf.read("Payload/kgvn.app/Frameworks/UnityFramework.framework/UnityFramework")
        out_ktaov = zf.read("Payload/kgvn.app/Frameworks/KTAOV.framework/KTAOV")
        assert out_unity == unity_raw
        assert b"@rpath/KeyAuthSDK.framework/KeyAuthSDK" in out_ktaov


def test_build_ipa_rebrands_and_embeds_anogs_and_mirror(tmp_path: Path):
    stage_in = tmp_path / "stage_in"
    app_root = stage_in / "Payload" / "kgvn.app"
    (app_root / "Frameworks" / "KTAOV.framework").mkdir(parents=True)
    (app_root / "Frameworks" / "anogs.framework").mkdir(parents=True)
    (app_root / "Frameworks" / "Runtime9r53i.framework").mkdir(parents=True)

    app_root.joinpath("Info.plist").write_bytes(
        plistlib.dumps({
            "CFBundleExecutable": "kgvn",
            "CFBundleIdentifier": "com.ktaov.aovx",
            "CFBundleDisplayName": "Aov",
            "CFBundleShortVersionString": "5.4",
        })
    )
    (app_root / "Frameworks" / "Runtime9r53i.framework" / "Info.plist").write_bytes(
        plistlib.dumps({"CFBundleIdentifier": "com.ktaov.aovx.embedded.runtime9r53i"})
    )
    main_bin = app_root / "kgvn"
    main_bin.write_bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))
    main_bin.chmod(0o755)
    (app_root / "Frameworks" / "KTAOV.framework" / "KTAOV").write_bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))
    (app_root / "Frameworks" / "anogs.framework" / "anogs").write_bytes(b"OLD_ANOGS")

    ipa_in = tmp_path / "in.ipa"
    inject_ipa._write_zip_preserving_attrs(stage_in, ipa_in)

    fw_in = tmp_path / "KeyAuthSDK.framework"
    fw_in.mkdir()
    (fw_in / "KeyAuthSDK").write_bytes(_make_macho64_with_rpaths())
    (fw_in / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "ios-sdk.KeyAuthSDK"}))

    patched_anogs = tmp_path / "anogs_patched"
    patched_anogs.write_bytes(b"PATCHED_ANOGS_40RET")
    mirror_zip = tmp_path / "AoVCheat.zip"
    mirror_zip.write_bytes(b"PK_CLEAN_MIRROR_STUB")

    ipa_out = tmp_path / "out_thamkhao_style.ipa"
    inject_ipa.build_ipa(
        ipa_path=ipa_in,
        framework_path=fw_in,
        server_url="https://auth.example.com/",
        public_key="PUBKEY",
        out_path=ipa_out,
        target_mode="ktaov",
        bundle_id="com.garena.game.kgvn1",
        display_name="Liên Quân Mobile",
        short_version="1.64.11789525",
        anogs_bin_path=patched_anogs,
        clean_mirror_zip=mirror_zip,
        sign=False,
    )

    with zipfile.ZipFile(ipa_out, "r") as zf:
        app_plist = plistlib.loads(zf.read("Payload/kgvn.app/Info.plist"))
        assert app_plist["CFBundleIdentifier"] == "com.garena.game.kgvn1"
        assert app_plist["CFBundleDisplayName"] == "Liên Quân Mobile"
        assert app_plist["CFBundleName"] == "Liên Quân Mobile"
        assert app_plist["CFBundleShortVersionString"] == "1.64.11789525"
        rt_plist = plistlib.loads(zf.read("Payload/kgvn.app/Frameworks/Runtime9r53i.framework/Info.plist"))
        assert rt_plist["CFBundleIdentifier"] == "com.garena.game.kgvn1.embedded.runtime9r53i"
        assert zf.read("Payload/kgvn.app/Frameworks/anogs.framework/anogs") == b"PATCHED_ANOGS_40RET"
        assert zf.read("Payload/kgvn.app/AoVCheat.zip") == b"PK_CLEAN_MIRROR_STUB"


def test_patch_ktaov_fullslot_magic_check_and_idempotency(tmp_path: Path):
    # FAT / invalid magic must fail cleanly
    fat_buf = bytearray(0x2440000)
    struct.pack_into("<I", fat_buf, 0, 0xCAFEBABE)
    with pytest.raises(ValueError, match="Unsupported Mach-O magic"):
        patch_ktaov_fullslot.patch_ktaov_bytes(fat_buf)

    small_macho = bytearray(4096)
    struct.pack_into("<I", small_macho, 0, 0xFEEDFACF)
    with pytest.raises(ValueError, match="Unexpected KTAOV binary size"):
        patch_ktaov_fullslot.patch_ktaov_bytes(small_macho)

    valid = bytearray(0x2440000)
    struct.pack_into("<I", valid, 0, 0xFEEDFACF)
    for off, orig_insn, _, _ in patch_ktaov_fullslot.PATCH_SPEC:
        struct.pack_into("<I", valid, off, orig_insn)

    bin_path = tmp_path / "KTAOV"
    bin_path.write_bytes(valid)
    assert patch_ktaov_fullslot.patch_ktaov_file(bin_path) == 5
    # Idempotent second run
    assert patch_ktaov_fullslot.patch_ktaov_file(bin_path) == 0


def test_patch_unity_antiban_patch_verify_and_idempotency(tmp_path: Path):
    unity_bin = tmp_path / "UnityFramework"
    unity_bin.write_bytes(_make_synthetic_unity_macho())

    # Unpatched -> --verify must fail, --dry-run must succeed without modifying
    assert patch_unity_antiban.main(["--verify", str(unity_bin)]) == 1
    assert patch_unity_antiban.main(["--dry-run", str(unity_bin)]) == 0
    assert struct.unpack_from("<I", unity_bin.read_bytes(), patch_unity_antiban.REPORT_EVENT_RVA)[0] == 0xD10383FF

    # Patch in-place -> --verify passes -> second --in-place is idempotent
    assert patch_unity_antiban.main(["--in-place", str(unity_bin)]) == 0
    assert struct.unpack_from("<I", unity_bin.read_bytes(), patch_unity_antiban.REPORT_EVENT_RVA)[0] == 0xD65F03C0
    assert patch_unity_antiban.main(["--verify", str(unity_bin)]) == 0
    assert patch_unity_antiban.main(["--in-place", str(unity_bin)]) == 0

    # --out copies/writes patched binary cleanly
    out_bin = tmp_path / "UnityFramework.patched"
    assert patch_unity_antiban.main(["--out", str(out_bin), str(unity_bin)]) == 0
    assert patch_unity_antiban.main(["--verify", str(out_bin)]) == 0

    # Unknown opcode at [17] or broken ADD X17 at [12] must abort non-zero
    bad_target = bytearray(unity_bin.read_bytes())
    struct.pack_into("<I", bad_target, patch_unity_antiban.REPORT_EVENT_RVA, 0xDEADBEEF)
    bad_path = tmp_path / "UnityFramework.bad17"
    bad_path.write_bytes(bad_target)
    assert patch_unity_antiban.main(["--in-place", str(bad_path)]) == 1
    assert struct.unpack_from("<I", bad_path.read_bytes(), patch_unity_antiban.REPORT_EVENT_RVA)[0] == 0xDEADBEEF

    bad_trampoline = bytearray(unity_bin.read_bytes())
    struct.pack_into("<I", bad_trampoline, 0x04BF931C + 4, 0xD503201F)  # NOP instead of ADD X17
    bad_tramp_path = tmp_path / "UnityFramework.bad12"
    bad_tramp_path.write_bytes(bad_trampoline)
    assert patch_unity_antiban.main(["--verify", str(bad_tramp_path)]) == 1


def test_inject_ipa_help_under_python_runtimes():
    inject_script = SCRIPTS_DIR / "inject_ipa.py"
    runtimes = [sys.executable]
    sys_py3 = "/usr/bin/python3"
    if Path(sys_py3).exists() and sys_py3 != sys.executable:
        runtimes.append(sys_py3)

    for py in runtimes:
        res = subprocess.run(
            [py, str(inject_script), "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res.returncode == 0, f"{py} failed: {res.stderr}"
        assert "--ipa" in res.stdout


def _make_synthetic_anogs(size: int = 0x240000) -> bytearray:
    buf = bytearray(size)
    struct.pack_into("<8I", buf, 0, patch_anogs_antiban.MH_MAGIC_64, 0x0100000C, 0, 0x6, 1, 72, 0, 0)
    struct.pack_into("<II", buf, 32, patch_anogs_antiban.LC_SEGMENT_64, 72)
    buf[40:46] = b"__TEXT"
    struct.pack_into("<4Q", buf, 56, 0, size, 0, size)
    struct.pack_into("<I", buf, patch_anogs_antiban.STRAY_LOBBY_HEARTBEAT_OFFSET, patch_anogs_antiban.STRAY_LOBBY_HEARTBEAT_ORIG)
    for off, orig_word, _ in patch_anogs_antiban.ANOGS_PATCH_SPEC:
        struct.pack_into("<I", buf, off, orig_word)
    return buf


def test_patch_anogs_antiban_spec_and_stray_revert(tmp_path: Path):
    anogs_raw = _make_synthetic_anogs()
    assert patch_anogs_antiban.inspect_anogs(anogs_raw) == ("clean", 0, False)

    # Simulate stray 0x033b80 patch alongside clean or partial binary
    struct.pack_into("<I", anogs_raw, patch_anogs_antiban.STRAY_LOBBY_HEARTBEAT_OFFSET, patch_anogs_antiban.INSN_RET)
    assert patch_anogs_antiban.inspect_anogs(anogs_raw) == ("partial", 0, True)

    anogs_file = tmp_path / "anogs"
    anogs_file.write_bytes(anogs_raw)
    state, changed = patch_anogs_antiban.patch_anogs_file(anogs_file, in_place=True, revert_stray=True)
    assert state == "patched"
    assert changed == 41  # 40 RET patches + 1 stray revert at 0x033b80

    final_bytes = anogs_file.read_bytes()
    assert patch_anogs_antiban.inspect_anogs(final_bytes) == ("patched", 40, False)
    assert struct.unpack_from("<I", final_bytes, patch_anogs_antiban.STRAY_LOBBY_HEARTBEAT_OFFSET)[0] == patch_anogs_antiban.STRAY_LOBBY_HEARTBEAT_ORIG

    # Idempotent re-run
    state2, changed2 = patch_anogs_antiban.patch_anogs_file(anogs_file, in_place=True, revert_stray=True)
    assert state2 == "already_patched"
    assert changed2 == 0


def test_build_ipa_with_patch_anogs_and_ktaov_fullslot(tmp_path: Path, monkeypatch):
    stage_in = tmp_path / "stage_in"
    app_root = stage_in / "Payload" / "kgvn.app"
    (app_root / "Frameworks" / "KTAOV.framework").mkdir(parents=True)
    (app_root / "Frameworks" / "anogs.framework").mkdir(parents=True)
    app_root.joinpath("Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "kgvn", "CFBundleIdentifier": "com.ktaov.aovx"}))
    (app_root / "kgvn").write_bytes(_make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"]))

    ktaov_buf = bytearray(0x2440000)
    ktaov_macho = _make_macho64_with_rpaths(rpaths=["@executable_path/Frameworks"])
    ktaov_buf[: len(ktaov_macho)] = ktaov_macho
    for off, orig_insn, _, _ in patch_ktaov_fullslot.PATCH_SPEC:
        struct.pack_into("<I", ktaov_buf, off, orig_insn)
    (app_root / "Frameworks" / "KTAOV.framework" / "KTAOV").write_bytes(ktaov_buf)

    clean_anogs = bytes(_make_synthetic_anogs())
    (app_root / "Frameworks" / "anogs.framework" / "anogs").write_bytes(b"OLD_BAD_ANOGS")

    mirror_zip = tmp_path / "AoVCheat.zip"
    with zipfile.ZipFile(mirror_zip, "w") as mz:
        mz.writestr("kgvn.app/Frameworks/anogs.framework/anogs", clean_anogs)

    import hashlib
    expected_sha = hashlib.sha256(clean_anogs).hexdigest()
    monkeypatch.setattr(patch_anogs_antiban, "CLEAN_ANOGS_SHA256", expected_sha)

    ipa_in = tmp_path / "in.ipa"
    inject_ipa._write_zip_preserving_attrs(stage_in, ipa_in)

    fw_in = tmp_path / "KeyAuthSDK.framework"
    fw_in.mkdir()
    (fw_in / "KeyAuthSDK").write_bytes(_make_macho64_with_rpaths())
    (fw_in / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.ktaov.KeyAuthSDK"}))

    ipa_out = tmp_path / "out.ipa"
    inject_ipa.build_ipa(
        ipa_path=ipa_in,
        framework_path=fw_in,
        server_url="https://auth.example.com/",
        public_key="PUBKEY",
        out_path=ipa_out,
        target_mode="ktaov",
        clean_mirror_zip=mirror_zip,
        patch_anogs=True,
        patch_ktaov_fullslot_flag=True,
        sign=False,
    )

    with zipfile.ZipFile(ipa_out, "r") as zf:
        out_anogs = zf.read("Payload/kgvn.app/Frameworks/anogs.framework/anogs")
        assert patch_anogs_antiban.inspect_anogs(out_anogs) == ("patched", 40, False)
        out_ktaov = zf.read("Payload/kgvn.app/Frameworks/KTAOV.framework/KTAOV")
        for off, _, new_insn, _ in patch_ktaov_fullslot.PATCH_SPEC:
            assert struct.unpack_from("<I", out_ktaov, off)[0] == new_insn


def test_extract_zip_rejects_zip_slip_and_escaping_symlinks(tmp_path: Path):
    import stat

    traversal_zip = tmp_path / "traversal.zip"
    with zipfile.ZipFile(traversal_zip, "w") as zf:
        zf.writestr("../escape.txt", b"pwned")

    dest1 = tmp_path / "dest1"
    with pytest.raises(ValueError, match="Unsafe zip path"):
        inject_ipa._extract_zip_preserving_attrs(traversal_zip, dest1)
    assert not (tmp_path / "escape.txt").exists()

    abs_zip = tmp_path / "abs.zip"
    with zipfile.ZipFile(abs_zip, "w") as zf:
        zf.writestr("/etc/passwd_probe", b"bad")

    with pytest.raises(ValueError, match="Unsafe zip path"):
        inject_ipa._extract_zip_preserving_attrs(abs_zip, tmp_path / "dest2")

    symlink_zip = tmp_path / "symlink_escape.zip"
    with zipfile.ZipFile(symlink_zip, "w") as zf:
        zi = zipfile.ZipInfo("Payload/badlink")
        zi.create_system = 3
        zi.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(zi, b"../../outside_secret")

    dest3 = tmp_path / "dest3"
    with pytest.raises(ValueError, match="Unsafe symlink target"):
        inject_ipa._extract_zip_preserving_attrs(symlink_zip, dest3)
    assert not (dest3 / "Payload" / "badlink").exists()


def test_inject_load_dylib_validates_macho_cmd_bounds():
    # sizeofcmds extends past end of file
    bad_sizeofcmds = bytearray(64)
    struct.pack_into("<8I", bad_sizeofcmds, 0, inject_ipa.MH_MAGIC_64, 0x0100000C, 0, 0x6, 1, 4096, 0, 0)
    with pytest.raises(ValueError, match="extend beyond file size"):
        inject_ipa.inject_load_dylib(bad_sizeofcmds, "@rpath/Test.framework/Test")

    # cmdsize < 8 (would infinite-loop without check)
    bad_cmdsize_zero = bytearray(128)
    struct.pack_into("<8I", bad_cmdsize_zero, 0, inject_ipa.MH_MAGIC_64, 0x0100000C, 0, 0x6, 1, 32, 0, 0)
    struct.pack_into("<II", bad_cmdsize_zero, 32, inject_ipa.LC_RPATH, 0)
    with pytest.raises(ValueError, match="Invalid Mach-O load command size"):
        inject_ipa.inject_load_dylib(bad_cmdsize_zero, "@rpath/Test.framework/Test")

    # pos + cmdsize exceeds 32 + sizeofcmds
    bad_cmd_overflow = bytearray(128)
    struct.pack_into("<8I", bad_cmd_overflow, 0, inject_ipa.MH_MAGIC_64, 0x0100000C, 0, 0x6, 1, 24, 0, 0)
    struct.pack_into("<II", bad_cmd_overflow, 32, inject_ipa.LC_RPATH, 48)
    with pytest.raises(ValueError, match="Invalid Mach-O load command size"):
        inject_ipa.inject_load_dylib(bad_cmd_overflow, "@rpath/Test.framework/Test")


def test_build_ipa_replaces_existing_keyauth_framework_in_place_and_keeps_metadata(tmp_path: Path):
    old_dylib = "@executable_path/Frameworks/Utility6ynn9.framework/Utility6ynn9"
    new_dylib = "@executable_path/Frameworks/KeyAuthSDK.framework/KeyAuthSDK"

    main_macho = _make_macho64_with_rpaths()
    inject_ipa.inject_load_dylib(main_macho, old_dylib)
    unity_macho = _make_macho64_with_rpaths()
    inject_ipa.inject_load_dylib(unity_macho, old_dylib)

    ipa_in = tmp_path / "ref.ipa"
    with zipfile.ZipFile(ipa_in, "w") as zf:
        zf.writestr(
            "Payload/kgvn.app/Info.plist",
            plistlib.dumps(
                {
                    "CFBundleExecutable": "kgvn",
                    "CFBundleIdentifier": "com.garena.game.kgvn1",
                    "CFBundleDisplayName": "Liên Quân Mobile",
                    "CFBundleName": "Liên Quân Mobile",
                    "CFBundleShortVersionString": "1.64.11789525",
                    "DecryptedBy": "test",
                }
            ),
        )
        zf.writestr("Payload/kgvn.app/kgvn", bytes(main_macho))
        zf.writestr("Payload/kgvn.app/Frameworks/UnityFramework.framework/UnityFramework", bytes(unity_macho))
        zf.writestr("Payload/kgvn.app/Frameworks/Utility6ynn9.framework/Utility6ynn9", bytes(_make_macho64_with_rpaths()))
        zf.writestr("Payload/kgvn.app/Frameworks/Utility6ynn9.framework/Info.plist", b"<plist/>")

    fw_in = tmp_path / "KeyAuthSDK.framework"
    fw_in.mkdir()
    (fw_in / "KeyAuthSDK").write_bytes(_make_macho64_with_rpaths())
    (fw_in / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.ktaov.KeyAuthSDK"}))

    ipa_out = tmp_path / "out_ref.ipa"
    inject_ipa.build_ipa(
        ipa_path=ipa_in,
        framework_path=fw_in,
        server_url="https://auth.example.com",
        public_key="PUBKEY",
        get_key_url="https://auth.example.com:8443",
        out_path=ipa_out,
        replace_framework="Utility6ynn9",
        enable_overlay=False,
        keep_metadata=True,
        sign=False,
    )

    with zipfile.ZipFile(ipa_out, "r") as zf:
        names = set(zf.namelist())
        assert not any("Utility6ynn9" in n for n in names)
        assert "Payload/kgvn.app/Frameworks/KeyAuthSDK.framework/KeyAuthSDK" in names

        app_plist = plistlib.loads(zf.read("Payload/kgvn.app/Info.plist"))
        assert app_plist["CFBundleIdentifier"] == "com.garena.game.kgvn1"
        assert app_plist["CFBundleDisplayName"] == "Liên Quân Mobile"
        assert app_plist["CFBundleShortVersionString"] == "1.64.11789525"
        assert "DecryptedBy" not in app_plist

        ka_plist = plistlib.loads(zf.read("Payload/kgvn.app/Frameworks/KeyAuthSDK.framework/Info.plist"))
        assert ka_plist["KeyAuthEnableOverlay"] is False
        assert ka_plist["KeyAuthGetKeyURL"] == "https://auth.example.com:8443"

        out_main = zf.read("Payload/kgvn.app/kgvn")
        out_unity = zf.read("Payload/kgvn.app/Frameworks/UnityFramework.framework/UnityFramework")
        assert len(out_main) == len(main_macho)
        assert len(out_unity) == len(unity_macho)
        assert new_dylib.encode("utf-8") in out_main
        assert new_dylib.encode("utf-8") in out_unity
        assert b"Utility6ynn9" not in out_main
        assert b"Utility6ynn9" not in out_unity


