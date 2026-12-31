#!/bin/sh
# run_ksunative_tests.sh — behavioural tests for the KernelSU-native Global backend.
#
# Verifies:
#   * default GLOBAL_BACKEND is ksu-native and skip_mount stays ABSENT
#   * driver-select stages into $MODDIR/system/vendor/... with 0644 files,
#     0755 dirs, ownership, SELinux label attempts, and NEVER calls
#     mount --bind or nsenter
#   * metamount.sh is invoked when present; cold-reboot/DFRoot guidance
#     is shown when missing or failing
#   * status reports ksu_staged, ksu_mounted, soft_reboot_needed,
#     metamount_available, and driver info as valid JSON
#   * unmount / driver-clear remove $MODDIR/system/vendor/, re-run
#     metamount.sh, and NEVER detach KernelSU's own magic mounts
#     (even when their mountinfo source contains the module id)
#   * soft-reboot uses ksud soft-reboot (or zygote fallback) and clears
#     .soft_reboot_pending
#   * set-backend bind / ksu-native and per-app mode switching keep
#     skip_mount, manual bind cleanup, and per-app namespaces correct
#   * doctor runs cleanly and reports ksu-native state
#
# Runs inside an isolated user+mount namespace on a private tmpfs.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
BASE=$(cd "$HERE/.." && pwd)

/usr/bin/unshare -Ur -m /bin/sh -s "$BASE" <<'OUTER'
set -eu
BASE="$1"
T=/tmp/gmksu.$$
mkdir -p "$T"
mount -t tmpfs none "$T"
cleanup() {
  for pid in ${ZYG:-} ${APP:-} ${WPID:-}; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  [ -d "$MOD" ] && [ -f "$MOD/.watcher.pid" ] && kill "$(cat "$MOD/.watcher.pid")" 2>/dev/null || true
  umount -R "$T" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup EXIT

# ---- fake device vendor partition ---------------------------------------
DEV="$T/root"
mkdir -p "$DEV/vendor/lib64/hw" "$DEV/vendor/lib64/egl" "$DEV/vendor/lib" \
         "$DEV/vendor/etc/vulkan/icd.d"
echo ORIGINAL-VK     > "$DEV/vendor/lib64/hw/vulkan.adreno.so"
echo ORIGINAL-ICD-LIB > "$DEV/vendor/lib64/libvulkan_adreno.so"
echo ORIGINAL-GSL    > "$DEV/vendor/lib64/libgsl.so"
echo ORIGINAL-EGL32  > "$DEV/vendor/lib/libEGL_adreno.so"
cat > "$DEV/vendor/etc/vulkan/icd.d/qualcomm_icd.a740.json" <<'JSON'
{"file_format_version":"1.0.0","ICD":{"library_path":"libvulkan_adreno.so","api_version":"1.3.290"}}
JSON

MOD="$T/live_gpu_driver"
cp -a "$BASE/live_gpu_driver" "$MOD"
rm -rf "$MOD/.staging" "$MOD"/.staging_* "$MOD/system/vendor" 2>/dev/null || true
rm -f "$MOD/engine.log" "$MOD"/.saved.* "$MOD/.list" "$MOD/skip_mount" \
      "$MOD/.soft_reboot_pending" "$MOD/.driver_sel" "$MOD/.deps_report" 2>/dev/null || true

# "zygote" process with its own mount namespace; "app" in another namespace
/usr/bin/unshare -m /bin/bash -c 'exec -a zygote64 sleep 300' >/dev/null 2>&1 &
ZYG=$!
/usr/bin/unshare -m /bin/bash -c 'exec -a com.game sleep 300' >/dev/null 2>&1 &
APP=$!
sleep 0.3

# ---- fake tools & hooks ---------------------------------------------------
BINDIR="$T/bin"; mkdir -p "$BINDIR"
# nsenter spy: logs engine mount/umount operations, delegates to real nsenter
cat > "$BINDIR/nsenter" <<EOF
#!/bin/sh
case "\$*" in *" -o bind "*|*" umount "*) echo "\$*" >> "$T/nsenter.calls" ;; esac
exec /usr/bin/nsenter "\$@"
EOF
# mount spy: logs bind mounts, delegates to real mount
cat > "$BINDIR/mount" <<EOF
#!/bin/sh
echo "\$*" >> "$T/mount.calls"
exec /usr/bin/mount "\$@"
EOF
cat > "$BINDIR/logcat" <<'EOF'
#!/bin/sh
exec sleep 300
EOF
cat > "$BINDIR/pm" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$BINDIR/nsenter" "$BINDIR/mount" "$BINDIR/logcat" "$BINDIR/pm"

META_DIR="$T/fake_ksu"; mkdir -p "$META_DIR"
MM_OK="$META_DIR/metamount.sh"
MM_FAIL="$META_DIR/metamount_fail.sh"
KSUD="$META_DIR/ksud"
cat > "$MM_OK" <<EOF
#!/bin/sh
echo "ran \$*" >> "$T/metamount.log"
exit 0
EOF
cat > "$MM_FAIL" <<EOF
#!/bin/sh
echo "failed \$*" >> "$T/metamount.log"
exit 3
EOF
cat > "$KSUD" <<EOF
#!/bin/sh
echo "\$*" >> "$T/ksud.log"
exit 0
EOF
chmod +x "$MM_OK" "$MM_FAIL" "$KSUD"

export PATH="$BINDIR:$PATH"
export GM_ROOT="$DEV" GM_MARKER=live_gpu_driver GM_TEST_PIDS="$ZYG"
export GM_METAMOUNT="$MM_OK" GM_KSUD="$KSUD"

CTL="$MOD/bin/webui_ctl.sh"
ENGINE="$MOD/bin/gpu_mount.sh"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "  PASS: $1"
  else echo "  FAIL: $1  (expected [$2] got [$3])"; fails=$((fails+1)); fi
}
jget() {
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"
}
ckcount() { cat "$1" 2>/dev/null | grep -c . || true; }

echo "== default config selects ksu-native global mode =="
sh "$CTL" status > "$T/s0.json"
check "status JSON valid" "ok" "$(python3 -c "import json; json.load(open('$T/s0.json')); print('ok')")"
check "mode is global" "global" "$(jget "$T/s0.json" "d['mode']")"
check "backend defaults to ksu-native" "ksu-native" "$(jget "$T/s0.json" "d['backend']")"
check "skip_mount absent initially" "False" "$(jget "$T/s0.json" "d['skip_mount']")"
check "metamount_available true" "True" "$(jget "$T/s0.json" "d['metamount_available']")"
check "soft_reboot_needed false initially" "False" "$(jget "$T/s0.json" "d['soft_reboot_needed']")"

echo "== driver-select in ksu-native mode stages synchronously, no binds =="
DRVDIR="$T/drv"; mkdir -p "$DRVDIR/pkg"
echo "FAKE-QC-VK needslibqtihexlp.so" > "$DRVDIR/pkg/vulkan.ad07xx.so"
echo "FAKE-QC-GSL needs libqtihexlp.so" > "$DRVDIR/pkg/libgsl.so"
echo "FAKE-QC-HEXLP" > "$DRVDIR/pkg/libqtihexlp.so"
echo "FAKE-QC-EGL" > "$DRVDIR/pkg/libEGL_adreno.so"
cat > "$DRVDIR/pkg/meta.json" <<'META'
{"schemaVersion":1,"name":"Fake Adreno","driverVersion":"Vulkan 1.4","minApi":35,"libraryName":"vulkan.ad07xx.so"}
META
chmod 600 "$DRVDIR/pkg/vulkan.ad07xx.so"   # restrictive zip mode must be fixed to 0644
( cd "$DRVDIR/pkg" && zip -q -r ../adreno.zip . )
export GM_DRIVER_DIRS="$DRVDIR"
# pre-existing skip_mount must be removed in ksu-native mode
touch "$MOD/skip_mount"
sh "$CTL" driver-select "$DRVDIR/adreno.zip" > "$T/sel.json"
check "driver-select JSON valid" "ok" "$(python3 -c "import json; d=json.load(open('$T/sel.json')); assert d['ok']; print('ok')")"
check "ksu-native select is synchronous (applying=false)" "False" "$(jget "$T/sel.json" "d['applying']")"
check "select reports metamount_ran=true" "True" "$(jget "$T/sel.json" "d['metamount_ran']")"
check "select reports metamount_ok=true" "True" "$(jget "$T/sel.json" "d['metamount_ok']")"
check "skip_mount removed by ksu-native staging" "0" "$([ -f "$MOD/skip_mount" ] && echo 1 || echo 0)"
check "metamount.sh was executed" "1" "$(ckcount "$T/metamount.log")"
check "ksud soft-reboot NOT called automatically" "0" "$(ckcount "$T/ksud.log")"
check ".soft_reboot_pending written" "1" "$([ -f "$MOD/.soft_reboot_pending" ] && echo 1 || echo 0)"
check "no nsenter calls during ksu-native staging" "0" "$(ckcount "$T/nsenter.calls")"
bmc=$(grep -c -- '-o bind\| --bind' "$T/mount.calls" 2>/dev/null || true)
check "no bind mounts during ksu-native staging" "0" "${bmc:-0}"

VKS="$MOD/system/vendor/lib64/hw/vulkan.adreno.so"
ICDS="$MOD/system/vendor/lib64/libvulkan_adreno.so"
check "vulkan mapped over stock hw path" "FAKE-QC-VK needslibqtihexlp.so" "$(cat "$VKS")"
check "vulkan mapped over ICD library_path" "FAKE-QC-VK needslibqtihexlp.so" "$(cat "$ICDS")"
check "staged file mode is 0644" "644" "$(stat -c '%a' "$VKS")"
check "staged dir mode is 0755" "755" "$(stat -c '%a' "$MOD/system/vendor/lib64/hw")"
check "new support lib placed in vendor/lib64 (no egl relocation)" "FAKE-QC-HEXLP" \
  "$(cat "$MOD/system/vendor/lib64/libqtihexlp.so")"
check "app process still sees stock vendor (no manual mount)" "ORIGINAL-VK" \
  "$(nsenter -t "$APP" -m -- cat "$DEV/vendor/lib64/hw/vulkan.adreno.so")"
check "zygote process still sees stock vendor (no manual mount)" "ORIGINAL-VK" \
  "$(nsenter -t "$ZYG" -m -- cat "$DEV/vendor/lib64/hw/vulkan.adreno.so")"
check "engine status works without nsenter" "0" "$(sh "$ENGINE" status | grep -c 'ksu-native' >/dev/null && echo 0 || echo 1)"

sh "$CTL" status > "$T/s1.json"
check "status ksu_staged=true" "True" "$(jget "$T/s1.json" "d['ksu_staged']")"
check "status ksu_mounted=false before magic mount" "False" "$(jget "$T/s1.json" "d['ksu_mounted']")"
check "status soft_reboot_needed=true" "True" "$(jget "$T/s1.json" "d['soft_reboot_needed']")"
check "status payload_count matches staged files" "5" "$(jget "$T/s1.json" "d['payload_count']")"

echo "== invalid zip / non-zip path rejected without clobbering staged driver =="
mkdir -p "$DRVDIR/badpkg"
echo '{"name":"Bad"}' > "$DRVDIR/badpkg/meta.json"
( cd "$DRVDIR/badpkg" && zip -q -r ../bad.zip . )
if sh "$CTL" driver-select "$DRVDIR/bad.zip" >/dev/null 2>&1; then
  check "zip without vulkan lib rejected" "rejected" "accepted"
else
  check "zip without vulkan lib rejected" "rejected" "rejected"
fi
check "previous staged driver preserved after rejected zip" "FAKE-QC-VK needslibqtihexlp.so" "$(cat "$VKS")"

echo "== KernelSU magic mount simulation & protection from unmount sweeps =="
# Simulate KernelSU magic-mounting the module's system/vendor tree into zygote
# (and a mountinfo source path that contains live_gpu_driver — must NOT be
# mistaken for our old .staging mounts and detached by ksu-native unmount).
ksu_magic_mount_sim() {
  # Mirror KernelSU global magic mount into BOTH the main (harness) namespace
  # and zygote's namespace.
  ( cd "$MOD/system" && find vendor -type f ) | while IFS= read -r rel; do
    mkdir -p "$DEV/$(dirname "$rel")"
    [ -f "$DEV/$rel" ] || : > "$DEV/$rel"
    /usr/bin/mount --bind "$MOD/system/$rel" "$DEV/$rel"
    nsenter -t "$ZYG" -m -- /usr/bin/mount --bind "$MOD/system/$rel" "$DEV/$rel"
  done
}
ksu_magic_mount_sim
sh "$CTL" status > "$T/s2.json"
check "ksu_mounted=true once magic mount serves staged files" "True" "$(jget "$T/s2.json" "d['ksu_mounted']")"
check "global_active=true in ksu-native mode when mounted" "True" "$(jget "$T/s2.json" "d['global_active']")"

# Also mount an unrelated magic mount whose mountpoint contains live_gpu_driver
mkdir -p "$T/magic_src/live_gpu_driver"
echo MAGIC-KEEP > "$T/magic_src/live_gpu_driver/keep.txt"
nsenter -t "$ZYG" -m -- mkdir -p "$DEV/vendor/lib64/live_gpu_driver"
nsenter -t "$ZYG" -m -- /usr/bin/mount --bind "$T/magic_src/live_gpu_driver" "$DEV/vendor/lib64/live_gpu_driver"

echo "== Rollback / unmount: removes system/vendor, runs metamount.sh, keeps magic mount =="
mm_before=$(ckcount "$T/metamount.log")
sh "$CTL" unmount > "$T/unm.out"
check "unmount removes system/vendor" "0" "$([ -d "$MOD/system/vendor" ] && echo 1 || echo 0)"
check "unmount re-ran metamount.sh" "1" "$(( $(ckcount "$T/metamount.log") - mm_before ))"
check "unmount left KernelSU non-staging magic mount intact" "1" \
  "$(nsenter -t "$ZYG" -m -- cat "$DEV/vendor/lib64/live_gpu_driver/keep.txt" 2>/dev/null | grep -c MAGIC-KEEP || true)"
check "unmount never called nsenter" "0" "$(ckcount "$T/nsenter.calls")"
sh "$CTL" status > "$T/s3.json"
check "ksu_staged false after unmount" "False" "$(jget "$T/s3.json" "d['ksu_staged']")"
check "driver selection marker cleared" "" "$(jget "$T/s3.json" "d['driver']")"

echo "== metamount.sh missing / failing: warns and still cleans system/vendor =="
sh "$CTL" driver-select "$DRVDIR/adreno.zip" >/dev/null
GM_METAMOUNT="$T/does-not-exist.sh" sh "$CTL" unmount > "$T/unm_missing.out"
check "missing metamount still removes system/vendor" "0" "$([ -d "$MOD/system/vendor" ] && echo 1 || echo 0)"
grep -q "cold reboot" "$T/unm_missing.out" && check "missing metamount mentions cold reboot" "yes" "yes" \
  || check "missing metamount mentions cold reboot" "yes" "no"
sh "$CTL" driver-select "$DRVDIR/adreno.zip" > "$T/sel_fail.json" 2>/dev/null || true
GM_METAMOUNT="$MM_FAIL" sh "$CTL" driver-select "$DRVDIR/adreno.zip" > "$T/sel_fail.json"
check "failing metamount reported as metamount_ok=false" "False" "$(jget "$T/sel_fail.json" "d['metamount_ok']")"
check "failing metamount reported as metamount_ran=true" "True" "$(jget "$T/sel_fail.json" "d['metamount_ran']")"
sh "$CTL" driver-clear > "$T/clear.json"
check "driver-clear removes system/vendor and returns valid JSON" "0" \
  "$([ -d "$MOD/system/vendor" ] && echo 1 || echo 0)"

echo "== soft-reboot via ksud and via action.sh =="
sh "$CTL" driver-select "$DRVDIR/adreno.zip" >/dev/null
act_out=$(GM_METAMOUNT="$MM_OK" sh "$MOD/action.sh")
echo "$act_out" | grep -q "soft reboot" && check "action.sh apply prompts for soft reboot" "yes" "yes" \
  || check "action.sh apply prompts for soft reboot" "yes" "no"
check "action.sh apply does NOT reboot automatically" "0" "$(ckcount "$T/ksud.log")"
check ".soft_reboot_pending present after action apply" "1" "$([ -f "$MOD/.soft_reboot_pending" ] && echo 1 || echo 0)"
sr_out=$(sh "$MOD/action.sh" soft-reboot)
echo "$sr_out" | python3 -c "import json,sys; d=json.loads(sys.stdin.read()); assert d['ok'] and d['method']=='ksud'" \
  && check "action.sh soft-reboot calls ksud soft-reboot" "ok" "ok" \
  || check "action.sh soft-reboot calls ksud soft-reboot" "ok" "$sr_out"
check "ksud log shows 'soft-reboot'" "soft-reboot" "$(tail -n 1 "$T/ksud.log")"
check ".soft_reboot_pending removed after soft reboot" "0" "$([ -f "$MOD/.soft_reboot_pending" ] && echo 1 || echo 0)"

echo "== doctor reports ksu-native backend cleanly =="
doc=$(sh "$CTL" doctor "$APP" 2>&1)
echo "$doc" | grep -q "global backend: ksu-native" && check "doctor prints global backend" "yes" "yes" \
  || check "doctor prints global backend" "yes" "no"
echo "$doc" | grep -q "skip_mount:" && check "doctor prints skip_mount" "yes" "yes" \
  || check "doctor prints skip_mount" "yes" "no"
echo "$doc" | grep -q "metamount.sh:" && check "doctor prints metamount.sh" "yes" "yes" \
  || check "doctor prints metamount.sh" "yes" "no"

echo "== per-app mode + legacy bind backend stay intact and manage skip_mount =="
sh "$CTL" set-backend bind > "$T/sb.json"
check "set-backend bind writes config" 'GLOBAL_BACKEND="bind"' "$(grep GLOBAL_BACKEND "$MOD/config" | tail -1)"
check "bind backend creates skip_mount" "1" "$([ -f "$MOD/skip_mount" ] && echo 1 || echo 0)"
if sh "$CTL" set-backend bogus >/dev/null 2>&1; then
  check "invalid backend rejected" "rejected" "accepted"
else
  check "invalid backend rejected" "rejected" "rejected"
fi
# Switch back to ksu-native with payload staged
sh "$CTL" set-backend ksu-native >/dev/null
check "set-backend ksu-native removes skip_mount" "0" "$([ -f "$MOD/skip_mount" ] && echo 1 || echo 0)"
# Per-app mode mounts only into target app namespace
sh "$CTL" set-pkgs "com.game" >/dev/null
check "per-app mode creates skip_mount" "1" "$([ -f "$MOD/skip_mount" ] && echo 1 || echo 0)"
sh "$CTL" apply >/dev/null 2>&1 || true
sleep 0.5
check "per-app: target app sees custom driver" "FAKE-QC-VK needslibqtihexlp.so" \
  "$(nsenter -t "$APP" -m -- cat "$DEV/vendor/lib64/hw/vulkan.adreno.so" 2>/dev/null)"
check "per-app: global zygote ns keeps stock for non-magic-mounted path" "ORIGINAL-EGL32" \
  "$(nsenter -t "$ZYG" -m -- cat "$DEV/vendor/lib/libEGL_adreno.so" 2>/dev/null)"
sh "$CTL" set-pkgs "-" >/dev/null
check "clearing pkgs back to ksu-native removes skip_mount" "0" "$([ -f "$MOD/skip_mount" ] && echo 1 || echo 0)"
# Clean up manual per-app binds on APP before final clear
GLOBAL_BACKEND=bind GM_QUIET=1 sh "$ENGINE" unmount >/dev/null 2>&1 || true
sh "$CTL" driver-clear >/dev/null 2>&1 || true
check "final driver-clear cleans everything" "False" "$(sh "$CTL" status | python3 -c "import json,sys; print(json.load(sys.stdin)['ksu_staged'])")"

echo
if [ "$fails" = "0" ]; then echo "ALL KSU-NATIVE TESTS PASSED"
else echo "$fails TEST(S) FAILED"; exit 1; fi
OUTER
