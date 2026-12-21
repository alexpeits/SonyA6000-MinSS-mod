# Sony A6000 (ILCE-6000) v3.21 — Reverse Engineering & Technical Reference

All addresses, struct offsets, ABI layouts, and behaviors below were verified directly against unpacked **Sony ILCE-6000 (A6000) official firmware v3.21** binaries and confirmed on live A6000 v3.21 hardware unless explicitly marked as pending live verification.

Unpacked firmware root (gitignored):
`firmware/unpacked/a6000_321/firmware.tar_unpacked/0700_part_image/dev/`

---

## 1. Target System & Memory Architecture

| Component | Details |
|---|---|
| Model / Firmware | Sony ILCE-6000 (A6000), official v3.21 |
| Linux Kernel | `3.0.27_nl-rt106 SMP preempt mod_unload ARMv7` (`nflasha3/vmlinux.bin`) |
| Camera RTOS (`ORIL`) | `nflasha3/av-cam.bin`, mapped in Linux kernel space at **VA `0x43541000` = PA `0x83541000`** (`PA = VA + 0x40000000`) |
| Native UI Host | `/usr/bin/im.elf` (typically **PID `148`** on WBI boot), loads `/usr/lib/viewUnified2.so` (typically at **`0x1667c000`**) |
| Android Subsystem | Android 2.3.7 running in `/bin/busybox chroot /android /init` (PlayMemories Camera Apps) |
| Root Shell | BusyBox v1.13.4 (`ash`); verified applets: `sh`, `echo`, `cat`, `dd`, `md5sum`, `cut`, `grep`, `tail` (via `/bin/busybox tail`), `dmesg`, `insmod`, `rmmod`, `lsmod`, `uname`, `mkdir`, `rmdir`, `rm`, `mv`, `cp`, `chmod`, `sleep`, `touch`, `sync`, `kill`, `[` (`df` and `head` do NOT exist) |

---

## 2. AE Kernel Module (`src/ae/iso_min_ss.S` → `patch/iso_min_ss.ko`)

### 2.1 Verified `av-cam.bin` Addresses & Signatures

| Symbol / Site | VA | PA | Verified Details |
|---|---:|---:|---|
| `ORIL` magic | `0x43541004` | `0x83541004` | `0x4c49524f` (`"ORIL"`), MD5 of 4 bytes: `6800fd6280b5c1daaae0f253a447ebd8` |
| `GetMinSS(ae_ctx)` hook | `0x438df240` | `0x838df240` | Thumb-2 entry. Stock 8 bytes: `0x4606b5f7`, `0xfbf3f242` (`push {r0-r2,r4-r7,lr}; mov r6, r0; bl 0x43b21a2e`), MD5: `45152241ff6c85759f5bdf426b6b7c9c` |
| Hook continuation | `0x438df248` | — | Thumb-2 target `0x438df249` (after displaced 8 bytes) |
| `get_effective_mode(ae_ctx)` | `0x43b21a2e` | — | Thumb-2 target `0x43b21a2f`. Returns `0=P, 1=A, 2=S, 3=M, 4..44=iAuto/SCN` |
| Sony FL→Tv table lookup | `0x43830180` | — | Thumb-2 target `0x43830181`. 27-entry focal-length → APEX Tv lookup (`0x1000..0x1a00`, roughly `1/FL` rounded to Sony stops) |

Hook veneer written at `0x438df240` (8 bytes, patched atomically inside `stop_machine()`):
```arm
ldr.w pc, [pc, #0]    @ 0xf000f8df (Thumb-2)
.word hook_get_min_ss @ ARM32 handler (bit 0 = 0)
```
Cache maintenance inside `stop_machine()`: calls `cpu_cache.coherent_kern_range` (`cpu_cache + 0x10`), then ARMv7 SMP broadcast `ICIALLUIS` (`mcr p15, 0, r0, c7, c1, 0`) + `dsb` + `isb`.

### 2.2 Verified `ae_ctx` Offsets & Focal Length Finding

| Offset | Type | Meaning |
|---:|---|---|
| `+0x2bc` | `uint32` | Movie mode flag: Movie iff `1 <= val <= 3` (still mode otherwise) |
| `+0x328` | `uint32` | ISO setting: **`0` = ISO AUTO**, non-zero = manual ISO |
| `+0x51c` | `uint16` | **35mm-equivalent focal length in mm** (NOT raw APS-C FL!) |

> **Critical live-verified finding (`[ae_ctx + 0x51c]`):** Sony's E-mount lens driver on A6000 already converts APS-C focal length by 1.5× before storing it at `+0x51c`. Tested live with a 35mm f/1.8 lens: `Last FL : 53mm`. **Do NOT apply another 1.5× crop multiplier.** Unchipped/manual lenses report `0` (and we guard `FL == 0 || FL >= 0x8000` against `0xFFFF` adapter sentinels, defaulting to `1/60s` = `0x1600`).

### 2.3 Shutter Speed APEX Tv Encoding

* `0x0100` = 1 EV stop (`0x55` / `0xaa` = 1/3 stops).
* Hardware bounds enforced: **`TV_MIN_30S = 0x0b00` (`30"`)** to **`TV_MAX_4000 = 0x1c00` (`1/4000s`)**.
* Baseline examples: `0x1000 = 1"`, `0x1500 = 1/30s`, `0x1600 = 1/60s`, `0x1700 = 1/125s`, `0x1800 = 1/250s`, `0x1a00 = 1/1000s`, `0x1c00 = 1/4000s`.
* Stock A6000 E-mount AE clamps Auto ISO shutter speed to `[1/60s, 1/500s]`; our REL (`mode=1`) and FIXED (`mode=2`) modes bypass that artificial clamp while still respecting `[30", 1/4000s]` and flash sync limits.

### 2.4 Kernel Module ABI & Sysfs Interface

* Kernel 3.0.27 `struct module` (`.gnu.linkonce.this_module`, verified against `liro.ko`):
  * Total size `0x12c`, `name[60]` at `+0x00c`, `init_module` at `+0x0bc`, `cleanup_module` at `+0x124`.
  * Exact `vermagic`: `3.0.27_nl-rt106 SMP preempt mod_unload ARMv7 ` (note trailing space!).
* `struct kernel_param` (`__param`): 10 entries × 16 bytes each.
* Sysfs parameters under `/sys/module/iso_min_ss/parameters/`:
  * Writable (`0666`): `mode` (`0=OFF, 1=REL, 2=FIXED`), `ev_shift` (`-2..+2`, clamped `[-4, +4]`), `fixed_tv`, `saved_mode` (`1=REL, 2=FIXED`, toggle memory at `cfg_block + 0x24`), `ui`
  * Read-only (`0444`): `hits`, `last_mode`, `last_fl`, `last_tv`, `eligible`
* **`ui` parameter protocol (`0666`, custom `param_ops_ui`):**
  * **Read:**
    * `"0\n"` → not eligible (outside Still `A` + ISO AUTO)
    * `"-\n"` → eligible, Min.SS is OFF
    * `"<label>\t<min_num>/<min_den>\n"` → eligible & active (e.g. `"Min.SS 1/400\t1/400\n"`, `"Min.SS FAST\t1/125\n"`).
  * **Write:**
    * `"T"` → toggle ON/OFF when eligible (restores `saved_mode`, defaults to `mode=2` / `1/60s` if never enabled).
    * `"+"` / `"-"` → step faster/slower across the ordered dial table (5 REL presets `SLW-`..`FST+` + 39 dial-enabled fixed stops out of 52 total entries).
  * **Cached `p_base_tv` (`cfg_block + 40`):** updated on every eligible Still `A` + ISO AUTO AE tick (even while OFF or FIXED) so `ui_set` immediately updates `OFF_LAST_TV = clamp(base_tv + ev_shift * 0x100)` when toggling/stepping REL presets — ensuring instant Yellow+Blink feedback even in static scenes.

---

## 3. GUI HUD & Native Controls (`src/gui/` → `patch/gui_patch`, v9 / `"MSS9"`)

### 3.1 `viewUnified2.so` Memory Layout & Hooks

* **Code cave:** `viewUnified2.so + 0x0043ba00..0x0043bfff` (`1536 B` max; `MSS9` uses `1432 B`, `104 B` free).
  * Cave header (`+0x00`): `gui_mode` (`0=OFF, 1=AUTO, 2=FORCE green, 3=WARN yellow+blink`)
  * Cave header (`+0x04`): `payload_magic` = `0x4d535339` (`"MSS9"`)
* **RW scratch (`g_state`, 28 B):** `viewUnified2.so + 0x004cafe0..0x004caffb` (tail of anonymous `.bss` page ending at `0x4cb000`; `4 B` free):
  * `+0`: `saved_widget` (`ACT_IconShutterSpeed *`)
  * `+4`: `right_state` (`0=IDLE, 1=ARMED, 2=TOGGLED`)
  * `+8`: `down_sec`, `+12`: `down_nsec` (`CLOCK_MONOTONIC` of the last Right D-pad `DOWN`, long-press toggle or edit-mode wheel step; used both for the 400 ms long-press and the edit timeout)
  * `+16`: `child_label` (`GEN_Label *`)
  * `+20`: `child_style` (`0=green, 1=yellow+blink, 2=red, 0xFF=hidden`)
  * `+24`: `edit` (`1` while editing Min.SS after an ISO long-press). `edit_active()` clears it once `EDIT_TIMEOUT_S` (5 s) have passed since `down_sec`/`down_nsec`. It runs on every label repaint and every ISO or wheel event; there is no timer, so in a static scene the label can stay red past the timeout until the next repaint, though the wheel already belongs to the camera again. Also cleared whenever the label hides. `gui_patch` zeroes all 7 words on install and unload, which covers battery pulls. v7 tried to clear the flag on power switch off/on by watching `CLOCK_BOOTTIME` run ahead of `CLOCK_MONOTONIC`; on hardware the camera still woke up in edit mode, so v8 removed it.
* **Three atomic 4-byte hooks (linked via `src/gui/view2_link.S` + `src/gui/view2_hook.ld`):**
  1. **`0x273ae8` (`ACT_IconShutterSpeed::update`):** replaces `bl PAS_LabelFixedFont::setVariantInfo` (`0x2ed714`) with `bl hook_shutter_label`. Preserved regs at call site: `r5 = ACT_IconShutterSpeed *this`, `r8 = live_num`, `sl = live_den`.
  2. **`0x2c62ac` (`~ACT_IconShutterSpeed`):** replaces `blx AppWidgetBase::deleteOwnListEv@plt` (`0x0e6d6c`) with `bl hook_shutter_dtor` (stops blink, calls `~GEN_Label`, frees `child_label`, clears `saved_widget`).
  3. **`0x182400` (`getFuncEvent(hw_id, funcEventMode)`):** replaces `stmdb sp!, {r3-r9, lr}` with `b.w hook_get_func_event` (fast-path executes displaced prologue and jumps to `0x182404` for everything outside Still `A`).

### 3.2 Native Controls Constants (`viewUnified2.so`)

| Constant | Value | Meaning |
|---|---:|---|
| `FUNC_MODE_STILL_A` | `4` | `funcEventMode` in Still Aperture Priority live view |
| `EV_RIGHT_BASE` | `0x15010090` | Right D-pad (`ISO`): `+1`=UP, `+2`=DOWN, `+4`=HOLD |
| `EV_DIAL_TOP_CW` | `0x1507003a` | Top Dial: `3a`=CW (`+`), `3b`=CCW (`-`); Rear Wheel: `4a`=CW, `4b`=CCW |
| `EV_FUNC_NOOP` | `0x11012004` | Clean event-swallow return code for `ViewManager` |
| `BKUP_DIAL_SETUP` | `0x0107076b` | Read via `Backup_read`: `0` → Top=S/S Rear=F/No.; `1` → Top=F/No. Rear=S/S |
| `LONG_PRESS_NS` | `400000000` | 400 ms hold threshold (`SYS_clock_gettime` `CLOCK_MONOTONIC`) |

* **On/off:** only from the app. `autorun.sh` sets `mode` to `saved_mode` (default `2`) after every load, so a loaded module always enforces Min.SS. The payload never writes `"T"`.
* **Long-press ISO:** only while `ui` starts with `'M'` (Min.SS on and eligible); otherwise the key is fully stock. `DOWN` arms the timer and swallows; `HOLD` or `UP` ≥ 400 ms flips `g_state.edit` and calls `ACT_IconShutterSpeed::update` (`0x273820`) for an instant repaint. Short tap (`UP` < 400 ms) replays stock Right D-pad `DOWN` to open the normal ISO menu.
* **Dial/Wheel:** only intercepts the S/S dial/wheel (per `BKUP_DIAL_SETUP`) while `g_state.edit == 1` and `ui` starts with `'M'`. Writes `"+"`/`"-"` and repaints the HUD. Outside edit mode the event passes through untouched, so a camera-assigned function such as exposure compensation keeps working.

### 3.3 Hard-Won `GEN_Label` Rendering Traps (DO NOT REGRESS!)

Every one of these caused invisible text or crashes until verified in stock `viewUnified2.so` callers (`0x2ef040`, `0x310964`, `0x316b20`) and confirmed on live hardware:

1. **Mandatory 3-byte UTF-8 BOM (`0xEF 0xBB 0xBF`):** `GEN_Label::setTextDirect(const char*)` silently renders **nothing** unless the string begins with `\xEF\xBB\xBF`. Every single stock caller in `viewUnified2.so` prepends `EF BB BF`.
2. **Attach directly to owning `Layer`, NOT as a child of `ACT_IconShutterSpeed`:** `setParent(lbl, shutter)` gets clipped by `ACT_IconShutterSpeed`'s scissor box when positioned above it. Instead:
   * Walk `shutter->m_treeNode` (`shutter + 0x04`) via `parent = [node + 0x0c] & ~3` until root (`Layer->m_rootTreeNode`).
   * Read `m_rootWidget = [root + 0x18]`, take `&m_layerID = m_rootWidget + 0x28`.
   * Call `lbl->vtable[+0x0c]` (`Widget::setLayerID(const ID&)`). This bypasses all parent scissor boxes and puts `lbl` at topmost Z-order.
3. **Layer-space positioning via `Widget::calcWorldPos` (`vtable[+0x58]`):**
   * Uses ARM EABI **`sret`**: `r0 = &Vector2_out`, `r1 = shutter_this`, `r2 = &Vector2{0.0f, -28.0f}`.
   * Then pass `&Vector2_out` to `setLocalPos` (`0x0e9668`).
4. **Call `GEN_Label::onDrawNotice` (`vtable[+0x84]`)** immediately after `setTextDirect` so dynamically allocated labels execute `TextSprite::drawText` + `freezeDrawText`.
5. **Exact Sony native `GEN_Label` configuration (`sizeof(GEN_Label) = 0x360` = 864 B; sizes decoded from `style_cmn.uxc`):**
   * Font: `0x02066005` (`FONT_UNIVERS`)
   * Size: `0x0207a01a` (`24×18 px` with `0x0200` black HUD outline). Other native sizes: `0x0207a018` `22×16` (tried in v7, too small), `0x0207a00e` `28×21` (used up to v6).
   * Direction: `0x02066029` (LTR), HAlign: `0x02066025` (Left), VAlign: `1` (Center)
   * Style normal: green `0x0207a01f` (`#118800` + black outline). White `0x0207a000` (`#DDDDDD`) was used up to v6. No `.uxc` file in the firmware defines a blue text style, and `GEN_Label` has no colour setter besides `setFontStyle(id)`.
   * Style Yellow: `0x0207a003` (`#DDDD00` + black outline) + `startBlink(625)` ms
   * `lineGap = 36`, `autoLine = 0`, `lineBreakType = 0`, `truncation = 0`, `scroll = 0`, size `260.0f × 36.0f`.
6. **Blink and colour changes (verified in `libObj.so` `GEN_Label::startBlink` `0x11ac7c` / `stopBlink` `0x11a4c4` / `WidgetSystem::addTimer` `0x5b2698`):**
   * `startBlink(625)` records `start_ms = now`, schedules ticks at `+625 ms, +1250 ms, ...`, and immediately sets `alpha = 0` (`(0 / 625) & 1 == 0`) via `vtable[+0x44]`.
   * Colour is reapplied only when `child_style` changes. Every change calls `stopBlink()` first. Yellow then calls `setFontStyle(yellow)` → `startBlink(625)` → `lbl->vtable[+0x44](lbl, 255)` so the warning appears at once instead of starting invisible. Green and red are steady.
   * **Red `0x0207a004`** is `style_cmn.uxc` entry 4 (`#DD0000` + black outline, same record layout as white entry 0 and yellow entry 3). Stock `ACT_AutoFramePerformed` passes it to `GEN_Label::setFontStyle` through a `PAS_LabelCustom` wrapper (`0x26fa28` → `0x31b57e`). In the `.uxc` file the record ID carries a `0x26` type byte (`0x2607a004`).
7. **Warn comparison:** `live_num * min_den > live_den * min_num` (all 4 guarded non-zero; max product 128,000, zero 32-bit overflow risk).
8. **ARM32 PLT veneers in `view2_link.S`:** Many PLT stubs in `viewUnified2.so` have 4-byte Thumb-to-ARM veneers immediately preceding the ARM32 PLT entry; every symbol in `src/gui/view2_link.S` points to the verified ARM32 PLT address so `arm-linux-gnu-ld` emits `blx` properly.

---

## 4. Storage, Boot Chain, WBI Hibernation & Persistence Findings

### 4.1 NAND Partition Map (`0100_config/mount.conf` & `/sbin/init` `mnts`)

| Device | Mount Point | FS / Mode | Size | Notes |
|---|---|---|---:|---|
| `/dev/dnflasha7` | `/` | RO LDEC ext2 | ~4.2 MB (6.4 MB unpacked) | Rootfs — **DO NOT REFLASH** |
| `/dev/dnflasha15` | `/usr` | RO LDEC ext2 | ~105 MB (155 MB unpacked) | Camera binaries/libs/kmods — **DO NOT REFLASH** |
| `/dev/dnflasha16` | `/android/system` | RO LDEC ext2 | ~87 MB (112 MB unpacked) | Android system — **DO NOT REFLASH** |
| `/dev/nflasha5` | `/wbi` | Raw `WBI1` | ~63 MB (42.3 MB image) | **Factory SSBoot hibernation snapshot** — **DO NOT MODIFY** |
| **`/dev/nflasha17`** | **`/android/data`** | **RW VFAT (`posix_attr,uid=1000,gid=1000,umask=0`)** | **~104.6 MB (~100 MB)** | **Recommended persistent location for `/android/data/local/mods/`** (our entire `patch/` is ~36 KB) |
| `/dev/nflasha2` | `/setting` | RW VFAT (`posix_attr`) | ~13.6 MB | Camera calibration & `Backup.bin`, `init_bk.bak`, `updater/`, `mode/` |
| `/dev/nflasha10` | `/tmp` | RW VFAT (`posix_attr`) | ~5.2 MB | **GOTCHA: `/tmp` is persistent NAND VFAT, NOT `tmpfs`!** Use `/android/tmp` or `/dev` (or `lsmod`/marker check) for volatile per-boot state. |
| `/dev/nflasha11` | `/log` | RW VFAT | ~6.3 MB | Persistent logs |
| `/dev/nflasha18` | `/lens` | RW VFAT | ~21.0 MB | Lens data |
| `/dev/nflasha8` | compswap | Raw | 60,000 KB | Swap backing |

### 4.2 Power Cycles: STR vs. WBI Hibernation vs. Cold Boot

1. **Power switch OFF → ON (battery stays in):** **Suspend-to-RAM (STR)**. DRAM stays powered; `iso_min_ss.ko` and `gui_patch` remain loaded automatically.
2. **Battery pull → reinsert → ON:** Sony's bootloader loads the 42 MB **`WBI1` hibernation snapshot** from `/dev/nflasha5` straight into RAM (~1 s boot) and jumps to `k_upm_resume()`.
   * Evidence: `nflasha5` starts with `WBI1`; `im.elf` came up at identical `PID 148` and `viewUnified2.so @ 0x1667c000` across 11/11 live battery-pull runs.
   * **Crucial implication:** `/sbin/init`, `bootin.elf` startup, and `s_start_android.sh` are **completely skipped on WBI resume!**
3. **Full cold boot (only if WBI is absent/dropped):** Runs `/sbin/init` (`nflasha3/initrd.img` and `nflasha7/sbin/init` are byte-identical MD5 `95d4544e9e9f1497326fe7b82a469e62`, unstripped with full symbol names).

### 4.3 Two Discovered Zero-Flash-Mod Persistence Vectors

#### Vector A (Implemented & Live-Verified — works on BOTH WBI Resume AND Cold Boot)
Verified in `nflasha15/lib/libIMDB.so`, `nflasha15/lib/libSyncAndroid.so`, `nflasha16/framework/services.odex`, `nflasha15/bin/bootin.elf`, `extras/apks/OpenMemories-Tweak-release-0.11.apk` (`lib/armeabi/libtweak.so`), and live A6000 v3.21 hardware:

1. On WBI resume (`im_type=8`, after battery pull / deep power-off), `im.elf` (`libIMDB.so` module table) calls `SyncAndroid_res()` / `SyncAndroid_act()`, which mounts `/dev/nflasha17` (`/android/data`), restores `bk1.bak` to `/dev/ram8` (`/android/data/data`, ext2) & `/dev/ram9` (`/android/data/system`, ext2), and signals Android's `SyncAndroidService.Resume(8)`. (Normal power switch OFF/ON uses STR `im_type=4`, where RAM survives natively and `syncAppsFromFilesystemToRam` is skipped.)
2. `SyncAndroidService.Resume(8)` (`0x7ea20`) calls `PackageManagerService.syncAppsFromFilesystemToRam("/data/app /data/app-private")` (`0x75e58`).
3. Because the factory WBI snapshot has no user APKs in `PackageManagerService`'s in-RAM map, `scanDirWithB` (`0x6cb7c`) discovers every APK in `/data/app` and broadcasts:
   * **`PackageManagerService.intent.action.ACTION_PACKAGE_LIST_ADDED`** via `sendPackageBroadcast(action, pkg=null, extras, requiredPermission=null)` — **unprotected, no `<data>` URI needed!**
   * On full cold boot, standard **`android.intent.action.BOOT_COMPLETED`** fires.
4. `patch/A6000-MinSS.apk` (Android 2.3.7 API 10, DEX 035, v1 JAR SHA-1 signature, 48×48 PNG bitmap launcher icon for `ScalarALauncher` compatibility):
   * Bundles `iso_min_ss.ko`, `iso_min_ss.sh`, `gui_patch`, `gui_min_ss.sh`, `autorun.sh`, and a SHA-256 `version.txt` inside `assets/mods/`.
   * **VFAT `uid=1000,posix_attr` trap (live-discovered & solved):** Because `/android/data` (`/dev/nflasha17`) is VFAT with `uid=1000,gid=1000,posix_attr`, Java `File.mkdirs()` from an unprivileged app UID (`100xx`) creates directories with mode `0700` owned by `uid=1000`, immediately locking the app out with `EACCES`. Therefore `ModDeployer` extracts payloads into the app's own ext2 directory (`context.getFilesDir()` = `/android/data/data/com.a6000.minss/files/`, cleaned automatically on uninstall), while `autorun.sh` runs as native Linux `root` and manages real-NAND state files in `/android/data/local/mods/` (`chmod 755`).
   * `lib/armeabi/libminss_ipc.so` (SysV `DT_HASH`, `-z norelro`, `-z now`, `-Bsymbolic`, `DT_NEEDED: libosal_uipc.so` only) calls `osal_valloc_msg_wait(0x0094020a, &msg, len+5, 1)` → writes `0x00940005` + cmd → `osal_snd_msg(0x0094020a, msg)` to invoke `bootin.elf` (`0x9ba8`) `system()` asynchronously (`&`) as native Linux `root`.
   * `autorun.sh` runs a debounced 1 s background saver (using BusyBox `ash` builtin `read` on `/sys/module/iso_min_ss/parameters/{mode,saved_mode,ev_shift,fixed_tv}`) that atomically writes `/android/data/local/mods/min_ss.conf` once dialing stops, restoring exact ON/OFF and speed settings across battery pulls.
5. **Recovery:** Native camera (`im.elf`) boots independently of Android; uninstalling `A6000 Min.SS` from *Application Management* (or running *Menu → Setup → Setting Reset → Initialize*) restores factory stock.

#### Vector B (Cold-Boot Only — verified in unstripped `/sbin/init` + `bootin.elf`)
* In `/sbin/init`: `check_oreore2()` → `check_mode_file()` (`0x9088`) opens `/setting/mode/dmode`. If it exists, it sets `is_oreore_env = 1` (`0x144bc`). Writing `"3\n"` (same as `/usr/bin/change_mode.sh 3`) sets ZERO debug flags in `/sbin/init` and matches `bootin.elf`'s exact default (`"3 "` at `0x12aa0`, full APP boot `"s g r u l i a "`).
* When `is_oreore_env == 1`, `/sbin/init` calls `set_oreore_env()` (`0x9568`), which `mmap`s **`/setting/env.txt`** and calls `putenv()` inside PID 1 BEFORE spawning `bootin.elf`, `s_start_android.sh`, `net_cmdd.elf`, and `shell_loop_pvt` (`/bin/ash --login`).
* Setting `PATH=/android/data/local/mods/bin:/sbin:/bin:/usr/sbin:/usr/bin:/devel/usr/bin` intercepts the bare `insmod /usr/kmod/usbg_adb.ko` in `s_start_android.sh` (right after `/dev/nflasha17` is mounted on `/android/data`).
* **Limitation:** Does **NOT** execute on WBI resume (`nflasha5`); only runs on full cold boots.

### 4.4 Anti-Brick Safeguards for Persistence
1. **Idempotent, non-blocking background execution** (`autorun.sh` exits immediately if mods already loaded; waits for `viewUnified2.so` before calling `gui_patch`; volatile lock lives in `/android/tmp/.minss_autorun.lock`).
2. **Boot-loop dead-man switch:** Writes `/android/data/local/mods/.boot_pending` on real NAND flash before loading mods and clears it 3 s after stable run; if still present on next boot, all mods are skipped automatically until cleared via the app.
3. **Recovery:** Uninstalling the app or running Sony's *Setting Reset → Initialize* restores factory stock.

---

## 5. Display Framebuffers (`grm_ma.ko` — Live-Verified Screenshot Pipeline)

The A6000 does **not** use `/dev/fb0` or `/dev/graphics/fb0` (both return `ENXIO`). Both native Sony UI and Android (`gralloc.diadem.so` → `GraphicsServer`) render into physical RAM buffers managed by `grm_ma.ko` and listed live in **`/proc/udm/ma_memspace_info`**:

| Plane | Size | Format | Typical Physical Addresses (`ma_memspace_info`) |
|---|---:|---|---|
| **Native Sony HUD / menus** | `0x00096000` (`614,400 B`) | `640×480` LE **`RGBA4444`** (`R=15..12, G=11..8, B=7..4, A=3..0`) | Double-buffered: `0x92ec0000` (`skip=601792`), `0x92f56000` (`skip=601942`) |
| **Android app UI** (`ws_image_space`) | `0x00131080` (`0x5080` hdr + `0x12c000`) | `640×480` **`RGBA8888`** | Triple-buffered: `0x91eb8900`, `0x91fe9a00`, `0x924adf00` |

See [`extras/screenshots/README.md`](../extras/screenshots/README.md) for dump & Python PNG conversion scripts.
