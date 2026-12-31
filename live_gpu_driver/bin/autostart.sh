#!/system/bin/sh
# autostart.sh — one entry point for every activation path (service.sh,
# late-load.sh, boot-completed.sh, WebUI "Apply"). Makes the CURRENTLY
# configured mode active:
#   PERAPP_PKGS set -> drop any global mounts, start the per-app watcher
#   otherwise       -> apply the global mount
# Safe to call repeatedly; everything is idempotent.
# Output goes to engine.log; the EXIT CODE tells callers whether the
# mounts actually landed (the engine verifies each mount).
MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." && pwd)}
CFG="$MODDIR/config"
PERAPP_PKGS=""
GLOBAL_BACKEND=${GLOBAL_BACKEND:-ksu-native}
GM_METAMOUNT=${GM_METAMOUNT:-/data/adb/metamodule/metamount.sh}
GM_RUN_METAMOUNT=${GM_RUN_METAMOUNT:-0}
[ -f "$CFG" ] && . "$CFG"
case "$GLOBAL_BACKEND" in
  ksu-native|bind) ;;
  *) GLOBAL_BACKEND=ksu-native ;;
esac

# Clear stale .soft_reboot_pending after a cold reboot (boot_id changed).
if [ -f "$MODDIR/.soft_reboot_pending" ] && [ -r /proc/sys/kernel/random/boot_id ]; then
  cur_boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  old_boot=$(cat "$MODDIR/.soft_reboot_pending" 2>/dev/null)
  if [ -n "$cur_boot" ] && [ "$cur_boot" != "$old_boot" ]; then
    rm -f "$MODDIR/.soft_reboot_pending"
  fi
fi

if [ -n "$PERAPP_PKGS" ]; then
  touch "$MODDIR/skip_mount" 2>/dev/null || true
  # stale global mounts would leak the driver to ALL apps — drop them
  # first (no-op when nothing is mounted), then run the watcher
  GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >>"$MODDIR/engine.log" 2>&1
  sh "$MODDIR/bin/perapp.sh" start >>"$MODDIR/engine.log" 2>&1
elif [ "$GLOBAL_BACKEND" = "ksu-native" ]; then
  sh "$MODDIR/bin/perapp.sh" stop >>"$MODDIR/engine.log" 2>&1
  if [ -s "$MODDIR/.saved.mlist" ] || [ -d "$MODDIR/.staging" ] || [ -n "$(ls -d "$MODDIR"/.staging_* 2>/dev/null)" ]; then
    GLOBAL_BACKEND=ksu-native GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >>"$MODDIR/engine.log" 2>&1
  fi
  rm -f "$MODDIR/skip_mount"
  GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" ksu-stage >>"$MODDIR/engine.log" 2>&1
  rc=$?
  if [ "$rc" != "0" ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR: ksu-stage FAILED (exit $rc) — driver NOT staged" >> "$MODDIR/engine.log"
    exit "$rc"
  fi
  if [ "$GM_RUN_METAMOUNT" = "1" ]; then
    if [ -f "$GM_METAMOUNT" ]; then
      sh "$GM_METAMOUNT" >>"$MODDIR/engine.log" 2>&1
      mrc=$?
      if [ "$mrc" != "0" ]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR: metamount.sh FAILED (exit $mrc) — cold reboot + re-run DFRoot or check log" >> "$MODDIR/engine.log"
        exit "$mrc"
      fi
      echo "$(date '+%Y-%m-%d %H:%M:%S') [ksu-native] metamount.sh OK" >> "$MODDIR/engine.log"
    else
      echo "$(date '+%Y-%m-%d %H:%M:%S') [ksu-native] $GM_METAMOUNT not found — cold reboot + re-run DFRoot required" >> "$MODDIR/engine.log"
    fi
  fi
else
  touch "$MODDIR/skip_mount" 2>/dev/null || true
  GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" mount >>"$MODDIR/engine.log" 2>&1
  rc=$?
  if [ "$rc" != "0" ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR: global mount FAILED (exit $rc) — driver NOT active" >> "$MODDIR/engine.log"
    exit "$rc"
  fi
fi
exit 0
