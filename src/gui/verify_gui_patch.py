#!/usr/bin/env python3
"""
verify_gui_patch.py — Offline ELF, Thumb-2 machine-code, and branch-target
verification suite for Sony A6000 v3.21 RAM-only GUI HUD + Native Controls patch.
"""
import os
import re
import struct
import subprocess
import sys
import tempfile

SRC_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(os.path.dirname(SRC_DIR))
PATCH_DIR = os.path.join(ROOT_DIR, "patch")
GUI_PATCH = os.path.join(PATCH_DIR, "gui_patch")
VIEW2_SO = os.path.join(
    ROOT_DIR,
    "firmware/unpacked/a6000_321/firmware.tar_unpacked/0700_part_image/dev/"
    "nflasha15_unpacked_unpacked/lib/viewUnified2.so",
)
STYLE_UXC = os.path.join(
    ROOT_DIR,
    "firmware/unpacked/a6000_321/firmware.tar_unpacked/0700_part_image/dev/"
    "nflasha15_unpacked_unpacked/share/app/style_cmn.uxc",
)

HOOK_HUD_OFF = 0x273AE8
HOOK_DTOR_OFF = 0x2C62AC
HOOK_GFE_OFF = 0x182400
CAVE_OFF = 0x43BA00
STATE_OFF = 0x4CAFE0

ORIG_HUD_WORD = 0xFE14F079   # 79 f0 14 fe : bl  0x2ed714
ORIG_DTOR_WORD = 0xED5EF620  # 20 f6 5e ed : blx 0x0e6d6c
ORIG_GFE_WORD = 0x43F8E92D   # 2d e9 f8 43 : stmdb sp!, {r3-r9, lr}
PAYLOAD_MAGIC = 0x4D535337   # "MSS7"
STYLE_GREEN = 0x0207A01F     # style_cmn.uxc entry 0x1f, #118800 (normal state)
STYLE_YELLOW = 0x0207A003    # style_cmn.uxc entry 3, #DDDD00 (violation warning)
STYLE_RED = 0x0207A004       # style_cmn.uxc entry 4, #DD0000 (edit mode)
FONT_SIZE = 0x0207A018       # style_cmn.uxc entry 0x18, 22x16 font cell


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_elf_symbols_and_sections(path):
    data = open(path, "rb").read()
    if data[:4] != b"\x7fELF" or (data[4], data[5]) != (1, 1):
        fail(f"{path} is not a 32-bit LE ELF file")
    (
        e_type,
        e_machine,
        _,
        e_entry,
        e_phoff,
        e_shoff,
        e_flags,
        _,
        e_phentsize,
        e_phnum,
        e_shentsize,
        e_shnum,
        e_shstrndx,
    ) = struct.unpack_from("<HHIIIIIHHHHHH", data, 16)
    if e_type != 2 or e_machine != 40 or (e_flags & 0xFF000000) != 0x05000000:
        fail(f"Bad ELF header: type={e_type} mach={e_machine} flags={e_flags:#x}")
    ph_types = [struct.unpack_from("<I", data, e_phoff + i * e_phentsize)[0] for i in range(e_phnum)]
    if 2 in ph_types or 3 in ph_types:
        fail(f"Binary must be static (found PT_DYNAMIC/PT_INTERP in {ph_types})")

    shstr_off = struct.unpack_from("<I", data, e_shoff + e_shstrndx * e_shentsize + 16)[0]
    sections = {}
    for i in range(e_shnum):
        sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link, _, _, sh_entsize = struct.unpack_from(
            "<IIIIIIIIII", data, e_shoff + i * e_shentsize
        )
        name_end = data.find(b"\x00", shstr_off + sh_name)
        name = data[shstr_off + sh_name : name_end].decode("ascii", "ignore")
        sections[name] = {
            "type": sh_type,
            "addr": sh_addr,
            "offset": sh_offset,
            "size": sh_size,
            "link": sh_link,
            "entsize": sh_entsize,
        }

    syms = {}
    st = sections[".symtab"]
    str_off = sections[".strtab"]["offset"]
    for off in range(st["offset"], st["offset"] + st["size"], st["entsize"]):
        st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", data, off)
        if st_name:
            end = data.find(b"\x00", str_off + st_name)
            syms[data[str_off + st_name : end].decode("ascii", "ignore")] = st_value
    return data, e_entry, sections, syms


def vaddr_to_file_off(sections, vaddr):
    for s in sections.values():
        if s["addr"] and s["addr"] <= vaddr < s["addr"] + s["size"]:
            return s["offset"] + (vaddr - s["addr"])
    fail(f"Could not map vaddr 0x{vaddr:08x}")


def verify_binary():
    print("=== [1] Verifying patch/gui_patch static ARMv7 ELF ===")
    data, entry, sections, syms = parse_elf_symbols_and_sections(GUI_PATCH)
    print(f"  OK  ET_EXEC EM_ARM EABI5 LE static ELF ({len(data)} bytes, entry=0x{entry:08x})")

    for req in [
        "_start",
        "hook_hud_bin",
        "hook_dtor_bin",
        "hook_gfe_bin",
        "payload_bin",
        "payload_bin_end",
        "orig_cave_bin",
        "orig_cave_bin_end",
    ]:
        if req not in syms:
            fail(f"Missing symbol {req} in gui_patch")

    hud_off = vaddr_to_file_off(sections, syms["hook_hud_bin"])
    dtor_off = vaddr_to_file_off(sections, syms["hook_dtor_bin"])
    gfe_off = vaddr_to_file_off(sections, syms["hook_gfe_bin"])
    pay_off = vaddr_to_file_off(sections, syms["payload_bin"])
    pay_len = syms["payload_bin_end"] - syms["payload_bin"]
    orig_off = vaddr_to_file_off(sections, syms["orig_cave_bin"])
    orig_len = syms["orig_cave_bin_end"] - syms["orig_cave_bin"]

    if pay_len != orig_len or pay_len % 4 != 0 or pay_len == 0 or pay_len > 0x600:
        fail(f"Invalid payload/orig lengths: pay={pay_len}, orig={orig_len} (max 1536)")

    hook_hud = data[hud_off : hud_off + 4]
    hook_dtor = data[dtor_off : dtor_off + 4]
    hook_gfe = data[gfe_off : gfe_off + 4]
    payload = data[pay_off : pay_off + pay_len]
    orig_cave = data[orig_off : orig_off + orig_len]

    magic_word = struct.unpack_from("<I", payload, 4)[0]
    if magic_word != PAYLOAD_MAGIC:
        fail(f"Bad payload magic at +4: 0x{magic_word:08x} != 0x{PAYLOAD_MAGIC:08x}")
    print(f"  OK  Embedded blobs: 3x4B hooks, payload={pay_len}B ({1536 - pay_len}B free), magic='MSS7'")
    for name, style in [("green", STYLE_GREEN), ("yellow", STYLE_YELLOW), ("red", STYLE_RED)]:
        if struct.pack("<I", style) not in payload:
            fail(f"Payload is missing the {name} label style 0x{style:08x}")
    print("  OK  Label styles present: green 0x0207a01f, yellow 0x0207a003, red 0x0207a004")

    # Each style record in style_cmn.uxc starts with its ID, stored with a 0x26
    # type byte in place of the resource ID's 0x02 (0x0207a004 -> 0x2607a004).
    # The RGBA text colour sits 12 bytes after the ID.
    uxc = open(STYLE_UXC, "rb").read()
    for name, style, rgba in [
        ("green", STYLE_GREEN, b"\x11\x88\x00\xff"),
        ("yellow", STYLE_YELLOW, b"\xdd\xdd\x00\xff"),
        ("red", STYLE_RED, b"\xdd\x00\x00\xff"),
    ]:
        idx = uxc.find(struct.pack("<I", (style & 0x00FFFFFF) | 0x26000000))
        if idx == -1 or uxc[idx + 12 : idx + 16] != rgba:
            fail(f"style_cmn.uxc does not define {name} 0x{style:08x} as #{rgba[:3].hex()}")
    print("  OK  style_cmn.uxc colours match: #118800, #dddd00, #dd0000")

    # Font size records use type 6, with the cell width and height in the
    # two bytes after the type.
    if struct.pack("<I", FONT_SIZE) not in payload:
        fail(f"Payload is missing the label font size 0x{FONT_SIZE:08x}")
    idx = uxc.find(struct.pack("<I", (FONT_SIZE & 0x00FFFFFF) | 0x26000000))
    if idx == -1 or uxc[idx + 4 : idx + 8] != b"\x06\x00\x16\x10":
        fail(f"style_cmn.uxc does not define font size 0x{FONT_SIZE:08x} as 22x16")
    print("  OK  Font size 0x0207a018 is 22x16 in style_cmn.uxc")

    print("\n=== [2] Verifying stock viewUnified2.so signatures (3 hook sites + cave) ===")
    v2 = bytearray(open(VIEW2_SO, "rb").read())
    for name, off, exp in [
        ("OFF_HOOK_HUD", HOOK_HUD_OFF, ORIG_HUD_WORD),
        ("OFF_HOOK_DTOR", HOOK_DTOR_OFF, ORIG_DTOR_WORD),
        ("OFF_HOOK_GFE", HOOK_GFE_OFF, ORIG_GFE_WORD),
    ]:
        got = struct.unpack_from("<I", v2, off)[0]
        if got != exp:
            fail(f"Stock viewUnified2.so {name} @ 0x{off:x} mismatch: 0x{got:08x} != 0x{exp:08x}")
        print(f"  OK  {name:14s} @ 0x{off:06x} = 0x{got:08x} (4B aligned)")
    if bytes(v2[CAVE_OFF : CAVE_OFF + orig_len]) != orig_cave:
        fail("Embedded orig_cave_bin does not match stock viewUnified2.so bytes bit-for-bit!")
    print(f"  OK  orig_cave matches stock viewUnified2.so ({orig_len}/{orig_len} bytes)")

    print("\n=== [3] Simulating in-RAM patch on viewUnified2.so & verifying all branches/strings ===")
    v2[HOOK_HUD_OFF : HOOK_HUD_OFF + 4] = hook_hud
    v2[HOOK_DTOR_OFF : HOOK_DTOR_OFF + 4] = hook_dtor
    v2[HOOK_GFE_OFF : HOOK_GFE_OFF + 4] = hook_gfe
    v2[CAVE_OFF : CAVE_OFF + pay_len] = payload

    with tempfile.NamedTemporaryFile(suffix=".so", delete=False) as tf:
        tf.write(v2)
        patched_so = tf.name
    with tempfile.NamedTemporaryFile(suffix=".bin", delete=False) as pf:
        pf.write(payload)
        payload_file = pf.name

    try:
        # Verify all 3 patched hook sites disassemble to valid Thumb-2 branches into our cave
        hook_targets = {}
        for name, off, exp_op in [
            ("HUD", HOOK_HUD_OFF, "bl"),
            ("DTOR", HOOK_DTOR_OFF, "bl"),
            ("GFE", HOOK_GFE_OFF, r"b\.w"),
        ]:
            d = subprocess.check_output(
                [
                    "arm-linux-gnu-objdump",
                    "-d",
                    f"--start-address=0x{off - 4:x}",
                    f"--stop-address=0x{off + 8:x}",
                    patched_so,
                ],
                text=True,
            )
            m = re.search(rf"{off:x}:\s+[0-9a-f]+\s+[0-9a-f]+\s+({exp_op})\s+([0-9a-f]+)\b", d)
            if not m:
                print(d)
                fail(f"Patched instruction at 0x{off:x} ({name}) is NOT Thumb-2 `{exp_op}`!")
            tgt = int(m.group(2), 16)
            if not (CAVE_OFF + 8 <= tgt < CAVE_OFF + pay_len):
                fail(f"Hook {name} target 0x{tgt:x} outside payload cave!")
            hook_targets[name] = tgt
            print(f"  OK  0x{off:06x} ({name:4s}): {m.group(1):3s} 0x{tgt:x}")

        # Locate start of trailing constant/string pool (0x15010090 = .L_ev_right_base)
        pool_idx = payload.find(struct.pack("<I", 0x15010090))
        if pool_idx == -1:
            fail("Could not find .L_ev_right_base constant pool marker in payload")
        code_end = CAVE_OFF + pool_idx

        d_cave = subprocess.check_output(
            [
                "arm-linux-gnu-objdump",
                "-D",
                "-b",
                "binary",
                "-m",
                "arm",
                "-M",
                "force-thumb",
                f"--adjust-vma=0x{CAVE_OFF:x}",
                f"--start-address=0x{CAVE_OFF + 8:x}",
                f"--stop-address=0x{code_end:x}",
                payload_file,
            ],
            text=True,
        )

        # Verify EVERY external bl / blx / b.w hits exact allowed target with exact ARM/Thumb mode!
        allowed_targets = {
            ("bl", "2ed714"): "PAS_LabelFixedFont::setVariantInfo (Thumb-2)",
            ("b.w", "182404"): "getFuncEvent+4 continuation (Thumb-2)",
            ("b.w", "273820"): "ACT_IconShutterSpeed::update (Thumb-2)",
            ("blx", "e69e0"): "GEN_Label::setDirectionType@plt (ARM32 PLT)",
            ("blx", "e6aec"): "GEN_Label::startBlink@plt (ARM32 PLT)",
            ("blx", "e6d6c"): "AppWidgetBase::deleteOwnListEv@plt (ARM32 PLT)",
            ("blx", "e6f90"): "GEN_Label::setFontStyle@plt (ARM32 PLT)",
            ("blx", "e6fbc"): "operator new@plt (ARM32 PLT)",
            ("blx", "e7664"): "GEN_Label::setTextDirect@plt (ARM32 PLT)",
            ("blx", "e77b8"): "GEN_Label::setFontSize@plt (ARM32 PLT)",
            ("blx", "e7de4"): "GEN_Label::setTruncation@plt (ARM32 PLT)",
            ("blx", "e8518"): "GEN_Label::GEN_Label@plt (ARM32 PLT)",
            ("blx", "e86f0"): "GEN_Label::setHorizontalAlign@plt (ARM32 PLT)",
            ("blx", "e8a04"): "GEN_Label::setFont@plt (ARM32 PLT)",
            ("blx", "e8d3c"): "BackupManager::Bkup_Read@plt (ARM32 PLT)",
            ("blx", "e8ecc"): "GEN_Label::setLineGap@plt (ARM32 PLT)",
            ("blx", "e8f1c"): "Widget::setParent@plt (ARM32 PLT)",
            ("blx", "e9668"): "Widget::setLocalPos@plt (ARM32 PLT)",
            ("blx", "e96c0"): "operator delete@plt (ARM32 PLT)",
            ("blx", "e9a14"): "GEN_Label::setVerticalAlign@plt (ARM32 PLT)",
            ("blx", "e9c5c"): "GEN_Label::setLineBreakType@plt (ARM32 PLT)",
            ("blx", "ea418"): "GEN_Label::setSize@plt (ARM32 PLT)",
            ("blx", "ea46c"): "GEN_Label::setScroll@plt (ARM32 PLT)",
            ("blx", "ea7c4"): "GEN_Label::setAutoLine@plt (ARM32 PLT)",
            ("blx", "eb18c"): "GEN_Label::~GEN_Label@plt (ARM32 PLT)",
            ("blx", "eb1dc"): "GEN_Label::stopBlink@plt (ARM32 PLT)",
        }
        seen = set()
        for m in re.finditer(
            r"^\s*([0-9a-f]+):\s+[0-9a-f]+\s+[0-9a-f]+\s+(blx?|b\.w)\s+0x([0-9a-f]+)\b",
            d_cave,
            re.MULTILINE,
        ):
            pc, op, target = m.group(1), m.group(2), m.group(3)
            tval = int(target, 16)
            if op in ("bl", "b.w") and CAVE_OFF + 8 <= tval < code_end:
                continue  # internal helper call/branch inside payload
            if (op, target) not in allowed_targets:
                print(d_cave)
                fail(f"Unexpected call/branch at 0x{pc}: `{op} 0x{target}`!")
            seen.add((op, target))
            print(f"  OK  0x{pc}: {op:3s} 0x{target} -> {allowed_targets[(op, target)]}")

        missing = set(allowed_targets.keys()) - seen
        if missing:
            fail(f"Missing expected calls: {missing}")

        # Verify get_state_ptr computes exact runtime address 0x004cafe0 (base + STATE_OFF)
        m_gsp = re.search(
            r"^\s*([0-9a-f]+):.*ldr\.w\s+r0,\s*\[pc,\s*#(\d+)\][^\n]*\n\s*([0-9a-f]+):\s+4478\s+add\s+r0,\s*pc",
            d_cave,
            re.MULTILINE,
        )
        if not m_gsp:
            print(d_cave)
            fail("Could not find get_state_ptr PC-relative sequence")
        ldr_pc = int(m_gsp.group(1), 16)
        ldr_imm = int(m_gsp.group(2))
        add_pc = int(m_gsp.group(3), 16)
        word_va = ((ldr_pc + 4) & ~3) + ldr_imm
        rel_off = struct.unpack_from("<i", v2, word_va)[0]
        resolved_state = (add_pc + 4 + rel_off) & 0xFFFFFFFF
        if resolved_state != STATE_OFF:
            fail(f"get_state_ptr resolves to 0x{resolved_state:08x} != 0x{STATE_OFF:08x}")
        print(f"  OK  get_state_ptr @ 0x{add_pc:x}: (pc+4) + 0x{rel_off:x} == 0x{resolved_state:06x} (.bss scratch)")

        # Verify all PC-relative addw loads resolve to exact expected strings or Vector2 offset
        expected_strings = {
            b"/sys/module/iso_min_ss/parameters/ui",
            b"\xef\xbb\xbf1/400",
            b"",
        }
        expected_vec_offset = struct.pack("<ff", 0.0, -28.0)
        found_strings = set()
        found_vec = False
        for m in re.finditer(r"^\s*([0-9a-f]+):.*addw\s+r\d+,\s*pc,\s*#(\d+)", d_cave, re.MULTILINE):
            pc_hex, imm = m.group(1), int(m.group(2))
            aligned_pc = (int(pc_hex, 16) + 4) & ~3
            target = aligned_pc + imm
            if bytes(v2[target : target + 8]) == expected_vec_offset:
                found_vec = True
                print(f"  OK  0x{pc_hex}: addw -> 0x{target:x} = Vector2(0.0, -28.0)")
                continue
            nul = v2.find(b"\x00", target, target + 64)
            s = bytes(v2[target:nul])
            if s not in expected_strings:
                fail(f"Unexpected addw target at 0x{pc_hex} -> 0x{target:x}: {s!r}")
            found_strings.add(s)
            print(f"  OK  0x{pc_hex}: addw -> 0x{target:x} = {s!r}")
        if found_strings != expected_strings:
            fail(f"String mismatch: missing {expected_strings - found_strings}")
        if not found_vec:
            fail("Missing expected Vector2(0.0, -28.0) offset load")

        # Verify ALL negative PC-relative ldr.w loads of gui_mode hit 0x43ba00
        gm_hits = 0
        for m in re.finditer(r"^\s*([0-9a-f]+):.*ldr\.w\s+r[02],\s*\[pc,\s*#-(\d+)\]", d_cave, re.MULTILINE):
            gm_pc = int(m.group(1), 16)
            gm_target = ((gm_pc + 4) & ~3) - int(m.group(2))
            if gm_target != CAVE_OFF:
                fail(f"gui_mode load at 0x{gm_pc:x} target 0x{gm_target:x} != 0x{CAVE_OFF:x}")
            gm_hits += 1
            print(f"  OK  0x{gm_pc:x}: ldr.w [pc, #-{m.group(2)}] -> 0x{gm_target:x} (gui_mode)")
        if gm_hits != 2:
            fail(f"Expected 2 gui_mode loads (HUD + GFE), found {gm_hits}")
    finally:
        os.unlink(patched_so)
        os.unlink(payload_file)

    print("\n=== [4] Verifying integer cross-multiply warning across all 52x52 Sony shutter pairs ===")
    sony_speeds = [
        (30, 1, '30"'), (25, 1, '25"'), (20, 1, '20"'), (15, 1, '15"'),
        (13, 1, '13"'), (10, 1, '10"'), (8, 1, '8"'), (6, 1, '6"'),
        (5, 1, '5"'), (4, 1, '4"'), (32, 10, '3.2"'), (25, 10, '2.5"'),
        (2, 1, '2"'), (16, 10, '1.6"'), (13, 10, '1.3"'), (1, 1, '1"'),
        (8, 10, '0.8"'), (6, 10, '0.6"'), (5, 10, '0.5"'), (4, 10, '0.4"'),
        (10, 30, "1/3"), (1, 4, "1/4"), (1, 5, "1/5"), (1, 6, "1/6"),
        (1, 8, "1/8"), (1, 10, "1/10"), (1, 13, "1/13"), (1, 15, "1/15"),
        (1, 20, "1/20"), (1, 25, "1/25"), (1, 30, "1/30"), (1, 40, "1/40"),
        (1, 50, "1/50"), (1, 60, "1/60"), (1, 80, "1/80"), (1, 100, "1/100"),
        (1, 125, "1/125"), (1, 160, "1/160"), (1, 200, "1/200"), (1, 250, "1/250"),
        (1, 320, "1/320"), (1, 400, "1/400"), (1, 500, "1/500"), (1, 640, "1/640"),
        (1, 800, "1/800"), (1, 1000, "1/1000"), (1, 1250, "1/1250"), (1, 1600, "1/1600"),
        (1, 2000, "1/2000"), (1, 2500, "1/2500"), (1, 3200, "1/3200"), (1, 4000, "1/4000"),
    ]
    max_prod = 0
    for i, (ln, ld, ll) in enumerate(sony_speeds):
        for j, (mn, md, ml) in enumerate(sony_speeds):
            lhs = ln * md
            rhs = ld * mn
            max_prod = max(max_prod, lhs, rhs)
            warn = lhs > rhs
            # Speeds are ordered slowest (i=0) to fastest (i=51):
            # live is slower than min iff i < j
            if warn != (i < j):
                fail(f"Warn mismatch: live={ll} ({ln}/{ld}) vs min={ml} ({mn}/{md}) -> {warn}")
    if max_prod >= (1 << 31):
        fail(f"32-bit overflow risk: max_prod={max_prod}")
    print(f"  OK  All 2704/2704 shutter-speed pairs exact (max 32-bit product = {max_prod})!")
    print("\nALL GUI PATCH VERIFICATIONS PASSED!")


if __name__ == "__main__":
    verify_binary()
