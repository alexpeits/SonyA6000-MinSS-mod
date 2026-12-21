/*
 * gui_patch.S — Zero-dependency static ARMv7 Linux ELF ptrace patcher for
 * Sony ILCE-6000 (A6000) v3.21 /usr/lib/viewUnified2.so (100% RAM-only).
 *
 * Patches 3 4-byte aligned hook sites + unused R E cave (0x43ba00..0x43bfff)
 * and uses 28 bytes of .bss page-tail scratch (0x4cafe0..0x4caffb):
 *   1. 0x273ae8 : ACT_IconShutterSpeed::update    (HUD live label)
 *   2. 0x2c62ac : ~ACT_IconShutterSpeed           (widget lifecycle safety)
 *   3. 0x182400 : getFuncEvent                    (Long-press ISO + 2nd dial Min.SS)
 *
 * Usage:
 *   gui_patch verify  <pid> <base_hex>
 *   gui_patch status  <pid> <base_hex>
 *   gui_patch install <pid> <base_hex> <mode:0|1|2|3>
 *   gui_patch set     <pid> <base_hex> <mode:0|1|2|3>
 *   gui_patch unload  <pid> <base_hex>
 *
 * Safety:
 *   - 100% RAM-only via Linux ptrace COW on PID's private VMA; zero NAND writes.
 *   - Verifies exact A6000 v3.21 stock signatures at ALL 3 hook sites, code cave,
 *     and .bss scratch before writing a single byte.
 *   - Uses version fingerprint word at OFF_CAVE+4 ("MSS9") so mismatched versions
 *     are detected cleanly rather than silently skipped.
 *   - Always preserves non-SIGSTOP signals on PTRACE_DETACH and guarantees
 *     detach on every exit path.
 *   - Unload atomically restores all 3 hook sites first, detaches, drains 50ms
 *     via nanosleep, then zeroes g_state and restores every cave byte bit-for-bit.
 */

    .syntax unified
    .arch   armv7-a
    .arm

/* ===== Linux ARM EABI Syscalls & Constants ===== */
    .equ SYS_exit,          1
    .equ SYS_write,         4
    .equ SYS_ptrace,        26
    .equ SYS_wait4,         114
    .equ SYS_nanosleep,     162

    .equ PTRACE_PEEKTEXT,   1
    .equ PTRACE_POKETEXT,   4
    .equ PTRACE_ATTACH,     16
    .equ PTRACE_DETACH,     17

    .equ WAIT_WALL,         0x40000000
    .equ SIGSTOP_NUM,       19
    .equ EINTR_NEG,         -4

/* ===== Verified Sony A6000 v3.21 viewUnified2.so Offsets & Signatures ===== */
    .equ OFF_HOOK_HUD,      0x00273ae8      /* ACT_IconShutterSpeed::update bl setVariantInfo */
    .equ OFF_HOOK_DTOR,     0x002c62ac      /* ~ACT_IconShutterSpeed blx deleteOwnListEv */
    .equ OFF_HOOK_GFE,      0x00182400      /* getFuncEvent entry push {r3-r9, lr} */
    .equ OFF_CAVE,          0x0043ba00      /* Unused R E cave past .ARM.exidx (0x43b964) */
    .equ OFF_STATE,         0x004cafe0      /* 28-byte .bss tail scratch (0x4cafe0..0x4caffb) */

    .equ ORIG_HUD_WORD,     0xfe14f079      /* 79 f0 14 fe : bl 0x2ed714 */
    .equ ORIG_DTOR_WORD,    0xed5ef620      /* 20 f6 5e ed : blx 0x0e6d6c */
    .equ ORIG_GFE_WORD,     0x43f8e92d      /* 2d e9 f8 43 : stmdb sp!, {r3-r9, lr} */

/* Stack-allocated state snapshot from peek_all_state (6 words = 24 bytes):
 *   [sp+0]  = word @ OFF_HOOK_HUD
 *   [sp+4]  = word @ OFF_HOOK_DTOR
 *   [sp+8]  = word @ OFF_HOOK_GFE
 *   [sp+12] = word @ OFF_CAVE + 0  (gui_mode when installed)
 *   [sp+16] = word @ OFF_CAVE + 4  (payload_magic "MSS9" when installed)
 *   [sp+20] = word @ OFF_STATE + 0 (confirms .bss tail page mapped)
 */
    .equ PS_HUD,            0
    .equ PS_DTOR,           4
    .equ PS_GFE,            8
    .equ PS_CAVE0,          12
    .equ PS_CAVE1,          16
    .equ PS_STATE0,         20

/* =========================================================================
 * .text — Entry point & commands
 * ========================================================================= */
    .section .text, "ax", %progbits
    .align 2
    .global _start
    .type   _start, %function
_start:
    /* Linux static ELF entry:
     *   [sp +  0] = argc
     *   [sp +  4] = argv[0]
     *   [sp +  8] = argv[1] (cmd)
     *   [sp + 12] = argv[2] (pid)
     *   [sp + 16] = argv[3] (base_hex)
     *   [sp + 20] = argv[4] (mode, optional)
     */
    ldr     r4, [sp, #0]            /* r4 = argc */
    cmp     r4, #4
    blt     .L_usage

    ldr     r5, [sp, #8]            /* r5 = cmd */
    ldr     r0, [sp, #12]           /* argv[2] = pid */
    bl      parse_dec
    cmp     r0, #1
    ble     .L_usage
    mov     r6, r0                  /* r6 = pid */

    ldr     r0, [sp, #16]           /* argv[3] = base_hex */
    bl      parse_hex
    cmp     r0, #0
    beq     .L_usage
    mov     r8, r0                  /* r8 = viewUnified2.so base VA */

    /* Dispatch command by argv[1][0] / argv[1][1] */
    ldrb    r0, [r5, #0]
    cmp     r0, #'v'
    beq     cmd_verify
    cmp     r0, #'u'
    beq     cmd_unload
    cmp     r0, #'i'
    beq     .L_need_mode_install
    cmp     r0, #'s'
    bne     .L_usage
    ldrb    r1, [r5, #1]
    cmp     r1, #'t'
    beq     cmd_status
    cmp     r1, #'e'
    beq     .L_need_mode_set
    b       .L_usage

.L_need_mode_install:
    cmp     r4, #5
    blt     .L_usage
    ldr     r0, [sp, #20]
    bl      parse_dec
    cmp     r0, #3
    bhi     .L_usage
    mov     r9, r0                  /* r9 = mode (0..3) */
    b       cmd_install

.L_need_mode_set:
    cmp     r4, #5
    blt     .L_usage
    ldr     r0, [sp, #20]
    bl      parse_dec
    cmp     r0, #3
    bhi     .L_usage
    mov     r9, r0                  /* r9 = mode (0..3) */
    b       cmd_set

.L_usage:
    ldr     r0, =msg_usage
    bl      print_str
    mov     r0, #1
    b       exit_now


/* -------------------------------------------------------------------------
 * cmd_verify: Read-only ptrace verification (zero writes)
 * ------------------------------------------------------------------------- */
cmd_verify:
    sub     sp, sp, #24
    mov     r0, r6
    bl      ptrace_attach_wait
    cmp     r0, #0
    blt     .L_err_attach
    mov     r10, r0                 /* r10 = detach_sig */

    mov     r0, sp
    bl      peek_all_state
    mov     r4, r0                  /* r4 = err (0 ok) */

    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach

    cmp     r4, #0
    bne     .L_err_peek

    mov     r0, sp
    bl      classify_state          /* r0: 0=STOCK, 1=INSTALLED, 2=MISMATCH */
    cmp     r0, #0
    beq     .L_ver_is_stock
    cmp     r0, #1
    beq     .L_ver_is_inst
    b       .L_ver_mismatch

.L_ver_is_stock:
    ldr     r0, =msg_ver_stock
    bl      print_str
    mov     r0, #0
    b       exit_now

.L_ver_is_inst:
    ldr     r0, =msg_ver_inst
    bl      print_str
    ldr     r0, [sp, #PS_CAVE0]
    bl      print_mode_suffix
    mov     r0, #0
    b       exit_now

.L_ver_mismatch:
    ldr     r0, =msg_mismatch
    bl      print_str
    mov     r0, #2
    b       exit_now


/* -------------------------------------------------------------------------
 * cmd_status: Machine-readable read-only status
 * ------------------------------------------------------------------------- */
cmd_status:
    sub     sp, sp, #24
    mov     r0, r6
    bl      ptrace_attach_wait
    cmp     r0, #0
    blt     .L_err_attach
    mov     r10, r0

    mov     r0, sp
    bl      peek_all_state
    mov     r4, r0

    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach

    cmp     r4, #0
    bne     .L_err_peek

    mov     r0, sp
    bl      classify_state
    cmp     r0, #0
    beq     .L_st_is_stock
    cmp     r0, #1
    beq     .L_st_is_inst

    ldr     r0, =msg_st_mismatch
    bl      print_str
    mov     r0, #2
    b       exit_now

.L_st_is_stock:
    ldr     r0, =msg_st_stock
    bl      print_str
    mov     r0, #0
    b       exit_now

.L_st_is_inst:
    ldr     r0, =msg_st_inst
    bl      print_str
    ldr     r0, [sp, #PS_CAVE0]
    bl      print_mode_suffix
    mov     r0, #0
    b       exit_now


/* -------------------------------------------------------------------------
 * cmd_install: Verify exact stock v3.21 signature at all 3 sites + cave + bss,
 *              zero g_state, write cave, then atomically patch all 3 hooks.
 * ------------------------------------------------------------------------- */
cmd_install:
    sub     sp, sp, #24
    mov     r0, r6
    bl      ptrace_attach_wait
    cmp     r0, #0
    blt     .L_err_attach
    mov     r10, r0

    mov     r0, sp
    bl      peek_all_state
    cmp     r0, #0
    bne     .L_det_err_peek

    mov     r0, sp
    bl      classify_state          /* 0=STOCK, 1=INSTALLED(same ver), 2=MISMATCH */
    cmp     r0, #1
    beq     .L_inst_already
    cmp     r0, #0
    bne     .L_det_mismatch

    /* 1. Zero 28-byte g_state at base + OFF_STATE */
    bl      zero_g_state
    cmp     r0, #0
    bne     .L_det_err_poke

    /* 2. Write word 0 (gui_mode = r9) to base + OFF_CAVE */
    ldr     r4, =OFF_CAVE
    add     r4, r8, r4
    mov     r0, r6
    mov     r1, r4
    mov     r2, r9
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke

    /* 3. Write remaining payload words (offset 4 .. payload_size-4) */
    ldr     r5, =payload_bin
    ldr     r11, =payload_bin_end
    add     r5, r5, #4
    add     r4, r4, #4
.L_inst_loop:
    cmp     r5, r11
    bhs     .L_inst_write_hooks
    mov     r0, r6
    mov     r1, r4
    ldr     r2, [r5], #4
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke
    add     r4, r4, #4
    b       .L_inst_loop

    /* 4. Atomically patch all 3 4-byte aligned hook sites while PID is stopped */
.L_inst_write_hooks:
    ldr     r1, =OFF_HOOK_HUD
    add     r1, r8, r1
    ldr     r2, =hook_hud_bin
    ldr     r2, [r2]
    mov     r0, r6
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke

    ldr     r1, =OFF_HOOK_DTOR
    add     r1, r8, r1
    ldr     r2, =hook_dtor_bin
    ldr     r2, [r2]
    mov     r0, r6
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke

    ldr     r1, =OFF_HOOK_GFE
    add     r1, r8, r1
    ldr     r2, =hook_gfe_bin
    ldr     r2, [r2]
    mov     r0, r6
    bl      ptrace_poke
    mov     r4, r0

    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach

    cmp     r4, #0
    bne     .L_err_poke
    ldr     r0, =msg_inst_ok
    bl      print_str
    mov     r0, #0
    b       exit_now

.L_inst_already:
    /* Same payload version already installed -> just update gui_mode word */
    ldr     r1, =OFF_CAVE
    add     r1, r8, r1
    mov     r0, r6
    mov     r2, r9
    bl      ptrace_poke
    mov     r4, r0
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    cmp     r4, #0
    bne     .L_err_poke
    ldr     r0, =msg_inst_upd
    bl      print_str
    mov     r0, #0
    b       exit_now


/* -------------------------------------------------------------------------
 * cmd_set: Atomically update gui_mode word (0=OFF, 1=AUTO, 2=FORCE, 3=BRACKETS)
 * ------------------------------------------------------------------------- */
cmd_set:
    sub     sp, sp, #24
    mov     r0, r6
    bl      ptrace_attach_wait
    cmp     r0, #0
    blt     .L_err_attach
    mov     r10, r0

    mov     r0, sp
    bl      peek_all_state
    cmp     r0, #0
    bne     .L_det_err_peek

    mov     r0, sp
    bl      classify_state
    cmp     r0, #1
    bne     .L_set_not_inst

    ldr     r1, =OFF_CAVE
    add     r1, r8, r1
    mov     r0, r6
    mov     r2, r9
    bl      ptrace_poke
    mov     r4, r0

    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach

    cmp     r4, #0
    bne     .L_err_poke
    ldr     r0, =msg_set_ok
    bl      print_str
    mov     r0, #0
    b       exit_now

.L_set_not_inst:
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    ldr     r0, =msg_not_inst
    bl      print_str
    mov     r0, #4
    b       exit_now


/* -------------------------------------------------------------------------
 * cmd_unload: Restore all 3 hook sites first, detach, sleep 50ms, zero g_state,
 *             and restore every byte of OFF_CAVE bit-for-bit.
 * ------------------------------------------------------------------------- */
cmd_unload:
    sub     sp, sp, #24
    mov     r0, r6
    bl      ptrace_attach_wait
    cmp     r0, #0
    blt     .L_err_attach
    mov     r10, r0

    mov     r0, sp
    bl      peek_all_state
    cmp     r0, #0
    bne     .L_det_err_peek

    mov     r0, sp
    bl      classify_state
    cmp     r0, #0
    beq     .L_unl_already
    cmp     r0, #1
    bne     .L_det_mismatch

    /* Step 1: Restore original 4-byte instructions at all 3 hook sites */
    ldr     r1, =OFF_HOOK_GFE
    add     r1, r8, r1
    ldr     r2, =ORIG_GFE_WORD
    mov     r0, r6
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke

    ldr     r1, =OFF_HOOK_DTOR
    add     r1, r8, r1
    ldr     r2, =ORIG_DTOR_WORD
    mov     r0, r6
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke

    ldr     r1, =OFF_HOOK_HUD
    add     r1, r8, r1
    ldr     r2, =ORIG_HUD_WORD
    mov     r0, r6
    bl      ptrace_poke
    mov     r4, r0

    /* Step 2: Detach immediately so PID resumes on 100% stock code */
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    cmp     r4, #0
    bne     .L_err_poke

    /* Step 3: Drain 50ms via nanosleep({0, 50000000}, NULL) */
    ldr     r0, =ts_50ms
    mov     r1, #0
    mov     r7, #SYS_nanosleep
    svc     #0

    /* Step 4: Re-attach, zero g_state, and restore every byte of OFF_CAVE */
    mov     r0, r6
    bl      ptrace_attach_wait
    cmp     r0, #0
    blt     .L_err_attach
    mov     r10, r0

    bl      zero_g_state
    cmp     r0, #0
    bne     .L_det_err_poke

    ldr     r4, =OFF_CAVE
    add     r4, r8, r4
    ldr     r5, =orig_cave_bin
    ldr     r11, =orig_cave_bin_end
.L_unl_loop:
    cmp     r5, r11
    bhs     .L_unl_done
    mov     r0, r6
    mov     r1, r4
    ldr     r2, [r5], #4
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_det_err_poke
    add     r4, r4, #4
    b       .L_unl_loop

.L_unl_done:
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    ldr     r0, =msg_unl_ok
    bl      print_str
    mov     r0, #0
    b       exit_now

.L_unl_already:
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    ldr     r0, =msg_unl_already
    bl      print_str
    mov     r0, #0
    b       exit_now


/* -------------------------------------------------------------------------
 * Common Detach & Error Exits
 * ------------------------------------------------------------------------- */
.L_det_mismatch:
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    b       .L_ver_mismatch

.L_det_err_peek:
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    b       .L_err_peek

.L_det_err_poke:
    mov     r0, r6
    mov     r1, r10
    bl      ptrace_detach
    b       .L_err_poke

.L_err_attach:
    ldr     r0, =msg_err_attach
    bl      print_str
    mov     r0, #3
    b       exit_now

.L_err_peek:
    ldr     r0, =msg_err_peek
    bl      print_str
    mov     r0, #3
    b       exit_now

.L_err_poke:
    ldr     r0, =msg_err_poke
    bl      print_str
    mov     r0, #3
    b       exit_now


/* =========================================================================
 * Helper routines
 * ========================================================================= */

/* peek_all_state(r0 = out[6]) -> 0 on success, -1 on error (uses r6=pid, r8=base) */
peek_all_state:
    push    {r4, lr}
    mov     r4, r0

    ldr     r1, =OFF_HOOK_HUD
    add     r1, r8, r1
    mov     r0, r6
    add     r2, r4, #PS_HUD
    bl      ptrace_peek
    cmp     r0, #0
    bne     .L_pas_err

    ldr     r1, =OFF_HOOK_DTOR
    add     r1, r8, r1
    mov     r0, r6
    add     r2, r4, #PS_DTOR
    bl      ptrace_peek
    cmp     r0, #0
    bne     .L_pas_err

    ldr     r1, =OFF_HOOK_GFE
    add     r1, r8, r1
    mov     r0, r6
    add     r2, r4, #PS_GFE
    bl      ptrace_peek
    cmp     r0, #0
    bne     .L_pas_err

    ldr     r1, =OFF_CAVE
    add     r1, r8, r1
    mov     r0, r6
    add     r2, r4, #PS_CAVE0
    bl      ptrace_peek
    cmp     r0, #0
    bne     .L_pas_err

    ldr     r1, =OFF_CAVE
    add     r1, r8, r1
    add     r1, r1, #4
    mov     r0, r6
    add     r2, r4, #PS_CAVE1
    bl      ptrace_peek
    cmp     r0, #0
    bne     .L_pas_err

    ldr     r1, =OFF_STATE
    add     r1, r8, r1
    mov     r0, r6
    add     r2, r4, #PS_STATE0
    bl      ptrace_peek
    cmp     r0, #0
    bne     .L_pas_err

    mov     r0, #0
    pop     {r4, pc}

.L_pas_err:
    mov     r0, #-1
    pop     {r4, pc}


/* classify_state(r0 = buf[6]) -> 0=STOCK, 1=INSTALLED(matching ver), 2=MISMATCH */
classify_state:
    push    {r4, r5, lr}
    mov     r4, r0

    /* Check STOCK: all 3 hook sites + cave[0..1] match exact stock v3.21 bytes */
    ldr     r1, [r4, #PS_HUD]
    ldr     r2, =ORIG_HUD_WORD
    cmp     r1, r2
    bne     .L_cs_chk_inst
    ldr     r1, [r4, #PS_DTOR]
    ldr     r2, =ORIG_DTOR_WORD
    cmp     r1, r2
    bne     .L_cs_mismatch
    ldr     r1, [r4, #PS_GFE]
    ldr     r2, =ORIG_GFE_WORD
    cmp     r1, r2
    bne     .L_cs_mismatch
    ldr     r5, =orig_cave_bin
    ldr     r1, [r4, #PS_CAVE0]
    ldr     r2, [r5, #0]
    cmp     r1, r2
    bne     .L_cs_mismatch
    ldr     r1, [r4, #PS_CAVE1]
    ldr     r2, [r5, #4]
    cmp     r1, r2
    bne     .L_cs_mismatch
    mov     r0, #0
    pop     {r4, r5, pc}

.L_cs_chk_inst:
    /* Check INSTALLED: all 3 hook sites + payload_magic word match this build */
    ldr     r1, [r4, #PS_HUD]
    ldr     r2, =hook_hud_bin
    ldr     r2, [r2]
    cmp     r1, r2
    bne     .L_cs_mismatch
    ldr     r1, [r4, #PS_DTOR]
    ldr     r2, =hook_dtor_bin
    ldr     r2, [r2]
    cmp     r1, r2
    bne     .L_cs_mismatch
    ldr     r1, [r4, #PS_GFE]
    ldr     r2, =hook_gfe_bin
    ldr     r2, [r2]
    cmp     r1, r2
    bne     .L_cs_mismatch
    ldr     r5, =payload_bin
    ldr     r1, [r4, #PS_CAVE1]
    ldr     r2, [r5, #4]            /* payload_magic ("MSS9") */
    cmp     r1, r2
    bne     .L_cs_mismatch
    mov     r0, #1
    pop     {r4, r5, pc}

.L_cs_mismatch:
    mov     r0, #2
    pop     {r4, r5, pc}


/* zero_g_state() -> 0 on success, non-zero on error (uses r6=pid, r8=base) */
zero_g_state:
    push    {r4, r5, lr}
    ldr     r4, =OFF_STATE
    add     r4, r8, r4
    mov     r5, #7                  /* 7 words = 28 bytes (0x4cafe0..0x4caffb) */
.L_zgs_loop:
    mov     r0, r6
    mov     r1, r4
    mov     r2, #0
    bl      ptrace_poke
    cmp     r0, #0
    bne     .L_zgs_ret
    add     r4, r4, #4
    subs    r5, r5, #1
    bne     .L_zgs_loop
    mov     r0, #0
.L_zgs_ret:
    pop     {r4, r5, pc}


/* ptrace_attach_wait(r0 = pid) -> r0 = detach_sig (>=0) or <0 on error */
ptrace_attach_wait:
    push    {r4, r7, lr}
    sub     sp, sp, #8
    mov     r4, r0                  /* r4 = pid */

    mov     r0, #PTRACE_ATTACH
    mov     r1, r4
    mov     r2, #0
    mov     r3, #0
    mov     r7, #SYS_ptrace
    svc     #0
    cmp     r0, #0
    blt     .L_paw_fail

.L_paw_wait:
    mov     r0, r4                  /* pid */
    mov     r1, sp                  /* &status */
    ldr     r2, =WAIT_WALL
    mov     r3, #0                  /* rusage = NULL */
    mov     r7, #SYS_wait4
    svc     #0
    cmp     r0, #EINTR_NEG
    beq     .L_paw_wait
    cmp     r0, #0
    blt     .L_paw_fail_detach

    /* Extract WSTOPSIG(status); suppress SIGSTOP(19), preserve any other signal */
    ldr     r1, [sp, #0]
    and     r2, r1, #0xff
    cmp     r2, #0x7f               /* WIFSTOPPED? */
    bne     .L_paw_zero_sig
    lsr     r0, r1, #8
    and     r0, r0, #0xff
    cmp     r0, #SIGSTOP_NUM
    moveq   r0, #0
    add     sp, sp, #8
    pop     {r4, r7, pc}

.L_paw_zero_sig:
    mov     r0, #0
    add     sp, sp, #8
    pop     {r4, r7, pc}

.L_paw_fail_detach:
    mov     r0, #PTRACE_DETACH
    mov     r1, r4
    mov     r2, #0
    mov     r3, #0
    mov     r7, #SYS_ptrace
    svc     #0
    mov     r0, #-1
.L_paw_fail:
    add     sp, sp, #8
    pop     {r4, r7, pc}


/* ptrace_detach(r0 = pid, r1 = sig) */
ptrace_detach:
    push    {r7, lr}
    mov     r3, r1                  /* data = sig */
    mov     r1, r0                  /* pid */
    mov     r0, #PTRACE_DETACH
    mov     r2, #0
    mov     r7, #SYS_ptrace
    svc     #0
    pop     {r7, pc}


/* ptrace_peek(r0 = pid, r1 = addr, r2 = &out_word) -> 0 on success */
ptrace_peek:
    push    {r7, lr}
    mov     r3, r2                  /* data = &out_word (kernel syscall ABI!) */
    mov     r2, r1                  /* addr */
    mov     r1, r0                  /* pid */
    mov     r0, #PTRACE_PEEKTEXT
    mov     r7, #SYS_ptrace
    svc     #0
    pop     {r7, pc}


/* ptrace_poke(r0 = pid, r1 = addr, r2 = word_val) -> 0 on success */
ptrace_poke:
    push    {r7, lr}
    mov     r3, r2                  /* data = word value */
    mov     r2, r1                  /* addr */
    mov     r1, r0                  /* pid */
    mov     r0, #PTRACE_POKETEXT
    mov     r7, #SYS_ptrace
    svc     #0
    pop     {r7, pc}


/* parse_dec(r0 = str) -> r0 = u32 */
parse_dec:
    mov     r1, #0
.L_pd_loop:
    ldrb    r2, [r0], #1
    cmp     r2, #'0'
    blt     .L_pd_done
    cmp     r2, #'9'
    bgt     .L_pd_done
    sub     r2, r2, #'0'
    add     r3, r1, r1, lsl #2      /* r3 = r1 * 5 */
    add     r1, r2, r3, lsl #1      /* r1 = r1 * 10 + digit */
    b       .L_pd_loop
.L_pd_done:
    mov     r0, r1
    bx      lr


/* parse_hex(r0 = str) -> r0 = u32 (accepts optional 0x/0X prefix) */
parse_hex:
    ldrb    r2, [r0, #0]
    cmp     r2, #'0'
    bne     .L_ph_start
    ldrb    r2, [r0, #1]
    cmp     r2, #'x'
    cmpne   r2, #'X'
    addeq   r0, r0, #2
.L_ph_start:
    mov     r1, #0
.L_ph_loop:
    ldrb    r2, [r0], #1
    cmp     r2, #'0'
    blt     .L_ph_done
    cmp     r2, #'9'
    suble   r2, r2, #'0'
    ble     .L_ph_acc
    cmp     r2, #'A'
    blt     .L_ph_done
    cmp     r2, #'F'
    suble   r2, r2, #('A' - 10)
    ble     .L_ph_acc
    cmp     r2, #'a'
    blt     .L_ph_done
    cmp     r2, #'f'
    bgt     .L_ph_done
    sub     r2, r2, #('a' - 10)
.L_ph_acc:
    lsl     r1, r1, #4
    orr     r1, r1, r2
    b       .L_ph_loop
.L_ph_done:
    mov     r0, r1
    bx      lr


/* print_str(r0 = nul-terminated string) -> writes to stdout */
print_str:
    push    {r4, r7, lr}
    mov     r1, r0
    mov     r2, #0
.L_ps_len:
    ldrb    r3, [r1, r2]
    cmp     r3, #0
    addne   r2, r2, #1
    bne     .L_ps_len
    mov     r0, #1                  /* stdout */
    mov     r7, #SYS_write
    svc     #0
    pop     {r4, r7, pc}


/* print_mode_suffix(r0 = mode) -> prints "0\n", "1\n", "2\n", "3\n", or "?\n" */
print_mode_suffix:
    push    {lr}
    cmp     r0, #0
    ldreq   r0, =msg_m0
    beq     .L_pms_go
    cmp     r0, #1
    ldreq   r0, =msg_m1
    beq     .L_pms_go
    cmp     r0, #2
    ldreq   r0, =msg_m2
    beq     .L_pms_go
    cmp     r0, #3
    ldreq   r0, =msg_m3
    ldrne   r0, =msg_mq
.L_pms_go:
    bl      print_str
    pop     {pc}


/* exit_now(r0 = code) */
exit_now:
    mov     r7, #SYS_exit
    svc     #0
    b       exit_now

    .ltorg

/* =========================================================================
 * .rodata — Messages, embedded linked hooks/payload, exact stock cave bytes
 * ========================================================================= */
    .section .rodata, "a", %progbits
    .align 2
msg_usage:      .asciz "Usage: gui_patch <verify|status|install|set|unload> <pid> <base_hex> [mode:0|1|2|3]\n"
msg_ver_stock:  .asciz "OK: exact stock A6000 v3.21 viewUnified2.so verified (not installed)\n"
msg_ver_inst:   .asciz "OK: gui_min_ss v9 (HUD + ISO long-press edit mode) INSTALLED, mode="
msg_mismatch:   .asciz "FAIL: viewUnified2.so signature mismatch (wrong firmware, base, or old hook still loaded?)\n"
msg_st_stock:   .asciz "STATE=STOCK\n"
msg_st_inst:    .asciz "STATE=INSTALLED MODE="
msg_st_mismatch:.asciz "STATE=MISMATCH\n"
msg_inst_ok:    .asciz "OK: gui_min_ss v9 HUD + ISO long-press edit mode installed\n"
msg_inst_upd:   .asciz "OK: gui_min_ss v9 already installed; mode updated\n"
msg_set_ok:     .asciz "OK: gui_min_ss mode updated\n"
msg_not_inst:   .asciz "FAIL: gui_min_ss v9 is not installed yet\n"
msg_unl_ok:     .asciz "OK: restored exact stock v3.21 viewUnified2.so bytes\n"
msg_unl_already:.asciz "OK: already stock (not installed)\n"
msg_err_attach: .asciz "ERROR: ptrace ATTACH failed (need root / valid PID?)\n"
msg_err_peek:   .asciz "ERROR: ptrace PEEKTEXT failed\n"
msg_err_poke:   .asciz "ERROR: ptrace POKETEXT failed\n"
msg_m0:         .asciz "0\n"
msg_m1:         .asciz "1\n"
msg_m2:         .asciz "2\n"
msg_m3:         .asciz "3\n"
msg_mq:         .asciz "?\n"

    .align 2
ts_50ms:
    .word   0                       /* tv_sec  = 0 */
    .word   50000000                /* tv_nsec = 50 ms */

    .align 2
    .global hook_hud_bin
hook_hud_bin:
    .incbin "gui_hook_hud.bin"

    .align 2
    .global hook_dtor_bin
hook_dtor_bin:
    .incbin "gui_hook_dtor.bin"

    .align 2
    .global hook_gfe_bin
hook_gfe_bin:
    .incbin "gui_hook_gfe.bin"

    .align 2
    .global payload_bin
payload_bin:
    .incbin "gui_hook_payload.bin"
    .global payload_bin_end
payload_bin_end:

    .align 2
    .global orig_cave_bin
orig_cave_bin:
    .incbin "gui_orig_cave.bin"
    .global orig_cave_bin_end
orig_cave_bin_end:
