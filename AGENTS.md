# AGENTS.md — Sony A6000 (ILCE-6000) v3.21 Min.SS RAM Mod

This file gives AI coding agents and new sessions the exact context, architecture, build workflow, and hard safety rules for this repository. For full reverse-engineered addresses, struct layouts, and solved hardware traps, read [`docs/REVERSE_ENGINEERING.md`](docs/REVERSE_ENGINEERING.md).

## 1. Project Goal & Target

Implement Sony's newer **ISO AUTO Min. SS** feature (normally A6300+) on a **Sony ILCE-6000 (A6000) running official firmware v3.21** as a **100% RAM-only runtime mod** — with native in-camera controls and a dedicated HUD indicator — without modifying or reflashing any read-only NAND firmware partitions.

* **Target hardware/firmware:** Sony ILCE-6000 (A6000), official firmware **v3.21** ONLY
* **Target Linux kernel:** `3.0.27_nl-rt106 SMP preempt mod_unload ARMv7`
* **Host cross-toolchain:** `arm-linux-gnu-as`, `arm-linux-gnu-ld`, `arm-linux-gnu-objcopy`, `arm-linux-gnu-objdump`, `arm-linux-gnu-readelf`, `arm-linux-gnu-nm`, `python3`, `javac`/`keytool` (OpenJDK), `aapt`, `d8`, `zipalign`, `apksigner`

## 2. Hard Safety & Repository Rules

1. **NEVER reflash or modify read-only LDEC NAND partitions** (`nflasha7` `/`, `nflasha15` `/usr`, `nflasha16` `/android/system`) or the WBI hibernation partition (`nflasha5`). All firmware patches stay **100% RAM-only** so a battery pull restores stock behavior.
2. **Verify before writing to live camera RAM or persistent storage.** Both `iso_min_ss.ko` and `gui_patch` check kernel version and exact stock v3.21 signatures before patching and must always fail closed on any mismatch. Never guess an offset or flag in `/sbin/init`, `av-cam.bin`, or `viewUnified2.so` — disassemble and verify against the unpacked v3.21 firmware first.
3. **Keep `patch/` strictly deploy-only.** Only files meant to be pushed/installed directly onto the camera belong in `patch/` (`iso_min_ss.ko`, `iso_min_ss.sh`, `gui_patch`, `gui_min_ss.sh`, `A6000-MinSS.apk`). All source files, build scripts, and offline verifiers live in `src/`.
4. **Always run `sh src/build_all.sh` after any source change.** All three offline verification suites (`src/ae/verify_patch.py`, `src/gui/verify_gui_patch.py`, and `src/apk/verify_apk.py`) emulate/validate the generated ARMv7/Thumb-2 binaries and Android 2.3.7 APK against the stock v3.21 firmware and must pass 100% before deployment.
5. **Bump Semantic Versioning (`MAJOR.MINOR.PATCH`) in `src/apk/VERSION` on every release/change to the APK or its bundled payloads.**
   * `src/apk/VERSION` is the single source of truth for `A6000-MinSS.apk` (format: `MAJOR.MINOR.PATCH`, e.g. `0.0.0`).
   * Follow **SemVer** whenever you modify anything that goes into `patch/A6000-MinSS.apk` (AE module, GUI patcher, `autorun.sh`, native IPC lib, or Android UI/receiver):
     * Bump **`PATCH`** (`x.y.Z`) for bug fixes, copy/UI tweaks, and minor internal improvements.
     * Bump **`MINOR`** (`x.Y.0`) for new user-facing features or backwards-compatible enhancements.
     * Bump **`MAJOR`** (`X.0.0`) for breaking changes, major architecture changes, or the first stable `1.0.0` release.
   * `src/apk/build_apk.sh` automatically derives a strictly increasing Android `versionCode` (`MAJOR*10000 + MINOR*100 + PATCH + 1`), injects both into `AndroidManifest.xml` and generated `BuildConfig.java`, and `src/apk/verify_apk.py` verifies them.
6. **Respect BusyBox v1.13.4 shell limits on camera.** Shell scripts in `patch/` and `src/apk/autorun.sh` run under the A6000's minimal BusyBox `ash` (`sh`, `echo`, `cat`, `dd`, `md5sum`, `cut`, `grep`, `tail`, `dmesg`, `insmod`, `rmmod`, `lsmod`, `uname`, `mkdir`, `rmdir`, `rm`, `mv`, `cp`, `chmod`, `sleep`, `touch`, `sync`, `kill`, `[` — note: `df`, `head`, and bare `tail` symlink do NOT exist on A6000; invoke `/bin/busybox tail`!). Do not rely on bashisms or desktop utilities.
7. **Never commit unpacked firmware or local signing keystores.** `firmware/`, `fwtool/`, `src/apk/.build/`, and `src/apk/*.keystore` are gitignored.

## 3. Repository Layout

```text
.
├── AGENTS.md                   # This onboarding & rules file
├── DEBUGGING.md                # Telnet / manual deployment & diagnostic notes
├── README.md                   # User-facing installation, usage & directory overview
├── docs/
│   └── REVERSE_ENGINEERING.md  # Deep technical reference (offsets, ABI, gotchas, boot/WBI, FB)
├── extras/
│   ├── apks/                   # OpenMemories-Tweak-release-0.11.apk backup
│   └── screenshots/            # A6000 HUD & Android app framebuffer capture/conversion scripts
├── src/
│   ├── build_all.sh            # Master build + offline verification entry point
│   ├── ae/
│   │   ├── iso_min_ss.S        # ARMv7 Linux kernel module hooking av-cam.bin AE
│   │   ├── build.sh            # Builds patch/iso_min_ss.ko + runs verify_patch.py
│   │   └── verify_patch.py     # ELF/modinfo ABI checker + ARMv7 machine-code simulator
│   ├── apk/
│   │   ├── VERSION             # Single source of truth SemVer (MAJOR.MINOR.PATCH)
│   │   ├── AndroidManifest.xml # API 10 manifest (MainActivity + BootReceiver WBI/cold boot)
│   │   ├── libminss_ipc.S      # ARMv7 JNI bridge -> bootin.elf UIPC (0x94020a / 0x940005)
│   │   ├── osal_uipc_stub.S    # Link-time stub for libosal_uipc.so
│   │   ├── autorun.sh          # BusyBox root loader (NAND boot-loop guard + setting saver)
│   │   ├── java/com/a6000/minss/ # NativeShell, ModDeployer, BootReceiver, MainActivity
│   │   ├── stubs/android/      # Compile-time Android API 10 stubs (never packaged in DEX)
│   │   ├── res/                # strings.xml + 48x48 PNG launcher icon
│   │   ├── build_apk.sh        # Builds & v1-signs patch/A6000-MinSS.apk + runs verify_apk.py
│   │   └── verify_apk.py       # ZIP, v1 sig, ELF ABI, DEX 035 vs A6000 ODEX verifier
│   └── gui/
│       ├── gui_hook_payload.S  # Thumb-2 HUD + Dial/ISO hook payload for viewUnified2.so
│       ├── view2_link.S        # Exact viewUnified2.so PLT/symbol map + 3 hook branch stubs
│       ├── view2_hook.ld       # Linker script placing payload in 1536B cave (0x43ba00)
│       ├── gui_patch.S         # Static ARMv7 Linux ptrace COW injector/unloader
│       ├── build_gui.sh        # Builds patch/gui_patch + runs verify_gui_patch.py
│       └── verify_gui_patch.py # ELF, Thumb-2 disassembly, reloc, and logic verifier
├── patch/                      # Deployable camera files ONLY
│   ├── A6000-MinSS.apk         # All-in-one PMCA/ADB persistent installer & autostart APK (~38 KB)
│   ├── iso_min_ss.ko           # Built AE kernel module
│   ├── iso_min_ss.sh           # Safe loader/status/CLI wrapper for iso_min_ss.ko
│   ├── gui_patch               # Built static ARMv7 ptrace patcher
│   └── gui_min_ss.sh           # Safe loader/status/mode wrapper for gui_patch
├── analysis/                   # Historical RE scripts & disassemblies (av-cam.bin AE)
└── firmware/                   # (gitignored) Unpacked A6000 v3.21 firmware images
```

## 4. Architecture at a Glance

The A6000 runs **three** cooperating environments. **Neither mod patches Android:**

1. **Bare-metal camera RTOS (`av-cam.bin` / `ORIL`) + Linux Kernel (`3.0.27_nl-rt106`):**
   * `patch/iso_min_ss.ko` loads into the Linux kernel and atomically patches `av-cam.bin` in shared physical RAM (`VA 0x438df240` / `PA 0x838df240`, `GetMinSS(ae_ctx)`) via `stop_machine()` + ARMv7 cache flush.
   * Active **only** in **Still Aperture Priority (`A`) + ISO AUTO**. Supports 5 focal-length-relative presets (`SLW-`..`FST+` = `-2..+2` EV around Sony's 27-entry 35mm-eq FL→Tv table) plus 52 fixed speeds (`30"`..`1/4000s`).
   * Exposes 10 sysfs parameters under `/sys/module/iso_min_ss/parameters/*` (notably `ui` and `saved_mode`, mode `0666`).
2. **Native Linux camera userspace (`im.elf`, typically PID `148`, loading `/usr/lib/viewUnified2.so`):**
   * `patch/gui_patch` injects a position-independent Thumb-2 payload (`MSS9`, `1432B / 1536B` cave, `104B` free) into `im.elf`'s `viewUnified2.so` memory via `ptrace` COW.
   * Min.SS is switched on and off only from the app: **Apply** loads both mods and `autorun.sh` sets `mode` to `saved_mode`; **Turn off** unloads them. The payload never writes `"T"`.
   * Adds native controls in Still `A` + ISO AUTO while Min.SS is on: **long-press Right D-pad (`ISO`, ≥ 400 ms)** enters or leaves edit mode (`g_state + 24`; short tap remains stock ISO menu). Only in edit mode does the S/S dial/wheel (per Sony's **Dial/Wheel Setup**) step Min.SS; otherwise it passes through, so a camera-assigned function such as exposure compensation keeps working. Edit mode ends 5 s after the last ISO long-press or wheel step (`EDIT_TIMEOUT_S`, `CLOCK_MONOTONIC`, checked on label repaint and on ISO/wheel events), whenever the label hides, and after a battery pull. A v7 attempt to clear it on power switch off/on by comparing `CLOCK_BOOTTIME` with `CLOCK_MONOTONIC` did not work on hardware and was removed.
   * Renders the Min.SS value as a `GEN_Label` (`24×18` font `0x0207a01a`, offset `-28.0f`) above the shutter speed whenever Min.SS is on and eligible. It drops the module's `"Min.SS "` prefix, so it shows e.g. `1/400` or `FAST`. Colour priority: steady red `0x0207a004` while editing, Sony Yellow `0x0207a003` + `625 ms` blink when live shutter speed is slower than the target, otherwise steady green `0x0207a01f` (`#118800`; the firmware has no blue label style).
3. **Android 2.3.7 `/android` chroot (PlayMemories Camera Apps):**
   * `patch/A6000-MinSS.apk` bundles all RAM-mod files (`iso_min_ss.ko`, `iso_min_ss.sh`, `gui_patch`, `gui_min_ss.sh`, `autorun.sh`) inside `assets/mods/`, extracts them into the app's ext2 private directory (`context.getFilesDir()` = `/android/data/data/com.a6000.minss/files/`), and calls Sony's `bootin.elf` UIPC (`0x0094020a` / `0x00940005`) via `libminss_ipc.so` to execute `autorun.sh` as native Linux `root`.
   * Listens for `PackageManagerService.intent.action.ACTION_PACKAGE_LIST_ADDED` (WBI hibernation resume `im_type=8` after battery pull) and `BOOT_COMPLETED` (cold boot) to automatically re-load the RAM mods; stores crash-persistent `.boot_pending` (3 s dead-man guard), `disabled` mirror, and auto-saved `min_ss.conf` settings (via debounced 1 s background saver) on real NAND flash (`/android/data/local/mods/`).

## 5. Build, Verify & Deploy

```bash
# Build all three components into patch/ and run all offline verification suites:
sh src/build_all.sh

# Recommended end-user / persistent install (PMCA-GUI over USB, or ADB over Wi-Fi):
adb install -r patch/A6000-MinSS.apk

# Manual telnet-only dev deploy (optional; unload GUI before AE):
adb push ./patch/iso_min_ss.* ./patch/gui_* /data/local/tmp/
# On camera via telnet:
sh /android/data/local/tmp/iso_min_ss.sh load
sh /android/data/local/tmp/gui_min_ss.sh load
```

## 6. Current Status (v1.1.0)

* **Complete & live-verified end-to-end on Sony A6000 (ILCE-6000) v3.21 hardware:**
  * AE Min.SS kernel module (`iso_min_ss.ko`) — fixed speeds + focal-length-relative presets (`SLW-`..`FST+`), live-confirmed `[ae_ctx + 0x51c]` holds 35mm-equivalent FL (`53mm` on a 35mm f/1.8 lens), cached `p_base_tv` for instant REL warning, manual-lens sentinel guard, exposed `saved_mode` for toggle memory persistence.
  * GUI HUD & native controls (`gui_patch` v9 / `MSS9`): `24×18` green Min.SS value above shutter speed, yellow + 625 ms blink warning, ISO long-press edit mode (red label, 5 s inactivity timeout) with Dial/Wheel Setup–aware adjustment. The changes since v5 (edit mode, red and green styles, smaller prefix-free label, app-only on/off) pass offline verification but are **not yet live-verified on hardware**.
  * All-in-one persistent APK (`patch/A6000-MinSS.apk` v1.0.0) — live-verified installing via PMCA/ADB, extracting to ext2 `getFilesDir()`, loading/unloading AE + GUI modules via `bootin.elf` UIPC with live 500 ms polling D-pad UI, WBI battery-pull `BootReceiver` AutoStart, and automatic Min.SS setting persistence across battery pulls.
