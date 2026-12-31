#!/system/bin/sh
# action.sh — the manager's Action button. Quick "re-apply after reboot"
# tap. For everything else (driver selection, mode, per-app, status,
# logs) use the WebUI.
MODDIR=$(cd "$(dirname "$0")" && pwd)
CFG="$MODDIR/config"
PERAPP_PKGS=""
GLOBAL_BACKEND=${GLOBAL_BACKEND:-ksu-native}
GM_METAMOUNT=${GM_METAMOUNT:-/data/adb/metamodule/metamount.sh}
[ -f "$CFG" ] && . "$CFG"
case "$GLOBAL_BACKEND" in
  ksu-native|bind) ;;
  *) GLOBAL_BACKEND=ksu-native ;;
esac

if [ "${1:-}" = "soft-reboot" ]; then
  sh "$MODDIR/bin/webui_ctl.sh" soft-reboot
  exit $?
fi

if [ "${1:-}" = "unmount" ]; then
  sh "$MODDIR/bin/perapp.sh" stop >/dev/null 2>&1
  if [ -z "$PERAPP_PKGS" ] && [ "$GLOBAL_BACKEND" = "ksu-native" ]; then
    sh "$MODDIR/bin/webui_ctl.sh" unmount
    exit $?
  fi
  GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >/dev/null 2>&1
  echo "Stock driver restored. Restart apps to fall back."
  exit 0
fi

GM_RUN_METAMOUNT=1 sh "$MODDIR/bin/autostart.sh" >/dev/null 2>&1
if [ $? -eq 0 ]; then
  if [ -z "$PERAPP_PKGS" ] && [ "$GLOBAL_BACKEND" = "ksu-native" ]; then
    bid=pending
    [ -r /proc/sys/kernel/random/boot_id ] && bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    [ -n "$bid" ] || bid=pending
    printf '%s\n' "$bid" > "$MODDIR/.soft_reboot_pending.tmp.$$" \
      && mv -f "$MODDIR/.soft_reboot_pending.tmp.$$" "$MODDIR/.soft_reboot_pending"
    echo "Driver staged in $MODDIR/system/vendor/ ✓"
    if [ -f "$GM_METAMOUNT" ]; then
      echo "metamount.sh ran — soft reboot to apply:"
      echo "  su -c sh $MODDIR/action.sh soft-reboot"
    else
      echo "$GM_METAMOUNT not found — cold reboot + re-run DFRoot to mount."
    fi
  else
    echo "Driver applied ✓"
    echo "Restart apps to pick it up."
  fi
else
  echo "Apply FAILED — run doctor:"
  echo "  su -c sh $MODDIR/bin/webui_ctl.sh doctor"
  exit 1
fi
