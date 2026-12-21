#!/bin/sh
# =============================================================================
# gui_min_ss.sh — Safe RAM-only HUD + Native Camera Controls for
# Sony ILCE-6000 (A6000) Official Firmware v3.21
#
# Patches viewUnified2.so in PID's live RAM via Linux ptrace COW (zero NAND writes):
#   - HUD label above the shutter speed ("Min.SS 1/400", "Min.SS FAST") in Sony's
#     native 28x21 font (0x0207a00e), shown whenever Min.SS is on in Still A + ISO AUTO.
#     White normally, red while editing, yellow and blinking when the live shutter
#     speed is slower than Min.SS (e.g. ISO AUTO capped at max ISO).
#   - Long-press Right D-pad (ISO, >= 400ms): start or stop editing Min.SS
#     (a short tap still opens the stock ISO menu)
#   - While editing, the S/S dial/wheel per Sony "Dial/Wheel Setup" steps Min.SS.
#     Otherwise the dial keeps its camera function (e.g. exposure compensation).
#   - Min.SS itself is turned on and off by loading and unloading from the app.
#
# Uses ONLY BusyBox applets verified on A6000 v3.21: sh, echo, cat, grep, uname
# =============================================================================

case "$0" in
    */*) SCRIPT_DIR="$(cd "${0%/*}" && pwd)" ;;
    *)   SCRIPT_DIR="$(pwd)" ;;
esac
PATCH_BIN="${SCRIPT_DIR}/gui_patch"
ISO_PARAM_DIR="/sys/module/iso_min_ss/parameters"
EXPECTED_UNAME="3.0.27_nl-rt106"

VIEW_PID=""
VIEW_BASE=""

find_view2() {
    VIEW_PID=""
    VIEW_BASE=""
    for _fv_f in /proc/[0-9]*/maps; do
        [ -r "$_fv_f" ] || continue
        _fv_line="$(grep ' r-xp 00000000 .*/usr/lib/viewUnified2\.so$' "$_fv_f" 2>/dev/null)"
        if [ -n "$_fv_line" ]; then
            _fv_p="${_fv_f#/proc/}"
            VIEW_PID="${_fv_p%/maps}"
            VIEW_BASE="${_fv_line%%-*}"
            return 0
        fi
    done
    echo "ERROR: /usr/lib/viewUnified2.so not found in /proc/*/maps."
    echo "Make sure the camera is in normal shooting mode (not playback/app)."
    return 1
}

check_env() {
    KREL="$(uname -r)"
    if [ "$KREL" != "$EXPECTED_UNAME" ]; then
        echo "FAIL: Expected kernel $EXPECTED_UNAME (got $KREL). Aborting."
        return 1
    fi
    if [ ! -f "$PATCH_BIN" ]; then
        echo "ERROR: $PATCH_BIN not found. Copy both gui_min_ss.sh and gui_patch to the same directory."
        return 1
    fi
    if [ ! -x "$PATCH_BIN" ]; then
        chmod +x "$PATCH_BIN" 2>/dev/null
    fi
    find_view2 || return 1
    return 0
}

cmd_verify() {
    echo "=== READ-ONLY A6000 v3.21 GUI RAM Verification ==="
    check_env || return 1
    echo "Kernel release  : $(uname -r)"
    echo "UI Process PID  : $VIEW_PID"
    echo "viewUnified2.so : 0x$VIEW_BASE"
    "$PATCH_BIN" verify "$VIEW_PID" "$VIEW_BASE"
}

cmd_load() {
    check_env || return 1
    echo "Installing RAM-only HUD + Dial/ISO hook into PID $VIEW_PID (viewUnified2.so @ 0x$VIEW_BASE)..."
    "$PATCH_BIN" install "$VIEW_PID" "$VIEW_BASE" 1 || return 1
    echo "Active in Still A mode + ISO AUTO while Min.SS is on:"
    echo "  - Long-press ISO (Right D-pad): start/stop editing Min.SS (short tap = normal ISO menu)"
    echo "  - While editing (red label), the S/S dial/wheel steps Min.SS (SLW-..FST+, 30\"..1/4000)"
    echo "  - 'Min.SS <ss>' shows above the shutter speed; yellow + blinking if SS is slower than Min.SS."
}

cmd_set_mode() {
    _sm_mode="$1"
    _sm_label="$2"
    check_env || return 1
    "$PATCH_BIN" set "$VIEW_PID" "$VIEW_BASE" "$_sm_mode" || {
        echo "Hint: run '$0 load' first to install the RAM hook."
        return 1
    }
    echo "GUI Min. SS HUD -> $_sm_label"
    echo "(Half-press shutter or shift exposure to refresh display.)"
}

cmd_status() {
    check_env || return 1
    echo "=== GUI Min. SS HUD & Controls Status (A6000 v3.21 RAM Mod) ==="
    echo "UI Process PID  : $VIEW_PID"
    echo "viewUnified2.so : 0x$VIEW_BASE"
    _st="$("$PATCH_BIN" status "$VIEW_PID" "$VIEW_BASE")"
    case "$_st" in
        "STATE=STOCK")
            echo "GUI Hook        : NOT LOADED (100% stock viewUnified2.so)"
            ;;
        "STATE=INSTALLED MODE=0")
            echo "GUI Hook        : LOADED, OFF (stock HUD, dials and ISO key)"
            ;;
        "STATE=INSTALLED MODE=1")
            echo "GUI Hook        : LOADED, AUTO ('Min.SS <ss>' label + long-press ISO edit mode)"
            ;;
        "STATE=INSTALLED MODE=2")
            echo "GUI Hook        : LOADED, FORCE (white 'Min.SS 1/400' preview + controls)"
            ;;
        "STATE=INSTALLED MODE=3")
            echo "GUI Hook        : LOADED, WARN (yellow blinking 'Min.SS 1/400' preview + controls)"
            ;;
        *)
            echo "GUI Hook        : $_st"
            ;;
    esac
    if [ -r "${ISO_PARAM_DIR}/ui" ]; then
        _ui="$(cat "${ISO_PARAM_DIR}/ui" 2>/dev/null)"
        _m="$(cat "${ISO_PARAM_DIR}/mode" 2>/dev/null)"
        _el="$(cat "${ISO_PARAM_DIR}/eligible" 2>/dev/null)"
        case "$_ui" in
            M*) echo "iso_min_ss.ko   : ACTIVE (mode=$_m, eligible=$_el, HUD='$_ui')" ;;
            -)  echo "iso_min_ss.ko   : READY in A+ISO AUTO (mode=0 OFF; reload from the app to turn on)" ;;
            *)  echo "iso_min_ss.ko   : INACTIVE (not Still A + ISO AUTO: mode=$_m, eligible=$_el)" ;;
        esac
    else
        echo "iso_min_ss.ko   : NOT LOADED (or older version without /parameters/ui)"
    fi
}

cmd_unload() {
    check_env || return 1
    "$PATCH_BIN" unload "$VIEW_PID" "$VIEW_BASE"
}

usage() {
    cat <<EOF
Usage: $0 <command>

RAM-only Sony A6000 v3.21 Min.SS HUD + Native Controls (zero NAND writes):
  verify    Read-only ptrace check of PID and stock v3.21 viewUnified2.so bytes
  load      Install RAM hooks in AUTO mode (HUD label + long-press ISO edit mode)
  auto      Mode 1: Live 'Min.SS <ss>' above shutter speed (Yellow+Blink if SS < Min.SS)
  force     Mode 2: Always show steady White 'Min.SS 1/400' (visual layout preview)
  warn      Mode 3: Always show Yellow + Blinking 'Min.SS 1/400' (warning preview)
  off       Mode 0: Destroy child HUD label & disable dial/ISO hooks cleanly
  status    Show live GUI hook state and iso_min_ss linkage
  unload    Atomically restore exact stock v3.21 viewUnified2.so bytes in RAM
            (Tip: run '$0 off' and half-press shutter once before unload to free child label)
EOF
}

case "$1" in
    verify) cmd_verify ;;
    load)   cmd_load ;;
    auto)   cmd_set_mode 1 "AUTO ('Min.SS <ss>' label + long-press ISO edit mode)" ;;
    force)  cmd_set_mode 2 "FORCE (steady White 'Min.SS 1/400' preview)" ;;
    warn)   cmd_set_mode 3 "WARN (Yellow + Blinking 'Min.SS 1/400' preview)" ;;
    off)    cmd_set_mode 0 "OFF (100% stock HUD & controls; half-press to free child label)" ;;
    status) cmd_status ;;
    unload) cmd_unload ;;
    *)      usage ;;
esac
