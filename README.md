# Live GPU Driver — KernelSU-native & runtime GPU driver swapping

A KernelSU / APatch module that swaps the Android GPU driver (Vulkan /
EGL) globally through **KernelSU's built-in mounter** (default, hidden
from unmounted apps) or **at runtime** via per-app / global bind mounts.

Works with KernelSU's built-in module mounter or `meta-magic_mount-rs`
(DFRoot on `Samsung-KernelSU` / late-loaded KernelSU), as well as
APatch or Magisk for the live bind-mount modes.

## How it works

```
┌──────────────────────────────────────────────────────────────┐
│  Driver .zip files (Adreno-Tools-Drivers format)              │
│  dropped into /sdcard/Download                                │
│                         │                                    │
│         ┌───────────────┴────────────────┐                   │
│         ▼                                ▼                   │
│  Global (KSU Mount — Hidden)       Per-App / Bind (Live)      │
│  stages into $MODDIR/system/vendor/   mount --bind into       │
│  (chown 0:0, chmod 0644, chcon)      app or init/zygote ns    │
│         │                                │                   │
│  metamount.sh + soft reboot          immediate (no reboot)   │
│         │                                │                   │
│  KernelSU mounter mounts them;        Only target namespaces  │
│  "Unmount modules" hides them from    see the custom driver   │
│  banking / detector apps                                     │
└──────────────────────────────────────────────────────────────┘
```

The vendor partition is **never written** — dm-verity/AVB stay intact.
In KSU-native Global mode, removing `$MODDIR/system/vendor/` and
soft-rebooting restores stock.

## Features

- **Global (KSU Mount — Hidden)** *(default)* — stages into
  `$MODDIR/system/vendor/...` for KernelSU's built-in mounter or
  `meta-magic_mount-rs`, so KernelSU's **Unmount modules** hides the
  mounts from Duck Detector, GMS, RCS, and banking apps. Runs
  `/data/adb/metamodule/metamount.sh` when present and prompts for a
  soft reboot (or cold reboot + re-run DFRoot when `metamount.sh` is absent).
- **Per-App (Live)** — namespace watcher mounts the driver only into
  listed apps, live, without rebooting or soft-rebooting. `skip_mount`
  is maintained automatically so per-app mode never leaks globally.
- **Global (Bind — Live)** — legacy runtime bind mounts into init/zygote
  namespaces for users who prefer live swaps over mount hiding
  (set `GLOBAL_BACKEND="bind"` or toggle in WebUI).
- **Driver-zip management** — drop any [Adreno-Tools-Drivers](https://github.com/StevenMXZ/Adreno-Tools-Drivers)
  package (Turnip or Qualcomm) into `/sdcard/Download`, pick it from
  the WebUI. Swap drivers without reflashing.
- **Auto-detection** — finds every Vulkan loader path (legacy hw module,
  ICD manifests, any `vulkan.*.so` in sphal search dirs) plus EGL libs.
- **SELinux-safe** — staged files set to `0644` (`0:0`) with stock or
  `same_process_hal_file` labels; dirs `0755` (`vendor_file`); never
  sets the device permissive.
- **Self-diagnosing** — `doctor` checks staged labels/modes, loader
  paths, dependencies, mounts, and SELinux denials.

## Install

```
./build.sh                          # produces live_gpu_driver-<ver>.zip
adb push live_gpu_driver-*.zip /sdcard/
```

Install from KernelSU / APatch manager → Modules → Install from storage.

## Usage

1. **Get a driver** — download from
   [Adreno-Tools-Drivers](https://github.com/StevenMXZ/Adreno-Tools-Drivers/releases)
   (Turnip or Qualcomm) and push to `/sdcard/Download/`
2. **Open the WebUI** — manager → module → WebUI button
3. **Tap "Use"** on the driver you want
4. **Global (KSU Mount)**: tap **Soft reboot** in the WebUI (or run
   `su -c sh /data/adb/modules/live_gpu_driver/action.sh soft-reboot`).
   If `metamount.sh` is missing (non-DFRoot setups), do a **cold reboot**
   and re-run DFRoot / let KernelSU mount modules normally.
   **Per-app / Bind**: just restart the target apps — no reboot needed.
5. **After a cold reboot** — KernelSU mounts staged module files natively
   at boot; in per-app or bind mode, tap Apply (or the Action button).

### Finding your device's paths

```
adb shell su -c 'getprop ro.hardware.egl; getprop ro.hardware.vulkan'
adb shell su -c 'ls /vendor/lib64/hw/ /vendor/lib64/egl/ | grep -iE "vulkan|egl|adreno|mali|pvr"'
```

The engine auto-detects all Vulkan loader targets. For EGL/GLES, it
auto-maps over every existing `egl/libEGL_*` entry regardless of vendor
tag.

### Driver compatibility notes

| Driver type | System-wide | Notes |
|---|---|---|
| Mesa Turnip | ✅ works | Best compatibility; targets stock kgsl across generations |
| Qualcomm blob (any generation) | ✅ works | Auto-fixes file permissions and SELinux labels; verified with Quest 3 (Adreno 740) and Ray-Ban Display (v863.1) `not*`-only packages on 8 Gen 2 |
| Qualcomm blob (missing dependencies) | ⚠️ needs matching | Some packages ship without all required libs (e.g. `hexlp`); `doctor` reports unresolvable dependencies automatically |

The engine auto-fixes the two issues that previously broke system-wide
Qualcomm blob loading: restrictive file permissions (zip-stored `0600` →
corrected to `0644`) and wrong SELinux labels (`vendor_file` →
`same_process_hal_file`). Both are verified on-device.

## Per-app mode

In the WebUI, switch to **Per-app (Live)** and add packages (typed or
picked from installed apps). A small watcher catches app starts via
logcat and mounts the driver into each app process's own mount
namespace only. `skip_mount` is created automatically in per-app mode
(and legacy bind mode) so KernelSU's own module mount does not apply
the driver globally; it is removed again for `ksu-native` global mode.

## Command reference

```bash
# Full diagnostic (mode, staged files, labels, deps, mounts, avc)
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/bin/webui_ctl.sh doctor'

# Status (JSON: backend, ksu_staged, ksu_mounted, soft_reboot_needed, ...)
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/bin/webui_ctl.sh status'

# Manual apply (stage + metamount.sh in ksu-native; live mount otherwise)
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/action.sh'

# Soft reboot after staging in ksu-native mode (ksud soft-reboot, fallback zygote)
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/action.sh soft-reboot'

# Restore stock (removes system/vendor + metamount.sh in ksu-native; soft reboot)
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/action.sh unmount'

# Switch global backend from shell
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/bin/webui_ctl.sh set-backend ksu-native'
```

## Verification on device (Samsung-KernelSU / DFRoot)

After applying a driver in **Global (KSU Mount — Hidden)** and soft-rebooting:

```bash
# Inside an app with KernelSU "Unmount modules" enabled (e.g. Duck Detector):
# expect ZERO matches:
adb shell su -c 'nsenter --mount=/proc/<app_pid>/ns/mnt grep -i live_gpu_driver /proc/<app_pid>/mountinfo'

# Check doctor against a specific app pid:
adb shell su -c 'sh /data/adb/modules/live_gpu_driver/bin/webui_ctl.sh doctor <app_pid>'
```

## Testing

The test suites run on Linux in isolated user+mount namespaces (no
device needed, host untouched):

```bash
test/run_tests.sh            # legacy global bind engine
test/run_perapp_tests.sh     # per-app watcher
test/run_webui_tests.sh      # WebUI backend (bind mode) + driver zips
test/run_ksunative_tests.sh  # ksu-native staging, metamount.sh, rollback, hiding invariants
```

All state files are written atomically; concurrent engine invocations
are safe (regression-tested by polling status at 5 Hz during an async
apply).
## Limitations

- **Kernel-side GPU driver (kgsl/msm_drm) can't be swapped live** — the
  userspace blob must be compatible with your kernel's kgsl.
- **KSU-native Global mode needs a soft reboot** to take effect after
  staging or rollback (`ksud soft-reboot` or WebUI prompt). On
  `Samsung-KernelSU` / `meta-magic_mount-rs`, Apply runs
  `sh /data/adb/metamodule/metamount.sh` first; if that script does not
  exist, do a cold reboot and re-run DFRoot.
- **Live bind modes are in-memory** — re-apply after each cold reboot.
- **Bind-mode staging cost**: in `bind` or `perapp` mode, a payload file
  with a *new* name in a directory forces a merged copy of that whole
  directory (placed in `/vendor/lib64/egl` to keep staging small). In
  `ksu-native` mode KernelSU handles the overlay, so support libraries
  are placed directly in `/vendor/lib64` without merged-dir staging.
- **Never delete the module directory (or `.staging*`) while a driver is
  active** — the mounts point at those files. Use `driver-clear`,
  `action.sh unmount`, or reboot first.
- **Running apps keep the old driver** until restarted (mount namespaces
  are copied at fork time).
- **surfaceflinger** keeps the old driver until restart (`RESTART_SF=1`
  in config for immediate restart with a screen flicker).
- **Some Qualcomm packages ship incomplete dependency sets** (e.g. missing
  `hexlp`). The dependency checker reports unresolvable libraries; use a
  package that ships everything, or Turnip.

## License

MIT — see [LICENSE](LICENSE)
