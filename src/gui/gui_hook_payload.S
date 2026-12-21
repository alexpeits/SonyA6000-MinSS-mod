/*
 * gui_hook_payload.S — Position-independent Thumb-2 RAM-only HUD & Native
 * Controls payload for Sony ILCE-6000 (A6000) v3.21 /usr/lib/viewUnified2.so
 *
 * Linked at cave 0x0043ba00..0x0043bfff (max 1536 bytes) alongside 28-byte RW
 * scratch at 0x004cafe0..0x004caffb (tail of viewUnified2.so anonymous .bss).
 *
 * Min.SS itself is switched on and off from the Android app, which writes
 * /sys/module/iso_min_ss/parameters/mode. This payload never turns it on or off.
 *
 * Three 4-byte-aligned hooks in viewUnified2.so:
 *   1. 0x273ae8 (ACT_IconShutterSpeed::update):
 *        Leaves the stock shutter speed label untouched and attaches a
 *        separate GEN_Label (Sony native 0x0207a01a, 24x18) above it showing
 *        the Min.SS value without the module's "Min.SS " prefix (e.g. "1/400",
 *        "FAST") whenever Min.SS is on in Still A + ISO AUTO. Colour, in
 *        priority order:
 *          - red (0x0207a004), steady, while the user is editing Min.SS
 *          - yellow (0x0207a003) with Sony's 625 ms blink when the live shutter
 *            speed is slower than the target (live_num * min_den > live_den * min_num)
 *          - green (0x0207a01f, #118800), steady, otherwise
 *   2. 0x2c62ac (ACT_IconShutterSpeed::~ACT_IconShutterSpeed):
 *        Stops the blink, destroys and frees the label, and clears
 *        g_state.saved_widget when the widget is torn down.
 *   3. 0x182400 (getFuncEvent):
 *        Acts only in Still Aperture Priority live view (funcEventMode == 4)
 *        while Min.SS is on and eligible:
 *          - Long-press Right D-pad (ISO, >= 400 ms or HW hold 0x15010094)
 *              enters or leaves edit mode and repaints the HUD. A short tap
 *              replays the stock Right D-pad press so the ISO menu still opens.
 *          - In edit mode only, the S/S dial or wheel (per Sony "Dial/Wheel
 *              Setup", BackupID 0x0107076b) steps Min.SS faster or slower.
 *              Outside edit mode the dial passes through to the camera, so a
 *              user-assigned function such as exposure compensation keeps working.
 *        Edit mode ends 5 s after the last ISO long-press or wheel step
 *        (CLOCK_MONOTONIC). The check runs whenever the label repaints or
 *        an ISO or wheel event arrives, so in a completely static scene the
 *        label can stay red until the next repaint, but the wheel already
 *        belongs to the camera again. Edit mode is also cleared whenever the
 *        label is hidden (Min.SS off, or the camera leaves Still A + ISO AUTO)
 *        and after a battery pull, because gui_patch zeroes g_state on install.
 *
 * Runtime control words in cave header:
 *   +0x00 : gui_mode      (0=OFF, 1=AUTO, 2=FORCE green preview, 3=WARN yellow+blink preview)
 *   +0x04 : payload_magic (0x4d535339 = "MSS9")
 */

    .syntax unified
    .arch   armv7-a
    .fpu    vfpv3-d16
    .thumb

/* ===== Linux ARM EABI Syscalls ===== */
    .equ SYS_read,          3
    .equ SYS_write,         4
    .equ SYS_open,          5
    .equ SYS_close,         6
    .equ SYS_clock_gettime, 263
    .equ O_RDONLY,          0
    .equ O_WRONLY,          1
    .equ CLOCK_MONOTONIC,   1

/* ===== g_state Layout (28 bytes at viewUnified2.so base + 0x004cafe0) ===== */
    .equ ST_SAVED_WIDGET,   0           /* ACT_IconShutterSpeed *this (or 0) */
    .equ ST_RIGHT_STATE,    4           /* 0=IDLE, 1=ARMED, 2=TOGGLED */
    .equ ST_DOWN_SEC,       8           /* CLOCK_MONOTONIC tv_sec of Right DOWN or last edit activity */
    .equ ST_DOWN_NSEC,      12          /* CLOCK_MONOTONIC tv_nsec of the same */
    .equ ST_CHILD_LABEL,    16          /* GEN_Label *child (or 0) */
    .equ ST_CHILD_STYLE,    20          /* 0=green, 1=yellow+blink, 2=red, 0xFF=hidden */
    .equ ST_EDIT,           24          /* 1=editing Min.SS (long-press ISO), dial steps Min.SS */
    .equ EDIT_TIMEOUT_S,    5           /* leave edit mode after 5 s without ISO or wheel activity */

/* ===== Sony A6000 v3.21 Constants ===== */
    .equ GEN_LABEL_SIZE,    0x360       /* verified sizeof(GEN_Label) = 864 bytes */
    .equ BLINK_PERIOD_MS,   625         /* native Sony warning blink period (ACT_IconShutterSpeed) */
    .equ FUNC_MODE_STILL_A, 4           /* Still Aperture Priority live view */
    .equ EV_RIGHT_BASE,     0x15010090  /* +1=UP, +2=DOWN, +4=HOLD (Right D-pad = ISO) */
    .equ EV_RIGHT_DOWN,     0x15010092
    .equ EV_DIAL_TOP_CW,    0x1507003a  /* Top Dial: 3a=CW(+), 3b=CCW(-); Rear: 4a=CW, 4b=CCW */
    .equ EV_FUNC_NOOP,      0x11012004  /* ViewManager clean swallow return value */
    .equ BKUP_DIAL_SETUP,   0x0107076b  /* 0: Top=S/S Rear=F/No., 1: Top=F/No. Rear=S/S */
    .equ LONG_PRESS_NS,     400000000   /* 400 ms */
    .equ NSEC_PER_SEC,      1000000000

    .section .text, "ax", %progbits
    .align  2

/* ===== Cave Header (8 bytes at 0x0043ba00) ===== */
    .global gui_mode
gui_mode:
    .word   1                           /* 0=OFF, 1=AUTO, 2=FORCE, 3=WARN */
    .global payload_magic
payload_magic:
    .word   0x4d535339                  /* "MSS9" version fingerprint */


/* =========================================================================
 * Hook 1 (0x273ae8): ACT_IconShutterSpeed::update -> hook_shutter_label
 *
 * Caller registers at 0x273ae8:
 *   r0..r3 : arguments to PAS_LabelFixedFont::setVariantInfo
 *   r5     : ACT_IconShutterSpeed *this
 *   r8     : live shutter numerator (e.g. 1 for 1/320, 5 for 0.5", 2 for 2")
 *   sl     : live shutter denominator (e.g. 320 for 1/320, 10 for 0.5", 1 for 2")
 *
 * Stack frame: push {r4-r8, lr} (24B) + sub sp, #48 (48B) = 72B (8-byte aligned).
 *   [sp +  0 .. sp + 31] : 32-byte ui_buf ("Min.SS 1/400\t1/400\0")
 *   [sp + 32 .. sp + 39] : 8-byte Vector2 temp for setLocalPos
 *   [sp + 40]            : saved ACT_IconShutterSpeed *this
 * ========================================================================= */
    .global hook_shutter_label
    .thumb_func
hook_shutter_label:
    push    {r4, r5, r6, r7, r8, lr}
    /* Run original PAS_LabelFixedFont::setVariantInfo first (r5, r8, sl preserved) */
    bl      sym_setVariantInfo

    sub     sp, sp, #48
    str     r5, [sp, #40]               /* save ACT_IconShutterSpeed *this */

    /* Track current ACT_IconShutterSpeed *this; destroy child if widget instance changed */
    bl      get_state_ptr
    mov     r4, r0                      /* r4 = &g_state */
    ldr     r0, [r4, #ST_SAVED_WIDGET]
    cmp     r0, r5
    beq     .L_hsl_same_wgt
    mov     r0, r4
    bl      destroy_child_label
    str     r5, [r4, #ST_SAVED_WIDGET]
.L_hsl_same_wgt:

    /* Dispatch on gui_mode */
    ldr.w   r0, gui_mode
    cmp     r0, #0
    beq     .L_hsl_destroy
    cmp     r0, #2
    beq     .L_hsl_force_white
    cmp     r0, #3
    beq     .L_hsl_force_warn
    cmp     r0, #1
    bne     .L_hsl_destroy

    /* Mode 1 (AUTO): prepend Sony's required 3-byte UTF-8 BOM (EF BB BF) at sp[0..2],
     * then read /sys/module/iso_min_ss/parameters/ui into sp[3..31].
     * (Every caller of GEN_Label::setTextDirect in viewUnified2.so prepends EF BB BF.) */
    movs    r0, #0xef
    strb    r0, [sp, #0]
    movs    r0, #0xbb
    strb    r0, [sp, #1]
    movs    r0, #0xbf
    strb    r0, [sp, #2]
    add     r0, sp, #3
    movs    r1, #28
    bl      read_ui_param               /* r0 = stripped length */
    cmp     r0, #1
    blt     .L_hsl_hide
    ldrb    r1, [sp, #3]
    cmp     r1, #'M'                    /* "Min.SS ..." starts with 'M'; "-"/"0" do not */
    bne     .L_hsl_hide

    /* Split label and target fraction at '\t': sp[0..] = "\xEF\xBB\xBFMin.SS 1/400\t1/400" */
    add     r2, sp, #3
    movs    r7, #0                      /* default style = 0 (green) */
.L_hsl_find_tab:
    ldrb    r3, [r2, #0]
    cbz     r3, .L_hsl_auto_ready       /* no tab -> display text in green */
    cmp     r3, #'\t'
    beq     .L_hsl_got_tab
    adds    r2, r2, #1
    b       .L_hsl_find_tab

.L_hsl_got_tab:
    movs    r3, #0
    strb    r3, [r2, #0]                /* NUL-terminate display label in sp[0..] */
    adds    r0, r2, #1
    bl      parse_u32_p                 /* r0 = min_num, r1 = ptr after digits */
    mov     r6, r0                      /* r6 = min_num */
    ldrb    r3, [r1, #0]
    cmp     r3, #'/'
    bne     .L_hsl_auto_ready
    adds    r0, r1, #1
    bl      parse_u32_p                 /* r0 = min_den */

    /* Check if live shutter speed is slower than Min.SS:
     *   live_num / live_den > min_num / min_den  <=>  live_num * min_den > live_den * min_num
     * Guard all four values non-zero (handles BULB and transient REL 0/0 cleanly).
     */
    cbz     r6, .L_hsl_auto_ready
    cbz     r0, .L_hsl_auto_ready
    cmp     r8, #0
    beq     .L_hsl_auto_ready
    cmp     sl, #0
    beq     .L_hsl_auto_ready
    mul     r2, r8, r0                  /* live_num * min_den (max 128,000) */
    mul     r3, sl, r6                  /* live_den * min_num (max 128,000) */
    cmp     r2, r3
    it      hi
    movhi   r7, #1                      /* slower than Min.SS -> Yellow + Blink! */

.L_hsl_auto_ready:
    /* Edit mode takes priority over the warning: steady red while editing */
    mov     r0, r4
    bl      edit_active
    cbz     r0, 1f
    movs    r7, #2
1:
    /* Show only the value: the module's label is "Min.SS <value>" at sp[3..],
     * so the value starts at sp[10]. Move the BOM to sp[7..9] over "SS " and
     * draw from sp+7. If the prefix isn't there, draw the whole label. */
    mov     r6, sp                      /* r6 = label_ptr */
    ldrb    r0, [sp, #9]
    cmp     r0, #' '
    bne     .L_hsl_render
    movs    r0, #0xef
    strb    r0, [sp, #7]
    movs    r0, #0xbb
    strb    r0, [sp, #8]
    movs    r0, #0xbf
    strb    r0, [sp, #9]
    add     r6, sp, #7
    b       .L_hsl_render

.L_hsl_force_white:
    adr.w   r6, str_preview_lbl
    movs    r7, #0                      /* green, steady */
    b       .L_hsl_render

.L_hsl_force_warn:
    adr.w   r6, str_preview_lbl
    movs    r7, #1                      /* yellow + blink */

.L_hsl_render:
    /* r4 = &g_state, r5 = shutter this, r6 = label_ptr, r7 = style (0 green, 1 yellow, 2 red) */
    mov     r0, r4
    mov     r1, r5
    bl      ensure_child_label          /* r0 = GEN_Label *lbl */
    cmp     r0, #0
    beq     .L_hsl_ret
    mov     r5, r0                      /* r5 = lbl */

    /* Compute exact Layer-space position of (0.0f, -28.0f) relative to
     * ACT_IconShutterSpeed via Widget::calcWorldPos (vtable+0x58):
     *   ARM EABI sret: r0 = &out ([sp+32]), r1 = shutter_this, r2 = &{0.0f, -28.0f} */
    add     r0, sp, #32
    ldr     r1, [sp, #40]               /* ACT_IconShutterSpeed *this */
    adr.w   r2, .L_vec_offset           /* const Vector2 { 0.0f, -28.0f } */
    ldr     r3, [r1, #0]                /* shutter->vtable */
    ldr.w   r3, [r3, #0x58]             /* Widget::calcWorldPos */
    blx     r3
    mov     r0, r5                      /* lbl */
    add     r1, sp, #32                 /* &out */
    bl      sym_setLocalPos_plt

    /* Reapply colour and blink only when the style changes, so an ongoing
     * yellow blink keeps its rhythm across repaints */
    ldr     r1, [r4, #ST_CHILD_STYLE]
    cmp     r1, r7
    beq     .L_hsl_set_text
    str     r7, [r4, #ST_CHILD_STYLE]
    mov     r0, r5
    bl      sym_stopBlink_plt           /* every style change starts from a stopped blink */
    cmp     r7, #1
    beq     .L_hsl_style_yellow

    /* Green (#118800) or red (#DD0000), both steady with Sony's black outline.
     * Red 0x0207a004 is the same style stock ACT_AutoFramePerformed passes to
     * GEN_Label::setFontStyle. */
    ldr.w   r1, .L_c_style_normal
    cmp     r7, #2
    bne     2f
    ldr.w   r1, .L_c_style_red
2:
    mov     r0, r5
    bl      sym_setFontStyle_plt
    b       .L_hsl_set_text

.L_hsl_style_yellow:
    /* Yellow (#DDDD00) with a fresh 625 ms blink. startBlink sets alpha to 0
     * straight away, so force alpha=255 (vtable+0x44, verified in libObj.so
     * GEN_Label::stopBlink) to make the warning appear immediately. */
    mov     r0, r5
    ldr.w   r1, .L_c_style_yellow
    bl      sym_setFontStyle_plt
    mov     r0, r5
    movw    r1, #BLINK_PERIOD_MS
    bl      sym_startBlink_plt
    mov     r0, r5
    movs    r1, #255
    ldr     r3, [r5, #0]
    ldr     r3, [r3, #0x44]
    blx     r3

.L_hsl_set_text:
    mov     r0, r5
    mov     r1, r6
    bl      sym_setTextDirect_plt
    /* Invoke GEN_Label::onDrawNotice (vtable+0x84) to trigger TextSprite::drawText
     * and freezeDrawText immediately (required for dynamically created labels). */
    mov     r0, r5
    ldr     r3, [r5, #0]
    ldr.w   r3, [r3, #0x84]
    blx     r3
    b       .L_hsl_ret

.L_hsl_hide:
    /* Min.SS off or ineligible: leave edit mode, keep the label allocated,
     * stop the blink and clear the text */
    movs    r1, #0
    str     r1, [r4, #ST_EDIT]
    ldr     r5, [r4, #ST_CHILD_LABEL]
    cbz     r5, .L_hsl_ret
    ldr     r1, [r4, #ST_CHILD_STYLE]
    cmp     r1, #0xff
    beq     .L_hsl_ret
    movs    r1, #0xff
    str     r1, [r4, #ST_CHILD_STYLE]
    mov     r0, r5
    bl      sym_stopBlink_plt
    mov     r0, r5
    adr.w   r1, str_empty
    bl      sym_setTextDirect_plt
    b       .L_hsl_ret

.L_hsl_destroy:
    /* gui_mode == 0 (OFF): cleanly free child GEN_Label before unload */
    mov     r0, r4
    bl      destroy_child_label

.L_hsl_ret:
    add     sp, sp, #48
    pop     {r4, r5, r6, r7, r8, pc}
    .size   hook_shutter_label, .-hook_shutter_label


/* =========================================================================
 * Child GEN_Label Lifecycle Helpers (8-byte stack aligned)
 * ========================================================================= */

/* destroy_child_label(r0 = &g_state) */
    .thumb_func
destroy_child_label:
    push    {r4, r5, r6, lr}
    mov     r4, r0
    ldr     r5, [r4, #ST_CHILD_LABEL]
    cbz     r5, .L_dcl_ret
    movs    r1, #0
    str     r1, [r4, #ST_CHILD_LABEL]
    movs    r1, #0xff
    str     r1, [r4, #ST_CHILD_STYLE]
    mov     r0, r5
    bl      sym_stopBlink_plt           /* unregister timer before destructor */
    mov     r0, r5
    bl      sym_gen_label_dtor_plt      /* ~GEN_Label() detaches from parent */
    mov     r0, r5
    bl      sym_op_del_plt              /* operator delete(lbl) */
.L_dcl_ret:
    pop     {r4, r5, r6, pc}


/* ensure_child_label(r0 = &g_state, r1 = shutter_this) -> r0 = GEN_Label * (or 0) */
    .thumb_func
ensure_child_label:
    push    {r4, r5, r6, lr}            /* 16 bytes: 8-byte aligned */
    mov     r4, r0
    mov     r5, r1
    ldr     r6, [r4, #ST_CHILD_LABEL]
    cmp     r6, #0
    bne     .L_ecl_ok

    /* Allocate & construct GEN_Label (0x360 = 864 bytes) */
    movw    r0, #GEN_LABEL_SIZE
    bl      sym_op_new_plt
    mov     r6, r0
    cmp     r6, #0
    beq     .L_ecl_ok
    bl      sym_gen_label_ctor_plt

    /* Attach directly to ACT_IconShutterSpeed's owning Layer (walk m_treeNode at +4
     * via parent at +0x0c & ~3 up to Layer->m_rootTreeNode, read m_rootWidget at +0x18,
     * then &m_layerID at +0x28, and call lbl->vtable[+0x0c] Widget::setLayerID).
     * Works whether ACT_IconShutterSpeed is directly on a Layer or nested inside a
     * container, bypasses ALL parent scissor boxes, and places lbl at topmost Z-order! */
    adds    r2, r5, #4                  /* r2 = &shutter->m_treeNode */
    ldr     r3, [r2, #0x0c]
    bics    r3, r3, #3
    beq     .L_ecl_parent_fb
.L_ecl_walk_root:
    mov     r2, r3
    ldr     r3, [r2, #0x0c]
    bics    r3, r3, #3
    bne     .L_ecl_walk_root
    ldr     r1, [r2, #0x18]             /* Layer->m_rootWidget */
    cbz     r1, .L_ecl_parent_fb
    adds    r1, r1, #0x28               /* &m_rootWidget->m_layerID (const ID*) */
    ldr     r3, [r6, #0]                /* lbl->vtable */
    ldr     r3, [r3, #0x0c]             /* Widget::setLayerID(const ID&) */
    mov     r0, r6
    blx     r3
    b       .L_ecl_attached
.L_ecl_parent_fb:
    mov     r0, r6
    mov     r1, r5
    bl      sym_setParent_plt
.L_ecl_attached:

    mov     r0, r6
    ldr.w   r1, .L_c_font_id            /* 0x02066005: FONT_UNIVERS (lang_cmn.uxc) */
    bl      sym_setFont_plt

    mov     r0, r6
    ldr.w   r1, .L_c_dir_ltr            /* 0x02066029: Direction::LTR (lang_cmn.uxc) */
    bl      sym_setDirType_plt

    mov     r0, r6
    movs    r1, #36                     /* lineGap = 36 (single line, so only spacing) */
    bl      sym_setLineGap_plt

    mov     r0, r6
    movs    r1, #0                      /* autoLine = false */
    bl      sym_setAutoLine_plt

    mov     r0, r6
    movs    r1, #0                      /* lineBreakType = 0 */
    bl      sym_setLineBreakType_plt

    mov     r0, r6
    movs    r1, #0                      /* truncation = false */
    bl      sym_setTruncation_plt

    mov     r0, r6
    movs    r1, #0                      /* scroll = false */
    bl      sym_setScroll_plt

    mov     r0, r6
    ldr.w   r1, .L_c_font_size          /* 0x0207a01a: 24px x 18px native Sony font */
    bl      sym_setFontSize_plt

    mov     r0, r6
    ldr.w   r1, .L_c_style_normal       /* 0x0207a01f: Green #118800 + Black outline */
    bl      sym_setFontStyle_plt

    mov     r0, r6
    movs    r1, #1                      /* VerticalAlign::Center */
    bl      sym_setVAlign_plt

    mov     r0, r6
    ldr.w   r1, .L_c_halign_left        /* 0x02066025: HorizontalAlign::Left (lang_cmn.uxc) */
    bl      sym_setHAlign_plt

    mov     r0, r6
    ldr.w   r1, .L_f_260                /* width = 260.0f (plenty for "1/4000") */
    ldr.w   r2, .L_f_36                 /* height = 36.0f */
    bl      sym_gen_setSize_plt

    str     r6, [r4, #ST_CHILD_LABEL]
    movs    r1, #0
    str     r1, [r4, #ST_CHILD_STYLE]   /* initialized as green, steady */

.L_ecl_ok:
    mov     r0, r6
    pop     {r4, r5, r6, pc}


/* =========================================================================
 * Hook 2 (0x2c62ac): ~ACT_IconShutterSpeed -> hook_shutter_dtor
 * Replaces `blx AppWidgetBase::deleteOwnListEv@plt` (4-byte aligned).
 * Destroys child GEN_Label and clears g_state.saved_widget when our widget dies.
 * ========================================================================= */
    .global hook_shutter_dtor
    .thumb_func
hook_shutter_dtor:
    push    {r0, r1, r2, lr}            /* 16 bytes: 8-byte aligned; [sp+0] = this */
    bl      get_state_ptr
    ldr     r1, [r0, #ST_SAVED_WIDGET]
    ldr     r2, [sp, #0]
    cmp     r1, r2
    bne     .L_dtor_stock
    movs    r1, #0
    str     r1, [r0, #ST_SAVED_WIDGET]
    bl      destroy_child_label         /* r0 is still &g_state */
.L_dtor_stock:
    ldr     r0, [sp, #0]
    bl      sym_deleteOwnList_plt
    pop     {r1, r2, r3, pc}
    .size   hook_shutter_dtor, .-hook_shutter_dtor


/* =========================================================================
 * Hook 3 (0x182400): getFuncEvent(r0 = hw_id, r1 = funcEventMode)
 * Replaces 4-byte entry `stmdb sp!, {r3-r9, lr}` with `b.w hook_get_func_event`.
 *
 * Fast-path: any event outside Still A live view (r1 != 4), or gui_mode == 0,
 * or non-(Right D-pad / Dial / Wheel) executes the displaced prologue and
 * jumps directly to getFuncEvent+4 (0x182404) with zero syscalls.
 * ========================================================================= */
    .global hook_get_func_event
    .thumb_func
hook_get_func_event:
    cmp     r1, #FUNC_MODE_STILL_A
    bne     .L_gfe_stock
    ldr.w   r2, gui_mode
    cbz     r2, .L_gfe_stock

    /* Check Right D-pad (ISO): 0x15010091 (UP), 0x15010092 (DOWN), 0x15010094 (HOLD) */
    ldr.w   r2, .L_ev_right_base
    sub     r3, r0, r2
    cmp     r3, #1
    beq     .L_gfe_right
    cmp     r3, #2
    beq     .L_gfe_right
    cmp     r3, #4
    beq     .L_gfe_right

    /* Check Top Control Dial (0x1507003a/3b) or Rear Wheel (0x1507004a/4b) */
    ldr.w   r2, .L_ev_dial_top_cw
    sub     r3, r0, r2
    cmp     r3, #1
    bls     .L_gfe_dial
    subs    r3, r3, #16
    cmp     r3, #1
    bls     .L_gfe_dial

.L_gfe_stock:
    /* Execute displaced original getFuncEvent entry instruction and continue at +4 */
    push    {r3, r4, r5, r6, r7, r8, r9, lr}
    b.w     sym_getFuncEvent_cont

/* --- Right D-pad (ISO): Long-Press Toggle vs Short-Tap Stock Replay --- */
.L_gfe_right:
    push    {r4, r5, r6, r7, r8, lr}    /* 24 bytes */
    sub     sp, sp, #24                 /* [sp+0..11]=ui_buf, [sp+12..19]=timespec */
    mov     r4, r0                      /* r4 = hw_id */
    bl      get_state_ptr
    mov     r5, r0                      /* r5 = &g_state */
    and     r6, r4, #0xf                /* 1=UP, 2=DOWN, 4=HOLD */

    cmp     r6, #2
    beq     .L_right_down
    cmp     r6, #4
    beq     .L_right_hold

    /* Case 1: 0x15010091 (UP / release) */
    ldr     r1, [r5, #ST_RIGHT_STATE]
    movs    r2, #0
    str     r2, [r5, #ST_RIGHT_STATE]
    cmp     r1, #0
    beq     .L_gfe_fallthrough
    cmp     r1, #2
    beq     .L_gfe_swallow

    /* right_state == 1: check elapsed monotonic time since DOWN */
    movs    r0, #CLOCK_MONOTONIC
    add     r1, sp, #12
    movw    r7, #SYS_clock_gettime
    svc     #0
    ldr     r0, [sp, #12]               /* now.sec */
    ldr     r1, [sp, #16]               /* now.nsec */
    ldr     r2, [r5, #ST_DOWN_SEC]
    ldr     r3, [r5, #ST_DOWN_NSEC]
    subs    r0, r0, r2
    subs    r1, r1, r3
    bge     .L_dt_ok
    subs    r0, r0, #1
    ldr.w   r2, .L_c_1e9
    add     r1, r1, r2
.L_dt_ok:
    cmp     r0, #0
    bgt     .L_right_do_toggle          /* >= 1s -> long press */
    blt     .L_right_short_replay
    ldr.w   r2, .L_c_400ms
    cmp     r1, r2
    bge     .L_right_do_toggle          /* >= 400ms -> long press */

.L_right_short_replay:
    /* Short tap (< 400ms): replay stock Right D-pad press (0x15010092, mode 4) */
    ldr.w   r0, .L_ev_right_down
    movs    r1, #4
    add     sp, sp, #24
    pop     {r4, r5, r6, r7, r8, lr}
    b       .L_gfe_stock

.L_right_down:
    /* Case 2: 0x15010092 (DOWN): arm only while Min.SS is on in Still A + ISO AUTO */
    mov     r0, sp
    movs    r1, #11
    bl      read_ui_param
    cmp     r0, #1
    blt     .L_right_down_stock
    ldrb    r1, [sp, #0]
    cmp     r1, #'M'                    /* "-" (off) or "0" (ineligible): stock ISO key */
    bne     .L_right_down_stock

    movs    r0, #CLOCK_MONOTONIC
    add     r1, sp, #12
    movw    r7, #SYS_clock_gettime
    svc     #0
    ldr     r0, [sp, #12]
    ldr     r1, [sp, #16]
    str     r0, [r5, #ST_DOWN_SEC]
    str     r1, [r5, #ST_DOWN_NSEC]
    movs    r0, #1
    str     r0, [r5, #ST_RIGHT_STATE]
    b       .L_gfe_swallow

.L_right_down_stock:
    movs    r0, #0
    str     r0, [r5, #ST_RIGHT_STATE]
    b       .L_gfe_fallthrough

.L_right_hold:
    /* Case 4: 0x15010094 (HW hold repeat) — toggle immediately while held */
    ldr     r1, [r5, #ST_RIGHT_STATE]
    cmp     r1, #0
    beq     .L_gfe_fallthrough
    cmp     r1, #2
    beq     .L_gfe_swallow
    movs    r2, #2
    str     r2, [r5, #ST_RIGHT_STATE]

.L_right_do_toggle:
    /* Enter or leave edit mode, then repaint so the label turns red or back.
     * edit_active() first drops a timed-out edit mode, so a long-press after
     * the timeout enters edit mode instead of leaving it. */
    mov     r0, r5
    bl      edit_active
    eor     r0, r0, #1
    str     r0, [r5, #ST_EDIT]
    mov     r0, r5
    bl      stamp_activity
    mov     r0, r5
    bl      refresh_hud
    b       .L_gfe_swallow

/* --- S/S Dial / Wheel: step Min.SS in edit mode, per "Dial/Wheel Setup" --- */
.L_gfe_dial:
    push    {r4, r5, r6, r7, r8, lr}    /* 24 bytes */
    sub     sp, sp, #24                 /* [sp+0..11]=ui_buf, [sp+20]=u8 dial_setup */
    mov     r4, r0                      /* r4 = hw_id (3a/3b or 4a/4b) */
    bl      get_state_ptr
    mov     r5, r0

    /* Outside edit mode the dial belongs to the camera (e.g. exposure compensation) */
    mov     r0, r5
    bl      edit_active
    cmp     r0, #0
    beq     .L_gfe_fallthrough

    /* Only step while Min.SS is on in Still A + ISO AUTO ('M...') */
    mov     r0, sp
    movs    r1, #11
    bl      read_ui_param
    cmp     r0, #1
    blt     .L_gfe_fallthrough
    ldrb    r1, [sp, #0]
    cmp     r1, #'M'
    bne     .L_gfe_fallthrough

    /* Read live Sony "Dial/Wheel Setup" BackupID 0x0107076b:
     *   0 -> Top Dial (bit 4 == 1) is S/S (Min.SS); Rear Wheel (bit 4 == 0) is Aperture
     *   1 -> Rear Wheel (bit 4 == 0) is S/S (Min.SS); Top Dial (bit 4 == 1) is Aperture
     */
    movs    r3, #0
    strb    r3, [sp, #20]
    ldr.w   r0, .L_bkup_dial_setup
    add     r1, sp, #20
    bl      sym_bkup_read_plt
    ldrb    r6, [sp, #20]               /* 0 or 1 */
    ubfx    r2, r4, #4, #1              /* 1 = Top Dial (0x3a/3b), 0 = Rear Wheel (0x4a/4b) */

    cmp     r6, #0
    bne     .L_dial_rear_is_ss
    cmp     r2, #1
    bne     .L_gfe_fallthrough
    b       .L_dial_step
.L_dial_rear_is_ss:
    cmp     r2, #0
    bne     .L_gfe_fallthrough

.L_dial_step:
    /* Bit 0: 0 = CW (+, faster), 1 = CCW (-, slower) */
    tst     r4, #1
    ite     eq
    moveq   r0, #'+'
    movne   r0, #'-'
    bl      write_ui_cmd
    mov     r0, r5
    bl      stamp_activity              /* each step restarts the edit timeout */
    mov     r0, r5
    bl      refresh_hud

.L_gfe_swallow:
    ldr.w   r0, .L_ev_noop
    add     sp, sp, #24
    pop     {r4, r5, r6, r7, r8, pc}

.L_gfe_fallthrough:
    mov     r0, r4
    movs    r1, #4
    add     sp, sp, #24
    pop     {r4, r5, r6, r7, r8, lr}
    b       .L_gfe_stock
    .size   hook_get_func_event, .-hook_get_func_event


/* =========================================================================
 * Shared PIC Helpers
 * ========================================================================= */

/* get_state_ptr() -> r0 = runtime VA of g_state (base + 0x4cafe0) */
    .balign 4
    .thumb_func
get_state_ptr:
    ldr.w   r0, .L_gsp_off
.L_gsp_pc:
    add     r0, pc
    bx      lr
    .balign 4
.L_gsp_off:
    .word   sym_g_state - (.L_gsp_pc + 4)


/* parse_u32_p(r0 = char *p) -> r0 = u32 val, r1 = ptr past last digit */
    .thumb_func
parse_u32_p:
    mov     r1, r0
    movs    r0, #0
.L_pup_loop:
    ldrb    r2, [r1, #0]
    subs    r2, r2, #'0'
    cmp     r2, #9
    bhi     .L_pup_done
    movs    r3, #10
    mla     r0, r0, r3, r2
    adds    r1, r1, #1
    b       .L_pup_loop
.L_pup_done:
    bx      lr


/* read_ui_param(r0 = dst_buf, r1 = max_len) -> r0 = stripped len (<=0 on err) */
    .thumb_func
read_ui_param:
    push    {r4, r5, r6, r7, r8, lr}    /* 24 bytes: 8-byte aligned */
    mov     r4, r0
    mov     r5, r1

    adr.w   r0, str_ui_path
    movs    r1, #O_RDONLY
    movs    r2, #0
    movs    r7, #SYS_open
    svc     #0
    cmp     r0, #0
    blt     .L_rup_fail
    mov     r6, r0

    mov     r1, r4
    mov     r2, r5
    movs    r7, #SYS_read
    svc     #0
    mov     r8, r0

    mov     r0, r6
    movs    r7, #SYS_close
    svc     #0

    mov     r0, r8
    cmp     r0, #1
    blt     .L_rup_fail

.L_rup_trim:
    cbz     r0, .L_rup_nul
    subs    r2, r0, #1
    ldrb    r3, [r4, r2]
    cmp     r3, #'\n'
    beq     .L_rup_drop
    cmp     r3, #'\r'
    bne     .L_rup_nul
.L_rup_drop:
    mov     r0, r2
    b       .L_rup_trim

.L_rup_nul:
    movs    r3, #0
    strb    r3, [r4, r0]
    pop     {r4, r5, r6, r7, r8, pc}

.L_rup_fail:
    movs    r0, #0
    pop     {r4, r5, r6, r7, r8, pc}


/* write_ui_cmd(r0 = cmd_char: '+' or '-') */
    .thumb_func
write_ui_cmd:
    push    {r4, r5, r7, lr}
    sub     sp, sp, #8
    strb    r0, [sp, #0]

    adr.w   r0, str_ui_path
    movs    r1, #O_WRONLY
    movs    r2, #0
    movs    r7, #SYS_open
    svc     #0
    cmp     r0, #0
    blt     .L_wuc_done
    mov     r4, r0

    mov     r1, sp
    movs    r2, #1
    movs    r7, #SYS_write
    svc     #0

    mov     r0, r4
    movs    r7, #SYS_close
    svc     #0

.L_wuc_done:
    add     sp, sp, #8
    pop     {r4, r5, r7, pc}


/* stamp_activity(r0 = &g_state): record now (CLOCK_MONOTONIC) as the last
 * edit-mode activity, in the same slot the long-press timer uses. */
    .thumb_func
stamp_activity:
    push    {r4, r5, r7, lr}            /* 16 bytes: 8-byte aligned */
    sub     sp, sp, #8                  /* struct timespec */
    mov     r4, r0
    movs    r0, #CLOCK_MONOTONIC
    mov     r1, sp
    movw    r7, #SYS_clock_gettime
    svc     #0
    ldr     r0, [sp, #0]
    ldr     r1, [sp, #4]
    str     r0, [r4, #ST_DOWN_SEC]
    str     r1, [r4, #ST_DOWN_NSEC]
    add     sp, sp, #8
    pop     {r4, r5, r7, pc}


/* edit_active(r0 = &g_state) -> r0 = 1 if editing, else 0.
 * Leaves edit mode once EDIT_TIMEOUT_S have passed since the last ISO or
 * wheel activity. If the clock can't be read, edit mode is kept. */
    .thumb_func
edit_active:
    push    {r4, r5, r7, lr}            /* 16 bytes: 8-byte aligned */
    sub     sp, sp, #8                  /* struct timespec */
    mov     r4, r0
    ldr     r0, [r4, #ST_EDIT]
    cbz     r0, .L_ea_ret               /* not editing: return 0 */
    movs    r0, #CLOCK_MONOTONIC
    mov     r1, sp
    movw    r7, #SYS_clock_gettime
    svc     #0
    cbnz    r0, .L_ea_yes
    ldr     r0, [sp, #0]                /* now.sec */
    ldr     r1, [sp, #4]                /* now.nsec */
    ldr     r2, [r4, #ST_DOWN_SEC]
    ldr     r3, [r4, #ST_DOWN_NSEC]
    subs    r0, r0, r2                  /* whole seconds elapsed, */
    cmp     r1, r3
    it      lt
    sublt   r0, r0, #1                  /* borrowing when nsec went backwards */
    cmp     r0, #EDIT_TIMEOUT_S
    blt     .L_ea_yes
    movs    r0, #0
    str     r0, [r4, #ST_EDIT]          /* timed out */
    b       .L_ea_ret
.L_ea_yes:
    movs    r0, #1
.L_ea_ret:
    add     sp, sp, #8
    pop     {r4, r5, r7, pc}


/* refresh_hud(r0 = &g_state): immediately repaint ACT_IconShutterSpeed if valid */
    .thumb_func
refresh_hud:
    ldr     r0, [r0, #ST_SAVED_WIDGET]
    cbz     r0, .L_rh_done
    b.w     sym_shutter_update
.L_rh_done:
    bx      lr


/* =========================================================================
 * Constant & String Pool (kept within +/- 4KB PC-relative reach)
 * ========================================================================= */
    .align  2
.L_ev_right_base:   .word EV_RIGHT_BASE       /* 0x15010090 (pool marker for verifier) */
.L_ev_right_down:   .word EV_RIGHT_DOWN       /* 0x15010092 */
.L_ev_dial_top_cw:  .word EV_DIAL_TOP_CW      /* 0x1507003a */
.L_ev_noop:         .word EV_FUNC_NOOP        /* 0x11012004 */
.L_bkup_dial_setup: .word BKUP_DIAL_SETUP     /* 0x0107076b */
.L_c_1e9:           .word NSEC_PER_SEC        /* 1000000000 */
.L_c_400ms:         .word LONG_PRESS_NS       /* 400000000 */

/* Native Sony style_cmn.uxc / lang_cmn.uxc resource IDs & child label geometry */
.L_c_font_id:       .word 0x02066005          /* FONT_UNIVERS (lang_cmn.uxc, matches PAS_LabelFixedFont) */
.L_c_font_size:     .word 0x0207a01a          /* 24px x 18px native Sony HUD size */
.L_c_style_normal:  .word 0x0207a01f          /* Green #118800 + Black outline (style_cmn.uxc entry 0x1f) */
.L_c_style_yellow:  .word 0x0207a003          /* Yellow #DDDD00 + Black outline */
.L_c_style_red:     .word 0x0207a004          /* Red #DD0000 + Black outline (style_cmn.uxc entry 4) */
.L_c_halign_left:   .word 0x02066025          /* HorizontalAlign::Left (lang_cmn.uxc) */
.L_c_dir_ltr:       .word 0x02066029          /* Direction::LTR (lang_cmn.uxc, matches PAS_LabelFixedFont) */
.L_f_260:           .word 0x43820000          /* 260.0f width */
.L_f_36:            .word 0x42100000          /* 36.0f height */
.L_vec_offset:      .word 0x00000000          /* 0.0f local x offset */
                    .word 0xc1e00000          /* -28.0f local y offset above shutter speed */

    .align  2
str_preview_lbl:
    .byte   0xef, 0xbb, 0xbf                  /* UTF-8 BOM required by GEN_Label::setTextDirect */
    .asciz  "1/400"
    .align  2
str_empty:          .asciz ""
    .align  2
str_ui_path:        .asciz "/sys/module/iso_min_ss/parameters/ui"
    .align  2
