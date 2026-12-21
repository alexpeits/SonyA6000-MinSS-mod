#!/bin/sh
# =============================================================================
# autorun.sh — Safe persistent RAM-mod loader for Sony ILCE-6000 (A6000) v3.21
#
# Extracted by A6000-MinSS.apk into the app's private ext2 directory:
#   /android/data/data/com.a6000.minss/files/autorun.sh
# Triggered as native Linux root via bootin.elf UIPC (0x940005):
#   - Automatically on WBI hibernation resume (battery pull / deep off)
#   - Automatically on full cold boot (BOOT_COMPLETED)
#   - Manually via the on-camera A6000 Min.SS app ("Apply" / "Remove")
#
# Features & safety layers:
#   1. Exact kernel version check (3.0.27_nl-rt106) + existing MD5/byte checks
#   2. User auto-start toggle (files/disabled + /android/data/local/mods/disabled)
#   3. Real-NAND boot-loop dead-man guard (/android/data/local/mods/.boot_pending,
#      cleared 3s after stable load; survives hard crashes/panics)
#   4. Automatic Min.SS setting persistence across battery pulls via debounced
#      1s background watcher saving to /android/data/local/mods/min_ss.conf
#   5. Non-blocking, idempotent (safe across STR OFF/ON and repeat wakeups)
#
# Uses ONLY BusyBox v1.13.4 applets verified present on A6000 v3.21:
#   sh, echo, cat, grep, tail, insmod, rmmod, lsmod, uname, mkdir, rmdir, rm,
#   mv, chmod, sleep, touch, sync, kill, [
# =============================================================================

export PATH=/sbin:/bin:/usr/sbin:/usr/bin

case "$0" in
    */*) MODS_DIR="$(cd "${0%/*}" && pwd)" ;;
    *)   MODS_DIR="$(pwd)" ;;
esac

# Real NAND flash state dir (survives kernel panic / instant battery pull)
FLASH_DIR="/android/data/local/mods"
CONF_FILE="${FLASH_DIR}/min_ss.conf"
PARAM_DIR="/sys/module/iso_min_ss/parameters"
LOG_FILE="${MODS_DIR}/boot.log"
GUI_STATUS_FILE="${MODS_DIR}/gui_status.txt"
PENDING_FLAG="${FLASH_DIR}/.boot_pending"
DISABLED_APP="${MODS_DIR}/disabled"
DISABLED_FLASH="${FLASH_DIR}/disabled"
LOCK_DIR="/android/tmp/.minss_autorun.lock"
SAVER_PID_FILE="/android/tmp/.minss_saver.pid"
EXPECTED_UNAME="3.0.27_nl-rt106"

ACTION="$1"
[ -z "$ACTION" ] && ACTION="boot"

log() {
    echo "$1" >> "$LOG_FILE"
    chmod 644 "$LOG_FILE" 2>/dev/null
}

write_gui_status() {
    echo "$1" > "$GUI_STATUS_FILE"
    chmod 644 "$GUI_STATUS_FILE" 2>/dev/null
}

ensure_flash_dir() {
    mkdir -p "$FLASH_DIR" 2>/dev/null
    chmod 755 "$FLASH_DIR" 2>/dev/null
}

refresh_gui_status() {
    if [ ! -f "${MODS_DIR}/gui_min_ss.sh" ] || [ ! -f "${MODS_DIR}/gui_patch" ]; then
        write_gui_status "MISSING"
        return 1
    fi
    _gs_out="$(sh "${MODS_DIR}/gui_min_ss.sh" status 2>&1)"
    if echo "$_gs_out" | grep -q "GUI Hook.*: LOADED"; then
        write_gui_status "LOADED"
        return 0
    fi
    write_gui_status "NOT LOADED"
    return 1
}

wait_for_view2() {
    _w_i=0
    while [ "$_w_i" -lt 15 ]; do
        for _w_f in /proc/[0-9]*/maps; do
            [ -r "$_w_f" ] || continue
            if grep -q ' r-xp 00000000 .*/usr/lib/viewUnified2\.so$' "$_w_f" 2>/dev/null; then
                return 0
            fi
        done
        sleep 1
        _w_i=$((_w_i + 1))
    done
    return 1
}

restore_saved_setting() {
    [ -f "$CONF_FILE" ] || return 0
    [ -w "${PARAM_DIR}/mode" ] || return 0
    DEFAULT_MODE=""
    DEFAULT_SAVED_MODE=""
    DEFAULT_EV_SHIFT=""
    DEFAULT_FIXED_TV=""
    . "$CONF_FILE" 2>/dev/null
    case "$DEFAULT_EV_SHIFT" in
        -2|-1|0|1|2)
            echo "$DEFAULT_EV_SHIFT" > "${PARAM_DIR}/ev_shift" 2>/dev/null
            ;;
    esac
    case "$DEFAULT_FIXED_TV" in
        [0-9][0-9][0-9][0-9])
            if [ "$DEFAULT_FIXED_TV" -ge 2816 ] && [ "$DEFAULT_FIXED_TV" -le 7168 ]; then
                echo "$DEFAULT_FIXED_TV" > "${PARAM_DIR}/fixed_tv" 2>/dev/null
            fi
            ;;
    esac
    case "$DEFAULT_SAVED_MODE" in
        1|2)
            if [ -w "${PARAM_DIR}/saved_mode" ]; then
                echo "$DEFAULT_SAVED_MODE" > "${PARAM_DIR}/saved_mode" 2>/dev/null
            fi
            ;;
    esac
    case "$DEFAULT_MODE" in
        0|1|2)
            echo "$DEFAULT_MODE" > "${PARAM_DIR}/mode" 2>/dev/null
            log "Restored setting: mode=${DEFAULT_MODE} saved=${DEFAULT_SAVED_MODE:-2} ev=${DEFAULT_EV_SHIFT:-0} tv=${DEFAULT_FIXED_TV:-5632}"
            ;;
    esac
}

# Min.SS is switched on and off by loading and unloading the mod from the app,
# so a loaded module must always enforce it. iso_min_ss.ko starts with mode=0,
# and min_ss.conf files saved by older versions may hold mode=0 too; both are
# replaced with the remembered mode (1 = focal-length relative, 2 = fixed).
ensure_minss_on() {
    [ -w "${PARAM_DIR}/mode" ] || return 0
    _em=""
    read _em < "${PARAM_DIR}/mode" 2>/dev/null
    [ "$_em" = "0" ] || return 0
    _es=""
    read _es < "${PARAM_DIR}/saved_mode" 2>/dev/null
    case "$_es" in
        1|2) ;;
        *) _es=2 ;;
    esac
    echo "$_es" > "${PARAM_DIR}/mode" 2>/dev/null
    log "Min.SS switched on (mode=${_es})."
}

stop_saver() {
    if [ -f "$SAVER_PID_FILE" ]; then
        read _spid < "$SAVER_PID_FILE" 2>/dev/null
        if [ -n "$_spid" ] && [ -d "/proc/${_spid}" ]; then
            kill "$_spid" 2>/dev/null
        fi
        rm -f "$SAVER_PID_FILE" 2>/dev/null
    fi
}

# Debounced 1s setting watcher: zero forks during idle (uses ash builtin read),
# writes min_ss.conf to real NAND flash ONLY once after user stops dialing.
start_saver() {
    [ -r "${PARAM_DIR}/mode" ] || return 0
    if [ -f "$SAVER_PID_FILE" ]; then
        read _spid < "$SAVER_PID_FILE" 2>/dev/null
        if [ -n "$_spid" ] && [ -d "/proc/${_spid}" ]; then
            return 0
        fi
    fi
    (
        _saved=""
        if [ -r "${PARAM_DIR}/mode" ]; then
            read _m < "${PARAM_DIR}/mode" 2>/dev/null
            read _sm < "${PARAM_DIR}/saved_mode" 2>/dev/null || _sm="2"
            read _ev < "${PARAM_DIR}/ev_shift" 2>/dev/null || _ev="0"
            read _ftv < "${PARAM_DIR}/fixed_tv" 2>/dev/null || _ftv="5632"
            _saved="${_m}:${_sm}:${_ev}:${_ftv}"
        fi
        _pending=""
        while [ -r "${PARAM_DIR}/mode" ]; do
            sleep 1
            [ -r "${PARAM_DIR}/mode" ] || break
            read _m < "${PARAM_DIR}/mode" 2>/dev/null || break
            read _sm < "${PARAM_DIR}/saved_mode" 2>/dev/null || _sm="2"
            read _ev < "${PARAM_DIR}/ev_shift" 2>/dev/null || _ev="0"
            read _ftv < "${PARAM_DIR}/fixed_tv" 2>/dev/null || _ftv="5632"
            _cur="${_m}:${_sm}:${_ev}:${_ftv}"
            if [ "$_cur" = "$_saved" ]; then
                _pending=""
                continue
            fi
            if [ "$_cur" != "$_pending" ]; then
                _pending="$_cur"
                continue
            fi
            _tmp="${CONF_FILE}.tmp"
            {
                echo "DEFAULT_MODE=${_m}"
                echo "DEFAULT_SAVED_MODE=${_sm}"
                echo "DEFAULT_EV_SHIFT=${_ev}"
                echo "DEFAULT_FIXED_TV=${_ftv}"
            } > "$_tmp" 2>/dev/null
            chmod 644 "$_tmp" 2>/dev/null
            mv -f "$_tmp" "$CONF_FILE" 2>/dev/null || {
                rm -f "$CONF_FILE" 2>/dev/null
                mv "$_tmp" "$CONF_FILE" 2>/dev/null
            }
            sync
            _saved="$_cur"
            _pending=""
        done
        rm -f "$SAVER_PID_FILE" 2>/dev/null
    ) </dev/null >/dev/null 2>&1 &
    echo "$!" > "$SAVER_PID_FILE" 2>/dev/null
}

# Ensure flash state dir is world-readable so the Android UI can stat flags
ensure_flash_dir
mkdir -p /android/tmp 2>/dev/null

cleanup_lock() {
    rmdir "$LOCK_DIR" 2>/dev/null
}

# Handle read-only status query without ever blocking force/unload
if [ "$ACTION" = "status" ]; then
    if [ -d "$LOCK_DIR" ]; then
        exit 0
    fi
    refresh_gui_status
    exit 0
fi

# Acquire volatile tmpfs lock (wait up to 10s if another action is finishing)
_lk=0
while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    _lk=$((_lk + 1))
    if [ "$_lk" -ge 10 ]; then
        exit 0
    fi
    sleep 1
done

# Handle auto-start enable/disable persistence on real NAND flash
if [ "$ACTION" = "disable" ]; then
    echo "1" > "$DISABLED_FLASH" 2>/dev/null
    chmod 644 "$DISABLED_FLASH" 2>/dev/null
    sync
    cleanup_lock
    exit 0
fi
if [ "$ACTION" = "enable" ]; then
    rm -f "$DISABLED_FLASH" "$DISABLED_APP" 2>/dev/null
    sync
    cleanup_lock
    exit 0
fi

# Handle unload cleanly (stop saver first so unload's mode=0 never overwrites min_ss.conf,
# then unload GUI first and AE kernel module second)
if [ "$ACTION" = "unload" ]; then
    echo "=== A6000 Min.SS Remove (Stock) ===" > "$LOG_FILE"
    chmod 644 "$LOG_FILE" 2>/dev/null
    write_gui_status "REMOVING..."
    stop_saver
    rm -f "$PENDING_FLAG" 2>/dev/null
    if [ -f "${MODS_DIR}/gui_min_ss.sh" ]; then
        sh "${MODS_DIR}/gui_min_ss.sh" unload >> "$LOG_FILE" 2>&1
    fi
    if [ -f "${MODS_DIR}/iso_min_ss.sh" ]; then
        sh "${MODS_DIR}/iso_min_ss.sh" unload >> "$LOG_FILE" 2>&1
    fi
    refresh_gui_status
    log "Done: restored 100% stock RAM state."
    cleanup_lock
    sync
    exit 0
fi

# Start fresh concise boot log (never grows unbounded)
echo "=== A6000 Min.SS Autorun ($ACTION) ===" > "$LOG_FILE"
chmod 644 "$LOG_FILE" 2>/dev/null

KREL="$(uname -r)"
log "Kernel: $KREL"
if [ "$KREL" != "$EXPECTED_UNAME" ]; then
    log "ABORT: expected kernel $EXPECTED_UNAME"
    write_gui_status "UNSUPPORTED KERNEL"
    cleanup_lock
    exit 1
fi

# Safety checks for automatic boot mode
if [ "$ACTION" = "boot" ]; then
    if [ -e "$DISABLED_APP" ] || [ -e "$DISABLED_FLASH" ]; then
        log "SKIP: Auto-start disabled by user."
        refresh_gui_status
        cleanup_lock
        exit 0
    fi
    if [ -e "$PENDING_FLAG" ]; then
        log "ABORT: Boot-loop dead-man guard tripped (.boot_pending still set)."
        log "Open A6000 Min.SS app -> Apply Min.SS mod to clear & retry."
        refresh_gui_status
        cleanup_lock
        exit 0
    fi
fi

# Ensure executables have +x
chmod +x "${MODS_DIR}/iso_min_ss.sh" "${MODS_DIR}/gui_min_ss.sh" \
         "${MODS_DIR}/gui_patch" "${MODS_DIR}/autorun.sh" 2>/dev/null

# Check required files exist
for _req in iso_min_ss.ko iso_min_ss.sh gui_patch gui_min_ss.sh; do
    if [ ! -f "${MODS_DIR}/${_req}" ]; then
        log "ABORT: missing ${MODS_DIR}/${_req}"
        write_gui_status "MISSING FILES"
        cleanup_lock
        exit 1
    fi
done

# Fast idempotency check: if both AE and GUI are already active, ensure saver runs & exit
_ae_loaded=0
if lsmod 2>/dev/null | grep -q '^iso_min_ss '; then
    _ae_loaded=1
fi
_gui_loaded=0
if refresh_gui_status; then
    _gui_loaded=1
fi
if [ "$_ae_loaded" -eq 1 ] && [ "$_gui_loaded" -eq 1 ]; then
    rm -f "$PENDING_FLAG" 2>/dev/null
    ensure_minss_on
    start_saver
    log "OK: AE + GUI already loaded (no-op)."
    cleanup_lock
    exit 0
fi

# Arm real-NAND boot-loop dead-man switch BEFORE patching live RAM
write_gui_status "LOADING..."
touch "$PENDING_FLAG" 2>/dev/null
chmod 644 "$PENDING_FLAG" 2>/dev/null
sync

# 1. Load AE kernel module (idempotent) and restore last saved Min.SS setting
if [ "$_ae_loaded" -eq 0 ]; then
    log "[1/2] Loading iso_min_ss.ko..."
    if sh "${MODS_DIR}/iso_min_ss.sh" load >> "$LOG_FILE" 2>&1; then
        log "OK: iso_min_ss.ko loaded."
        restore_saved_setting
        ensure_minss_on
    else
        log "FAIL: iso_min_ss.sh load failed."
        rm -f "$PENDING_FLAG" 2>/dev/null
        write_gui_status "AE LOAD FAILED"
        sync
        cleanup_lock
        exit 1
    fi
else
    log "[1/2] iso_min_ss.ko already loaded."
    ensure_minss_on
fi

# 2. Wait for im.elf / viewUnified2.so, then install GUI HUD + Controls hook
if [ "$_gui_loaded" -eq 0 ]; then
    log "[2/2] Waiting for viewUnified2.so..."
    if wait_for_view2; then
        if sh "${MODS_DIR}/gui_min_ss.sh" load >> "$LOG_FILE" 2>&1; then
            log "OK: gui_patch installed."
            write_gui_status "LOADED"
        else
            log "FAIL: gui_min_ss.sh load failed."
            write_gui_status "GUI LOAD FAILED"
        fi
    else
        log "WARN: viewUnified2.so not mapped after 15s (skipped GUI hook)."
        write_gui_status "VIEW2 NOT FOUND"
    fi
else
    log "[2/2] gui_patch already installed."
fi

# 3. Start debounced background saver so live dial/ISO changes survive battery pulls
start_saver

# 4. Optional extra user scripts in /android/data/local/mods/custom.d/*.sh
if [ -d "${FLASH_DIR}/custom.d" ]; then
    for _cs in "${FLASH_DIR}/custom.d/"*.sh; do
        [ -f "$_cs" ] || continue
        log "[extra] Running $_cs..."
        sh "$_cs" >> "$LOG_FILE" 2>&1
    done
fi

cleanup_lock
sync

# Clear boot-loop dead-man switch 3 seconds after stable operation
(
    sleep 3
    rm -f "$PENDING_FLAG" 2>/dev/null
    sync
) </dev/null >/dev/null 2>&1 &

exit 0
