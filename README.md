# A6000 Min.SS implementation
<p align="center">
  <img width="233" height="77" alt="1" src="https://github.com/user-attachments/assets/d467fb0b-54ee-4d2c-a9bc-8955761a4e8d" />

</p>
The Sony A6000 in Aperture mode can't set a minimum shutter value (Min.SS). This feature is officially available only on A6300 and onwards models only. This project uses AI to provide a Min.SS implementation for the **Sony A6000 (ILCE-6000) running official latest firmware v3.21**, older/different firmware versions have NOT been tested.

*Removing the mod, simply toggling it off via the app menu, or uninstalling the app restores stock 
camera behavior.*

***DISCLAIMER: I just gave direction, AI did all the code.***

*NOTE: Everything was tested on my A6000 and works perfectly fine, but I haven't tested on other A6000 units so I'm not sure if there's PAL/NTSC or region-specific differences that might cause issues with the kernel modules.*

<p align="center">
  <img width="640" height="480" alt="app" src="https://github.com/user-attachments/assets/e6782075-4fe8-46bc-aa81-c295969a45f7" />
</p>

# Installation (2 ways)
**TLDR;** Install "A6000-MinSS.apk", open the app, press "Apply Min.SS mod".

You can get the file from the releases tab here on Github, from the `/patch` dir inside the repo, or you can try building it yourself.

## 1. Using PMCA-RE (Over USB)
1. Run [(Sony PMCA-RE)](https://github.com/ma1co/Sony-PMCA-RE) on your PC. Follow the repo's instruction for installation.
2. Plug the camera to the computer, make sure the app recognizes the camera.
3. In the [(Sony PMCA-RE)](https://github.com/ma1co/Sony-PMCA-RE) GUI select the "A6000-MinSS.apk" and install it.
    - Go to "Install app" tab
    - Choose "Select an apk"
    - Click "Open apk..." button, choose the "A6000-MinSS.apk" file
    - Click "Install selected app"

## 2. Using ADB (Over Wi-Fi)
1. Run [(Sony PMCA-RE)](https://github.com/ma1co/Sony-PMCA-RE) on your PC. Follow the repo's instruction for installation.
2. Plug the camera to the computer, make sure the app recognizes the camera.
3. In the [(Sony PMCA-RE)](https://github.com/ma1co/Sony-PMCA-RE) GUI in the "Install App" tab choose the "OpenMemories: Tweak" option from the dropdown and click install.
4. Make sure you have `adb` installed on your pc, otherwise install it from android tools
5. Open the OpenMemories app on the camera. Turn on ADB, and connect to the same Wi-Fi network of your PC.
6. Install via ADB
    - `adb connect <IP_OF_A6000>:5555`
    - `adb install -r patch/A6000-MinSS.apk`

## After app installation
- Open the "A6000 Min.SS" app and turn on:
    - "Apply Min.SS mod" - *loads the logic and GUI modules and turns Min.SS on*
    - "AutoStart: ON" - *so that the mod and your last Min.SS setting persist across battery pulls and power off/on*

## Updating
- Before installing, open the old app and press **Turn off Min.SS mod**. The new version can't unload the old version's GUI hook, so it has to be removed first.
- Install the new `A6000-MinSS.apk` directly over the old one (via PMCA-RE or `adb install -r patch/A6000-MinSS.apk`), then open the app and press **Apply Min.SS mod**.
- If you installed without turning it off first, pull the battery once. The camera comes back with nothing loaded, and AutoStart (if ON) loads the new version.

## Uninstalling
- On camera (no PC needed):
    1. Open **A6000 Min.SS** and press **Turn off Min.SS mod** (or pull the battery once after uninstalling).
    2. Go to `MENU` → **Application** (tab 4) → **Application List** → **Application Management** → **Manage and Remove** → **A6000 Min.SS** → **Uninstall**.
- Via ADB:
    - Press **Turn off Min.SS mod** in the app (or pull the battery once after), then run:
        - `adb connect <IP_OF_A6000>:5555`
        - `adb uninstall com.a6000.minss`
- *Optional config cleanup:* Uninstalling removes the app and all extracted binaries automatically. Only a tiny inert settings folder (`/android/data/local/mods/`) remains; if you want to remove that too, run `rm -rf /android/data/local/mods` over telnet.

# Usage
Feature only works in Aperture (`A`) mode and with `ISO AUTO` (with a manual range set, e.g. `100-6400`).
- Turn Min.SS on and off from the app: **Apply Min.SS mod** turns it on, **Turn off Min.SS mod** restores stock behavior.
- While it's on, your Min.SS value (e.g. `1/400`, or a preset name such as `FAST`) shows in small text above the shutter speed on the HUD:
    - green normally
    - red while you're setting it
    - yellow and blinking when the live shutter speed is slower than your target (e.g. ISO hit your max ISO limit)
- Hold the **ISO** key (right D-pad) for `>= 0.4s` to start setting Min.SS. The label turns red, and the secondary dial/wheel now steps through focal-length-relative presets (`SLW-`, `SLOW`, `STD`, `FAST`, `FST+`) and fixed speeds (`30"` .. `1/4000`). Hold ISO again to finish. A short press still opens the normal ISO menu. Turning the camera off and on also finishes setting it, so the camera always wakes up with the label green or yellow.
    - *The dial used is the one `MENU` > gear icon (tab 2) > page 6 > `Dial/Wheel Setup` assigns to shutter speed.*
    - *When you're not setting Min.SS, that dial keeps whatever the camera assigns to it, such as exposure compensation.*
- Your Min.SS setting is saved automatically ~1 s after you stop changing it and restored across battery pulls when AutoStart is ON.

# Implementation details
Nothing in the camera's read-only firmware partitions is ever modified or reflashed, all camera behavior changes are applied dynamically in RAM at runtime across the A6000's three cooperating environments:

1. **Auto Exposure logic (`iso_min_ss.ko` — loadable Linux kernel module):**
   - Loaded dynamically into the A6000's Linux `3.0.27` kernel at runtime.
   - Verifies exact v3.21 memory signatures and atomically patches `av-cam.bin` (the bare-metal camera RTOS running in shared physical RAM) using `stop_machine()` and an ARMv7 cache flush, hooking the AE minimum-shutter-speed lookup (`GetMinSS`).
   - In Still `A` mode + `ISO AUTO`, it enforces either your chosen fixed shutter speed or focal-length-relative preset (`SLW-`..`FST+`, reading the lens's live 35mm-equivalent focal length). Unloading atomically restores the exact stock bytes.
2. **Native HUD & controls (`gui_patch` — `ptrace` RAM injector):**
   - Attaches to Sony's live native UI process (`im.elf`), verifies stock `/usr/lib/viewUnified2.so` signatures, and writes a small Thumb-2 payload into an unused code cave in process memory (copy-on-write, zero disk writes).
   - Hooks the shutter-speed widget to draw the Min.SS value in a native Sony label above it: green normally, red while you're setting it, yellow and blinking if the live shutter speed is slower than the target.
   - Hooks camera key and dial input for the `>= 0.4s` ISO long-press that starts and stops setting Min.SS, and for the secondary dial/wheel while setting it. It talks to `iso_min_ss.ko` through `/sys/module/iso_min_ss/parameters/ui`.
3. **Persistence & AutoStart (`A6000-MinSS.apk` — Android 2.3.7 companion app):**
   - Bundles the kernel module, GUI patcher, and shell scripts inside a standard PlayMemories Camera App and invokes them as native Linux `root` via Sony's `bootin.elf` UIPC interface (`libosal_uipc.so`).
   - Normal power switch OFF/ON uses Suspend-to-RAM, so the RAM patches stay loaded automatically. After a battery pull (hibernation/WBI resume) or cold boot, `BootReceiver` triggers on Sony's boot/package-sync broadcast to re-apply both RAM patches and restore your last saved Min.SS setting (with a 3-second boot-loop guard).

For exact reverse-engineered memory addresses, struct layouts, and ABI details, see [`docs/REVERSE_ENGINEERING.md`](docs/REVERSE_ENGINEERING.md).

# Project directory & development
```
├── analysis/            # AI-made reverse-engineering scripts and firmware disassemblies
├── docs/                # AI-made reverse-engineering reference for LLM context (offsets, ABI, boot/WBI)
├── extras/              # Extras and helpers, backups of .apks found online, random stuff
│   ├── apks/            # Backup copy of OpenMemories-Tweak APK
│   └── screenshots/     # Scripts and instructions for capturing A6000 HUD and Android app screenshots
├── patch/               # Ready-to-deploy camera files (A6000-MinSS.apk, iso_min_ss.ko, gui_patch, helper scripts)
├── src/                 # Source code, build scripts, and offline verifiers (`sh src/build_all.sh`)
│   ├── ae/              # ARMv7 kernel module hooking av-cam.bin Auto Exposure (Min.SS logic)
│   ├── apk/             # Android 2.3.7 companion app, native bootin IPC bridge, and autorun loader
│   └── gui/             # Thumb-2 ptrace injector for viewUnified2.so (HUD label + ISO/dial controls)
├── AGENTS.md            # Repository rules and architecture context for AI coding agents
└── DEBUGGING.md         # Telnet / manual deployment & diagnostic notes
```

I went the full-AI route, so I recommend using a large context window AI to do most things...
In my workflow I git cloned fwtool in `./fwtool` (from official github repo) in the root of the folder and got the A6000 firmware (easy to find online), then put it in `./firmware/original` so the AI + fwtool can extract and unpack it.

# Credits
- [ma1co/fwtool.py](https://github.com/ma1co/fwtool.py) — firmware decryption and extraction tool used to unpack the official Sony A6000 v3.21 firmware (`vmlinux.bin`, `av-cam.bin`, `viewUnified2.so`, and Android runtime files) for analysis and offline verification.
- [ma1co/Sony-PMCA-RE](https://github.com/ma1co/Sony-PMCA-RE) — USB app installer used to sideload custom APKs onto Sony cameras.
- [ma1co/OpenMemories-Tweak](https://github.com/ma1co/OpenMemories-Tweak) — used for ADB/telnet access during live hardware testing, and as reference for Sony's `bootin.elf` UIPC (`libosal_uipc.so`) root shell mechanism and Android 2.3.7 PlayMemories Camera App packaging/signing.

