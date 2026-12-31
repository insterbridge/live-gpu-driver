#!/system/bin/sh
#
# webui_ctl.sh — JSON backend for the module WebUI (webroot/index.html).
#
# One entry point the WebView calls via the manager's ksu.exec bridge:
#
#   webui_ctl.sh status            -> JSON: mode, backend, watcher, payload, targets
#   webui_ctl.sh set-pkgs "a,b,-"  -> rewrite PERAPP_PKGS in config (also
#                                     restarts the watcher if it runs);
#                                     use "-" for none (global mode)
#   webui_ctl.sh set-backend <b>   -> set GLOBAL_BACKEND (ksu-native | bind)
#   webui_ctl.sh list-apps         -> JSON array of user package names
#   webui_ctl.sh start-watcher     -> perapp.sh start (human text out)
#   webui_ctl.sh stop-watcher      -> perapp.sh stop
#   webui_ctl.sh apply             -> autostart logic: watcher if pkgs set,
#                                     ksu-native staging if backend is
#                                     ksu-native, else global bind mount
#   webui_ctl.sh unmount           -> stop watcher + restore stock driver
#                                     (ksu-native: remove system/vendor +
#                                     metamount.sh; soft reboot needed)
#   webui_ctl.sh soft-reboot       -> ksud soft-reboot (fallback: zygote restart)
#   webui_ctl.sh force-stop <pkg>  -> am force-stop (restart an app)
#   webui_ctl.sh log               -> base64 of the last 80 log lines
#                                     (base64 avoids all JSON escaping)
#
# Package names are validated against ^[A-Za-z][A-Za-z0-9._]*$ before
# they ever reach a shell string. All env (GM_ROOT, GM_TEST_PIDS...) is
# inherited so the test harness can drive this script too.
MODDIR=$(cd "$(dirname "$0")/.." && pwd)
CFG="$MODDIR/config"
LIST="$MODDIR/.list"
MLIST="$MODDIR/.saved.mlist"
PIDFILE="$MODDIR/.watcher.pid"
STAGE="$MODDIR/.staging"
GM_ROOT=${GM_ROOT:-}
GM_METAMOUNT=${GM_METAMOUNT:-/data/adb/metamodule/metamount.sh}
GM_KSUD=${GM_KSUD:-/data/adb/ksud}

pa_die() { echo "{\"error\":\"$1\"}"; exit 1; }

ctl_json_esc() { # escape string for JSON double-quoted value
  printf '%s' "${1:-}" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n' ' ' | tr '\r\t' '  '
}

ctl_backend() { # echo global backend (ksu-native | bind)
  b=""
  if [ -f "$CFG" ]; then
    b=$(grep "^[[:space:]]*GLOBAL_BACKEND=" "$CFG" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'" | tr -d ' ')
  fi
  [ -n "$b" ] || b="${GLOBAL_BACKEND:-ksu-native}"
  case "$b" in
    ksu-native|bind) echo "$b" ;;
    *) echo "ksu-native" ;;
  esac
}

ctl_boot_id() {
  if [ -r /proc/sys/kernel/random/boot_id ]; then
    bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    [ -n "$bid" ] && { printf '%s\n' "$bid"; return 0; }
  fi
  echo "pending"
}

ctl_mark_soft_reboot() {
  ctl_boot_id > "$MODDIR/.soft_reboot_pending.tmp.$$" \
    && mv -f "$MODDIR/.soft_reboot_pending.tmp.$$" "$MODDIR/.soft_reboot_pending"
}

ctl_soft_reboot_needed() {
  [ -f "$MODDIR/.soft_reboot_pending" ] && return 0
  [ "$(ctl_pkgs)" = "" ] && [ "$(ctl_backend)" = "ksu-native" ] \
    && ctl_ksu_staged && ! ctl_ksu_mounted
}

ctl_sync_skip_mount() { # keep KernelSU's skip_mount aligned with the mode
  if [ -z "$(ctl_pkgs)" ] && [ "$(ctl_backend)" = "ksu-native" ]; then
    rm -f "$MODDIR/skip_mount" 2>/dev/null || true
  else
    touch "$MODDIR/skip_mount" 2>/dev/null || true
  fi
}

ctl_has_manual_bind() { # manual bind mounts or legacy staged dirs still around
  [ -s "$MODDIR/.saved.mlist" ] && return 0
  [ -d "$STAGE" ] && return 0
  [ -n "$(ls -d "$MODDIR"/.staging_* 2>/dev/null)" ] && return 0
  for d in /proc/[0-9]*; do
    [ -r "$d/mountinfo" ] || continue
    grep -qF "/live_gpu_driver/.staging" "$d/mountinfo" 2>/dev/null && return 0
  done
  return 1
}

ctl_list_staged_files() { # non-placeholder staged files under $MODDIR/system as src|dst
  [ -d "$MODDIR/system" ] || return 0
  ( cd "$MODDIR/system" && find . \( -type f -o -type l \) 2>/dev/null ) | while IFS= read -r f; do
    f=${f#./}
    case "$f" in
      .placeholder|.placeholder/*|*.md|*.txt|*.log|*.bak) continue ;;
    esac
    echo "$MODDIR/system/$f|/$f"
  done
}

ctl_ksu_staged() { # 1 if at least one staged file exists under system/vendor or system/odm
  [ -d "$MODDIR/system/vendor" ] || [ -d "$MODDIR/system/odm" ] || return 1
  for ksd in "$MODDIR/system/vendor" "$MODDIR/system/odm"; do
    [ -d "$ksd" ] || continue
    ksn=$(find "$ksd" \( -type f -o -type l \) 2>/dev/null | wc -l | tr -d ' ')
    [ "${ksn:-0}" -gt 0 ] && return 0
  done
  return 1
}

ctl_ksu_mounted() { # 1 if staged files match what ${GM_ROOT}/vendor|odm currently serves
  ctl_ksu_staged || return 1
  ok=1
  for f in $(find "$MODDIR/system/vendor" "$MODDIR/system/odm" \( -type f -o -type l \) 2>/dev/null); do
    case "$f" in *.md|*.txt|*.log|*.bak) continue ;; esac
    lt=${f#"$MODDIR/system"}
    cmp -s "$f" "${GM_ROOT}${lt}" 2>/dev/null || { ok=0; break; }
  done
  [ "$ok" = "1" ]
}

CTL_MM_RAN=false
CTL_MM_OK=false
ctl_run_metamount() {
  CTL_MM_RAN=false
  CTL_MM_OK=false
  if [ -f "$GM_METAMOUNT" ]; then
    CTL_MM_RAN=true
    if sh "$GM_METAMOUNT" >>"$MODDIR/engine.log" 2>&1; then
      CTL_MM_OK=true
      echo "$(date '+%Y-%m-%d %H:%M:%S') [ksu-native] metamount.sh OK" >> "$MODDIR/engine.log"
      return 0
    fi
    echo "$(date '+%Y-%m-%d %H:%M:%S') [ksu-native] metamount.sh FAILED — check engine.log or cold reboot + re-run DFRoot" >> "$MODDIR/engine.log"
    return 1
  fi
  echo "$(date '+%Y-%m-%d %H:%M:%S') [ksu-native] $GM_METAMOUNT not found — cold reboot + re-run DFRoot required" >> "$MODDIR/engine.log"
  return 2
}

# ---------------------------------------------------------------- helpers --
ctl_pkgs() { # echo PERAPP_PKGS value from config
  [ -f "$CFG" ] || return 0
  awk -F= '/^[[:space:]]*PERAPP_PKGS=/{print $2; exit}' "$CFG" | tr -d '"' | tr -d "'"
}

ctl_pkg_ok() { # strict package-name check
  case "$1" in
    ""|*[!A-Za-z0-9._]*) return 1 ;;
  esac
  case "$1" in
    [A-Za-z]*) return 0 ;;
    *) return 1 ;;
  esac
}

ctl_alive() {
  [ -n "$1" ] && [ -d "/proc/$1" ] && ! grep -q '^State:.*Z' "/proc/$1/status" 2>/dev/null
}

ctl_driver_src() { # -> source file the engine serves for payload entry $1
  # $1 = "src|dst" from .list; if a staged dir covers dst, use staged copy
  gm_src=${1%%|*}; gm_dst=${1#*|}
  [ -f "$MLIST" ] || { echo "$gm_src"; return; }
  while IFS='|' read -r s d k; do
    [ "$k" = "dir" ] || continue
    case "$gm_dst" in "$d"/*)
      echo "$STAGE/dir$(echo "$d" | sed 's|/|_|g')/${gm_dst#"$d"/}"
      return ;;
    esac
  done < "$MLIST"
  echo "$gm_src"
}

ctl_has_driver() { # pid -> 0 if the process sees the custom driver
  first=$(sed -n '1p' "$LIST" 2>/dev/null)
  [ -n "$first" ] || return 1
  src=$(ctl_driver_src "$first")
  dst=${first#*|}
  [ -n "$src" ] || return 1
  cmp -s "$src" "/proc/$1/root${GM_ROOT}${dst}" 2>/dev/null
}

ctl_payload_json() { # JSON array of payload entries ($1 = "ksu" to read system/ directly)
  if [ "${1:-}" = "ksu" ]; then
    rows=$(ctl_list_staged_files)
  elif [ -f "$LIST" ]; then
    rows=$(cat "$LIST" 2>/dev/null)
  else
    rows=""
  fi
  out=""
  oldIFS=$IFS; IFS='
'
  for l in $rows; do
    [ -n "$l" ] || continue
    dst=${l#*|}
    if [ -e "${GM_ROOT}${dst}" ] || [ -L "${GM_ROOT}${dst}" ]; then k="replace"; else k="new-file"; fi
    edst=$(printf '%s' "$dst" | sed 's/\\/\\\\/g; s/"/\\"/g')
    [ -n "$out" ] && out="$out,"
    out="$out{\"path\":\"$edst\",\"kind\":\"$k\"}"
  done
  IFS=$oldIFS
  echo "[$out]"
}

ctl_targets_json() { # JSON array of running target processes
  pkgs=$(ctl_pkgs)
  out=""
  [ -n "$pkgs" ] || { echo "[]"; return; }
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    cmd=$({ tr '\0' ' ' < "$d/cmdline"; } 2>/dev/null) || continue
    first=${cmd%% *}
    for pkg in $pkgs; do
      case "$first" in "$pkg"|"$pkg":*)
        if ctl_has_driver "$p"; then dr="custom"; else dr="stock"; fi
        [ -n "$out" ] && out="$out,"
        out="$out{\"pid\":$p,\"pkg\":\"$pkg\",\"driver\":\"$dr\"}"
        ;;
      esac
    done
  done
  echo "[$out]"
}

ctl_global_active() { # 1 if global mounts are ACTIVE somewhere
  backend=$(ctl_backend)
  if [ -z "$(ctl_pkgs)" ] && [ "$backend" = "ksu-native" ]; then
    ctl_ksu_mounted && return 0
    return 1
  fi
  gan=$(GLOBAL_BACKEND="$backend" GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" status 2>/dev/null | grep -c ACTIVE)
  [ "${gan:-0}" -ge 1 ]
}

# ---------------------------------------------------------------- status ----
ctl_status() {
  pkgs=$(ctl_pkgs)
  backend=$(ctl_backend)
  [ -n "$pkgs" ] && mode="perapp" || mode="global"
  # Read payload straight from the $MODDIR/system mirror on disk — .list is
  # only refreshed when gpu_mount.sh runs and can be stale right after clear.
  pc=$(ctl_list_staged_files | wc -l | tr -d ' ')
  pjson=$(ctl_payload_json ksu)
  pc=${pc:-0}
  if [ -f "$PIDFILE" ] && ctl_alive "$(cat "$PIDFILE")"; then
    wr="true"; wpid=$(cat "$PIDFILE")
  else
    wr="false"; wpid=0
  fi
  if [ -f "$MODDIR/skip_mount" ]; then skm="true"; else skm="false"; fi
  if ctl_ksu_staged; then kst="true"; else kst="false"; fi
  if ctl_ksu_mounted; then kmo="true"; else kmo="false"; fi
  if [ -f "$GM_METAMOUNT" ]; then mma="true"; else mma="false"; fi
  if ctl_soft_reboot_needed; then srn="true"; else srn="false"; fi
  if [ "$mode" = "global" ] && [ "$backend" = "ksu-native" ]; then
    ga="$kmo"
  else
    if ctl_global_active; then ga="true"; else ga="false"; fi
  fi
  late=${KSU_LATE_LOAD:-0}
  ver=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)
  drv=""
  [ -f "$SELFILE" ] && drv=$(cat "$SELFILE")
  deps=""
  [ -f "$MODDIR/.deps_report" ] && deps=$(cat "$MODDIR/.deps_report" | tr '\n' ',' | sed 's/,$//')
  rsf=0
  [ -f "$CFG" ] && { grep -q "^[[:space:]]*RESTART_SF=1" "$CFG" 2>/dev/null && rsf=1; }
  ver=$(ctl_json_esc "$ver")
  drv=$(ctl_json_esc "$drv")
  deps=$(ctl_json_esc "$deps")
  echo "{\"mode\":\"$mode\",\"backend\":\"$backend\",\"skip_mount\":$skm,\"ksu_staged\":$kst,\"ksu_mounted\":$kmo,\"metamount_available\":$mma,\"soft_reboot_needed\":$srn,\"version\":\"$ver\",\"driver\":\"$drv\",\"missing_deps\":\"$deps\",\"watcher_running\":$wr,\"watcher_pid\":$wpid,\"global_active\":$ga,\"late_load\":\"$late\",\"restart_sf\":$rsf,\"payload_count\":$pc,\"payload\":$pjson,\"pkgs\":[$(for p in $pkgs; do printf '"%s",' "$p"; done | sed 's/,$//')],\"targets\":$(ctl_targets_json)}"
}

# --------------------------------------------------------------- set-pkgs ---
ctl_set_pkgs() {
  raw=$1
  [ -n "$raw" ] || pa_die "missing package list"
  if [ "$raw" = "-" ]; then
    new=""
  else
    # normalize separators (comma/space) and validate every entry
    norm=$(echo "$raw" | tr ',' ' ' | tr -s ' ')
    new=""
    for p in $norm; do
      ctl_pkg_ok "$p" || pa_die "invalid package name: $p"
      case " $new " in *" $p "*) ;; *) new="$new $p" ;; esac
    done
    new=${new# }
  fi
  # rewrite config: drop ALL old PERAPP_PKGS lines (including the
  # commented example), append the new one
  tmp="$MODDIR/.config.tmp.$$"
  {
    [ -f "$CFG" ] && grep -v 'PERAPP_PKGS=' "$CFG" || true
    [ -n "$new" ] && echo "PERAPP_PKGS=\"$new\"" || true
  } > "$tmp" || pa_die "cannot write config"
  mv "$tmp" "$CFG"
  ctl_sync_skip_mount
  # restart the watcher so a new list takes effect immediately
  if [ -f "$PIDFILE" ] && ctl_alive "$(cat "$PIDFILE")"; then
    sh "$MODDIR/bin/perapp.sh" stop >/dev/null 2>&1
    [ -n "$new" ] && sh "$MODDIR/bin/perapp.sh" start >/dev/null 2>&1
  fi
  if [ -n "$new" ]; then echo "{\"ok\":true,\"pkgs\":\"$new\"}"
  else echo '{"ok":true,"pkgs":""}'; fi
}

# --------------------------------------------------------------- config ----
# Supported toggles (booleans: 0/1). Anything else in config is preserved.
CTL_BOOL_KEYS="RESTART_SF"

ctl_config_get() { # JSON of current settings
  out=""
  [ -f "$CFG" ] || CFG=""
  for k in $CTL_BOOL_KEYS; do
    v=0
    if [ -n "$CFG" ]; then
      cv=$(grep "^[[:space:]]*$k=" "$CFG" 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d '"' | tr -d "'" | tr -d ' ')
      [ "$cv" = "1" ] && v=1
    fi
    [ -n "$out" ] && out="$out,"
    out="$out\"$k\":$v"
  done
  echo "{$out}"
}

ctl_config_set() { # $1=key $2=value — validated, atomic rewrite
  k=$1; v=$2
  # whitelist
  ok=0
  for kk in $CTL_BOOL_KEYS; do [ "$k" = "$kk" ] && ok=1; done
  [ "$ok" = "1" ] || pa_die "unknown setting: $k"
  case "$v" in 0|1) ;; *) pa_die "value must be 0 or 1" ;; esac
  tmp="$MODDIR/.config.tmp.$$"
  {
    [ -f "$CFG" ] && grep -v "^[[:space:]]*$k=" "$CFG" || true
    [ "$v" = "1" ] && echo "$k=1" || true
  } > "$tmp" || pa_die "cannot write config"
  mv "$tmp" "$CFG"
  echo "{\"ok\":true,\"$k\":$v}"
}

# --------------------------------------------------------------- drivers ---
# Zip-based driver management (AdrenoToolsDrivers package format:
# root-level .so files + meta.json). Drivers are NOT embedded in the
# module: drop a zip into one of GM_DRIVER_DIRS and select it from the
# WebUI. Selecting extracts, maps the libs onto vendor paths (payload
# mirror) and re-applies the active mode.
GM_DRIVER_DIRS=${GM_DRIVER_DIRS:-/sdcard/Download /sdcard/GPUDrivers /data/adb/gpu_drivers}
SELFILE="$MODDIR/.driver_sel"

ctl_uzp() { # unzip -p: print one member of a zip
  if command -v unzip >/dev/null 2>&1; then unzip -p "$@"
  elif [ -x /data/adb/ksu/bin/busybox ]; then /data/adb/ksu/bin/busybox unzip -p "$@"
  elif [ -x /data/adb/ap/bin/busybox ]; then /data/adb/ap/bin/busybox unzip -p "$@"
  else return 1; fi
}
ctl_uzx() { # unzip -o -q <zip> -d <dir>
  if command -v unzip >/dev/null 2>&1; then unzip -o -q "$1" -d "$2"
  elif [ -x /data/adb/ksu/bin/busybox ]; then /data/adb/ksu/bin/busybox unzip -o -q "$1" -d "$2"
  elif [ -x /data/adb/ap/bin/busybox ]; then /data/adb/ap/bin/busybox unzip -o -q "$1" -d "$2"
  else return 1; fi
}

ctl_meta_get() { # <zip> <key> -> value from the zip's meta.json
  # handles both "key":"value" and "key":123
  ctl_uzp "$1" meta.json 2>/dev/null \
    | sed -n -e "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
             -e "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1
}

ctl_drivers_list() { # JSON array of driver zips found in the scan dirs
  out=""
  for d in $GM_DRIVER_DIRS; do
    [ -d "$d" ] || continue
    for z in "$d"/*.zip; do
      [ -f "$z" ] || continue
      name=$(ctl_meta_get "$z" name)
      ver=$(ctl_meta_get "$z" driverVersion)
      api=$(ctl_meta_get "$z" minApi)
      [ -n "$name" ] || name=$(basename "$z" .zip)
      sel="false"
      [ -f "$SELFILE" ] && [ "$(cat "$SELFILE")" = "$z" ] && sel="true"
      [ -n "$out" ] && out="$out,"
      out="$out{\"path\":\"$z\",\"name\":\"$name\",\"version\":\"${ver:-?}\",\"minApi\":\"${api:-?}\",\"selected\":$sel}"
    done
  done
  echo "[$out]"
}

ctl_getprop() { # safe getprop (absent in test harness)
  command -v getprop >/dev/null 2>&1 && getprop "$1" 2>/dev/null
}

# Every existing vendor path the system's Vulkan loader may open:
#  * libraries named by ICD manifests in /vendor/etc/vulkan/icd.d/*.json
#    (MODERN firmware prefers these; the referenced lib can have ANY name)
#  * the legacy hw module /vendor/lib64/hw/vulkan.$(ro.hardware.vulkan).so
#  * every vulkan.*.so found in the sphal search dirs
# Mounting our driver over ALL of them guarantees whichever file the
# loader opens, it gets ours.
ctl_vulkan_targets() {
  out=""
  rd="${GM_ROOT}"
  # 1) ICD manifest libraries
  if [ -d "$rd/vendor/etc/vulkan/icd.d" ]; then
    for j in "$rd"/vendor/etc/vulkan/icd.d/*.json; do
      [ -f "$j" ] || continue
      lp=$(sed -n 's/.*"library_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$j" | head -n 1)
      [ -n "$lp" ] || continue
      case "$lp" in
        /*) [ -f "$rd$lp" ] && out="$out $rd$lp" ;;
        *)
          for d in /vendor/lib64 /vendor/lib64/hw /vendor/lib64/egl \
                   /odm/lib64 /odm/lib64/hw /odm/lib64/egl; do
            [ -f "$rd$d/$lp" ] && out="$out $rd$d/$lp"
          done
          ;;
      esac
    done
  fi
  # 2) legacy hw module path
  hw=$(ctl_getprop ro.hardware.vulkan)
  [ -n "$hw" ] && [ -f "$rd/vendor/lib64/hw/vulkan.$hw.so" ] \
    && out="$out $rd/vendor/lib64/hw/vulkan.$hw.so"
  # 3) every existing vulkan.*.so in the sphal search dirs
  for d in /vendor/lib64 /vendor/lib64/hw /vendor/lib64/egl \
           /odm/lib64 /odm/lib64/hw /odm/lib64/egl; do
    for f in "$rd"$d/vulkan.*.so; do
      [ -f "$f" ] && out="$out $f"
    done
  done
  echo "$out" | tr ' ' '\n' | awk 'NF' | sort -u
}

# Map an extracted AdrenoToolsDrivers dir ($1 = cache, $2 = main lib,
# $3 = destination system root) onto vendor paths. Sets CTL_NTARGETS.
ctl_map_driver_to_dir() {
  cache=$1; lib=$2; sys=$3
  mkdir -p "$sys" || return 1
  # --- vulkan driver: cover EVERY path the loader might use -----------
  targets=$(ctl_vulkan_targets)
  [ -n "$targets" ] || targets="${GM_ROOT}/vendor/lib64/hw/vulkan.adreno.so"
  CTL_NTARGETS=0
  for t in $targets; do
    lt=${t#"$GM_ROOT"}
    mkdir -p "$sys$(dirname "$lt")" || return 1
    cp -f "$cache/$lib" "$sys$lt" || return 1
    CTL_NTARGETS=$((CTL_NTARGETS+1))
  done
  # --- remaining zip libs ---
  for f in "$cache"/*.so; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    [ "$b" = "$lib" ] && continue
    case "$b" in
      libEGL_*|libGLESv2_*|libGLESv1_CM_*)
        role=$(printf '%s' "$b" | cut -d_ -f1)
        for e in "${GM_ROOT}"/vendor/lib64/egl/"$role"_*.so; do
          [ -f "$e" ] || continue
          mkdir -p "$sys/vendor/lib64/egl" || return 1
          cp -f "$f" "$sys/vendor/lib64/egl/$(basename "$e")" || return 1
        done
        mkdir -p "$sys/vendor/lib64/egl" || return 1
        cp -f "$f" "$sys/vendor/lib64/egl/$b" || return 1
        ;;
      *)
        keep=0
        [ -f "${GM_ROOT}/vendor/lib64/$b" ] && keep=1
        if [ "$keep" = "0" ]; then
          for g in "$cache"/*.so; do
            [ -f "$g" ] || continue
            [ "$(basename "$g")" = "$b" ] && continue
            if grep -qsF "$b" "$g"; then keep=1; break; fi
          done
        fi
        if [ "$keep" = "1" ]; then
          # For ksu-native there is NO merged-dir staging penalty: KernelSU
          # overlays individual files/dirs itself, so NEW support libs can
          # stay in /vendor/lib64 (the linker's primary search dir) rather
          # than being relocated to /vendor/lib64/egl. Keep the bind-era
          # relocation only for bind/perapp modes.
          if [ "$(ctl_backend)" != "ksu-native" ] \
             && [ ! -f "${GM_ROOT}/vendor/lib64/$b" ] && [ -d "${GM_ROOT}/vendor/lib64/egl" ]; then
            mkdir -p "$sys/vendor/lib64/egl" || return 1
            cp -f "$f" "$sys/vendor/lib64/egl/$b" || return 1
          else
            mkdir -p "$sys/vendor/lib64" || return 1
            cp -f "$f" "$sys/vendor/lib64/$b" || return 1
          fi
        fi
        ;;
    esac
  done
  return 0
}

ctl_set_backend() { # $1 = ksu-native | bind
  b=$1
  case "$b" in ksu-native|bind) ;; *) pa_die "backend must be ksu-native or bind" ;; esac
  tmp="$MODDIR/.config.tmp.$$"
  {
    [ -f "$CFG" ] && grep -v '^[[:space:]]*GLOBAL_BACKEND=' "$CFG" || true
    echo "GLOBAL_BACKEND=\"$b\""
  } > "$tmp" || pa_die "cannot write config"
  mv "$tmp" "$CFG"
  ctl_sync_skip_mount
  if [ -z "$(ctl_pkgs)" ] && [ "$b" = "ksu-native" ]; then
    if ctl_has_manual_bind; then
      GLOBAL_BACKEND=ksu-native GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >/dev/null 2>&1 || true
      rm -f "$MODDIR/.saved.list" "$MODDIR/.saved.mlist"
    fi
    if ctl_ksu_staged; then
      GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" ksu-stage >/dev/null 2>&1 || true
      ctl_mark_soft_reboot
    fi
  fi
  echo "{\"ok\":true,\"backend\":\"$b\"}"
}

ctl_driver_select() { # $1 = zip path (must live inside a scan dir)
  z=$1
  ok=0
  for d in $GM_DRIVER_DIRS; do
    case "$z" in "$d"/*.zip) [ -f "$z" ] && ok=1 ;; esac
  done
  [ "$ok" = "1" ] || pa_die "path not allowed (must be a .zip inside: $(echo $GM_DRIVER_DIRS))"
  cache="$MODDIR/.drivercache"
  pkgs=$(ctl_pkgs)
  backend=$(ctl_backend)
  if [ -z "$pkgs" ] && [ "$backend" = "ksu-native" ]; then
    # ksu-native global mode: extract + map into a staging tree FIRST so
    # an invalid zip or missing libs never clobbers the current payload.
    rm -rf "$MODDIR/.drivercache.new" "$MODDIR/.system.new"
    mkdir -p "$MODDIR/.drivercache.new" || pa_die "cannot create cache"
    ctl_uzx "$z" "$MODDIR/.drivercache.new" \
      || { rm -rf "$MODDIR/.drivercache.new" "$MODDIR/.system.new"; pa_die "cannot extract zip"; }
    cache="$MODDIR/.drivercache.new"
    lib=$(ctl_meta_get "$z" libraryName)
    if [ -z "$lib" ] || [ ! -f "$cache/$lib" ]; then
      lib=""
      for f in "$cache"/vulkan.*.so; do
        [ -f "$f" ] && { lib=$(basename "$f"); break; }
      done
    fi
    if [ -z "$lib" ] || [ ! -f "$cache/$lib" ]; then
      rm -rf "$MODDIR/.drivercache.new" "$MODDIR/.system.new"
      pa_die "no vulkan driver library found in zip"
    fi
    sys_new="$MODDIR/.system.new"
    ctl_map_driver_to_dir "$cache" "$lib" "$sys_new" \
      || { rm -rf "$MODDIR/.drivercache.new" "$MODDIR/.system.new"; pa_die "cannot map driver libs"; }
    miss=$(ctl_deps_report "$sys_new")
    if [ -n "$miss" ]; then
      echo "$(date '+%Y-%m-%d %H:%M:%S') [ksu-native] WARN: unresolved deps in $z: $(echo "$miss" | tr '\n' ' ')" >> "$MODDIR/engine.log"
    fi
    sh "$MODDIR/bin/perapp.sh" stop >/dev/null 2>&1
    if ctl_has_manual_bind; then
      GLOBAL_BACKEND=ksu-native GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >>"$MODDIR/engine.log" 2>&1 || true
    fi
    rm -rf "$MODDIR/.drivercache" && mv "$cache" "$MODDIR/.drivercache"
    mkdir -p "$MODDIR/system"
    rm -rf "$MODDIR/system/vendor" "$MODDIR/system/odm"
    for sub in "$sys_new"/*; do
      [ -e "$sub" ] || continue
      mv "$sub" "$MODDIR/system/" || { rm -rf "$sys_new"; pa_die "cannot install staged driver into system/"; }
    done
    rm -rf "$sys_new"
    rm -f "$MODDIR/.saved.list" "$MODDIR/.saved.mlist"
    rm -f "$MODDIR/skip_mount"
    GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" ksu-stage >>"$MODDIR/engine.log" 2>&1 \
      || pa_die "ksu-stage failed — see engine.log"
    echo "$z" > "$SELFILE.tmp.$$" && mv -f "$SELFILE.tmp.$$" "$SELFILE"
    if [ -n "$miss" ]; then
      printf '%s\n' "$miss" > "$MODDIR/.deps_report"
    else
      rm -f "$MODDIR/.deps_report"
      : > "$MODDIR/.deps_report"
    fi
    ctl_mark_soft_reboot
    ctl_run_metamount || true
    edeps=$(printf '%s' "$miss" | tr '\n' ',' | sed 's/,$//')
    edeps=$(ctl_json_esc "$edeps")
    echo "{\"ok\":true,\"backend\":\"ksu-native\",\"vulkan_targets\":$CTL_NTARGETS,\"missing_deps\":\"$edeps\",\"metamount_ran\":$CTL_MM_RAN,\"metamount_ok\":$CTL_MM_OK,\"soft_reboot_needed\":true,\"applying\":false}"
    return 0
  fi

  # bind / perapp modes: keep runtime bind-mount behavior.
  # NOTE: staging is NOT deleted here. It may still be the live mount
  # source for /vendor/lib64 in init/zygote namespaces — deleting it now
  # would empty the mounted dir and crash vendor HALs that dlopen from
  # it (SIGSEGV in display.allocator / media codecs -> soft reboot).
  rm -rf "$cache"
  mkdir -p "$cache" || pa_die "cannot create cache"
  ctl_uzx "$z" "$cache" || pa_die "cannot extract zip"
  lib=$(ctl_meta_get "$z" libraryName)
  if [ -z "$lib" ] || [ ! -f "$cache/$lib" ]; then
    lib=""
    for f in "$cache"/vulkan.*.so; do
      [ -f "$f" ] && { lib=$(basename "$f"); break; }
    done
  fi
  [ -n "$lib" ] && [ -f "$cache/$lib" ] || pa_die "no vulkan driver library found in zip"
  touch "$MODDIR/skip_mount" 2>/dev/null || true
  rm -f "$MODDIR/.saved.list" "$MODDIR/.saved.mlist"
  sys="$MODDIR/system"
  rm -rf "$sys"
  mkdir -p "$sys"
  ctl_map_driver_to_dir "$cache" "$lib" "$sys" || pa_die "cannot install driver libs"
  echo "$z" > "$SELFILE.tmp.$$" && mv -f "$SELFILE.tmp.$$" "$SELFILE"
  # EVERYTHING heavy runs in the background: unmount the old driver,
  # full dependency analysis, then apply. This call returns immediately.
  setsid nohup sh -c '
    MODDIR="'"$MODDIR"'"
    echo "" > "$MODDIR/.deps_report"
    GLOBAL_BACKEND=bind GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >> "$MODDIR/engine.log" 2>&1
    miss=$(sh "$MODDIR/bin/webui_ctl.sh" deps-report 2>/dev/null)
    [ -n "$miss" ] && printf "%s" "$miss" > "$MODDIR/.deps_report"
    sh "$MODDIR/bin/autostart.sh" >> "$MODDIR/engine.log" 2>&1
  ' >/dev/null 2>&1 &
  echo "{\"ok\":true,\"vulkan_targets\":$CTL_NTARGETS,\"applying\":true}"
}

# ---------------------------------------------------------------- deps ------
# Shell DT_NEEDED approximation: extract every *.so name referenced by
# the payload libraries and report those resolvable NOWHERE (not in the
# payload mirror, not on vendor/odm, not in /system). Common bionic
# system libs are skipped — they live in the default linker namespace.
GM_SYS_LIBS=" libc.so libm.so libdl.so libc++.so libcutils.so liblog.so
 libbase.so libutils.so libz.so libsync.so libhardware.so libhidlbase.so
 libnativewindow.so libvndksupport.so libbinder_ndk.so libdexfile.so
 libutils_proto.so libprocessgroup.so libc_malloc_debug.so
 libandroid_runtime_lazy.so libbinder_wrapper.so "

ctl_dep_resolvable() { # $1 = lib name, $2 = sys_root (optional) -> 0 when found somewhere
  case "$GM_SYS_LIBS" in *" $1 "*) return 0 ;; esac
  for d in /vendor/lib64 /vendor/lib64/hw /vendor/lib64/egl \
           /vendor/lib /vendor/lib/hw /vendor/lib/egl \
           /odm/lib64 /odm/lib64/hw /odm/lib64/egl \
           /odm/lib /odm/lib/hw /odm/lib/egl /system/lib64 /system/lib; do
    [ -f "${GM_ROOT}$d/$1" ] && return 0
  done
  sroot=${2:-$MODDIR/system}
  for d in "$sroot"/vendor/lib64 "$sroot"/vendor/lib64/hw \
           "$sroot"/vendor/lib64/egl "$sroot"/vendor/lib \
           "$sroot"/vendor/lib/hw "$sroot"/vendor/lib/egl \
           "$sroot"/odm/lib64 "$sroot"/odm/lib "$sroot"/system/lib64; do
    [ -f "$d/$1" ] && return 0
  done
  return 1
}

ctl_deps_report() { # $1 = sys_root (optional) -> lines of "missinglib <- referencinglib"
  sroot=${1:-$MODDIR/system}
  [ -d "$sroot" ] || return 0
  for f in "$sroot"/vendor/lib64/*.so \
           "$sroot"/vendor/lib64/hw/*.so \
           "$sroot"/vendor/lib64/egl/*.so \
           "$sroot"/vendor/lib/*.so \
           "$sroot"/vendor/lib/hw/*.so \
           "$sroot"/vendor/lib/egl/*.so \
           "$sroot"/odm/lib64/*.so "$sroot"/odm/lib/*.so; do
    [ -f "$f" ] || continue
    if command -v strings >/dev/null 2>&1; then
      names=$(strings "$f" 2>/dev/null | grep -oE '[A-Za-z0-9_.@+-]+\.so' | sort -u)
    else
      names=$(grep -aoE '[A-Za-z0-9_.@+-]+\.so' "$f" 2>/dev/null | sort -u)
    fi
    for n in $names; do
      [ -n "$n" ] || continue
      ctl_dep_resolvable "$n" "$sroot" || echo "$n <- $(basename "$f")"
    done
  done | sort -u
}

ctl_doctor() { # print a diagnostic report of the whole chain; $2 = app pid to inspect
  echo "==================== live_gpu_driver doctor ===================="
  ver=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)
  backend=$(ctl_backend)
  pkgs=$(ctl_pkgs)
  echo "module:        $ver"
  if [ -n "$pkgs" ]; then
    echo "mode:          perapp"
  else
    echo "mode:          global"
  fi
  echo "global backend: $backend"
  if [ -f "$MODDIR/skip_mount" ]; then
    echo "skip_mount:    present (KernelSU module mount disabled for this module)"
  else
    echo "skip_mount:    absent (KernelSU native mounter will mount system/vendor)"
  fi
  if [ -f "$GM_METAMOUNT" ]; then
    echo "metamount.sh:  found ($GM_METAMOUNT)"
  else
    echo "metamount.sh:  MISSING ($GM_METAMOUNT) — cold reboot + re-run DFRoot needed"
  fi
  drv=""
  [ -f "$SELFILE" ] && drv=$(cat "$SELFILE")
  echo "driver zip:    ${drv:-none}"
  if [ -z "$pkgs" ] && [ "$backend" = "ksu-native" ]; then
    staged_rows=$(ctl_list_staged_files)
  elif [ -f "$LIST" ]; then
    staged_rows=$(cat "$LIST" 2>/dev/null)
  else
    staged_rows=""
  fi
  n=$(printf '%s\n' "$staged_rows" | grep -c . || true)
  echo "payload files: ${n:-0}"
  if [ "${n:-0}" != "0" ]; then
    printf '%s\n' "$staged_rows" | cut -d'|' -f2 | head -n 12 | sed 's/^/  /'
  fi
  if [ -z "$pkgs" ] && [ "$backend" = "ksu-native" ]; then
    echo "---------------- ksu-native staging (system/vendor + system/odm) ----------"
    if ctl_ksu_staged; then
      for d in "$MODDIR/system" "$MODDIR/system/vendor" "$MODDIR/system/vendor/lib64" \
               "$MODDIR/system/vendor/lib64/hw" "$MODDIR/system/vendor/lib64/egl" \
               "$MODDIR/system/vendor/lib" "$MODDIR/system/odm"; do
        [ -d "$d" ] || continue
        echo "  dir $(stat -c '%u:%g %a' "$d" 2>/dev/null || echo '?') $d"
      done
      for f in $(find "$MODDIR/system/vendor" "$MODDIR/system/odm" -type f 2>/dev/null); do
        m=$(stat -c '%a' "$f" 2>/dev/null || echo '?')
        o=$(stat -c '%u:%g' "$f" 2>/dev/null || echo '?')
        lbl=$(ls -Z "$f" 2>/dev/null | awk 'NR==1{print $1}')
        flag=""
        [ "$m" = "644" ] || flag=" [BAD MODE — want 0644]"
        [ "$o" = "0:0" ] || flag="$flag [BAD OWNER — want 0:0]"
        case "$lbl" in *same_process_hal_file*|*vendor_file*) ;; *) [ -n "$lbl" ] && flag="$flag [LABEL: $lbl]" ;; esac
        echo "  $m $o ${lbl:-no-label} ${f#"$MODDIR/system"}$flag"
      done
    else
      echo "  nothing staged under $MODDIR/system/vendor (stock driver)"
    fi
  fi
  # pid set: the engine's targets, or the test override
  if [ -n "$GM_TEST_PIDS" ]; then
    dpids="$GM_TEST_PIDS"
  else
    dpids="1 $(pidof zygote64 2>/dev/null) $(pidof zygote 2>/dev/null) $(pidof surfaceflinger 2>/dev/null)"
  fi
  echo "---------------- device vulkan discovery -----------------------"
  echo "ro.hardware.vulkan: $(ctl_getprop ro.hardware.vulkan || echo '(unavailable)')"
  echo "ro.hardware.egl:    $(ctl_getprop ro.hardware.egl || echo '(unavailable)')"
  if [ -d "${GM_ROOT}/vendor/etc/vulkan/icd.d" ]; then
    echo "ICD manifests:"
    for j in "${GM_ROOT}"/vendor/etc/vulkan/icd.d/*.json; do
      [ -f "$j" ] || continue
      lp=$(sed -n 's/.*"library_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$j" | head -n 1)
      echo "  $j -> ${lp:-?}"
    done
  else
    echo "ICD manifests: none (loader uses the legacy hw module path)"
  fi
  echo "vulkan libs on vendor (mount targets):"
  for t in $(ctl_vulkan_targets); do
    echo "  $t"
  done
  echo "---------------- mounts by namespace ---------------------------"
  for p in $dpids ${2:-}; do
    case "$p" in ''|*[!0-9]*) continue ;; esac
    [ -d "/proc/$p" ] || continue
    m=$(grep -c "live_gpu_driver\|\.staging" "/proc/$p/mountinfo" 2>/dev/null || true)
    echo "  pid $p ($(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')): ${m:-0} module mounts"
  done
  echo "---------------- does the payload reach processes? --------------"
  if [ "${n:-0}" != "0" ]; then
    first=$(printf '%s\n' "$staged_rows" | sed -n '1p')
    # cut-based parsing: parameter-expansion stripping misbehaves in
    # some on-device shells (mksh/busybox ash pattern quirks with '|')
    src=$(printf '%s' "$first" | cut -d'|' -f1)
    dst=$(printf '%s' "$first" | cut -d'|' -f2)
    src=$(ctl_driver_src "$first")
    for p in $dpids ${2:-}; do
      [ -d "/proc/$p" ] || continue
      if ctl_has_driver "$p"; then r="SEES custom driver"; else r="sees STOCK (or mount missing)"; fi
      echo "  pid $p: $r  [$dst]"
    done
    # what is the app actually mapping?
    for p in ${2:-}; do
      case "$p" in ''|*[!0-9]*) continue ;; esac
      [ -d "/proc/$p" ] || continue
      echo "  vulkan libs mapped in pid $p:"
      awk '{print $6}' "/proc/$p/maps" 2>/dev/null | grep -i "vulkan" | sort -u | sed 's/^/    /'
    done
  fi
  echo "---------------- labels + modes ---------------------------------"
  if [ "${n:-0}" != "0" ]; then
    first=$(printf '%s\n' "$staged_rows" | sed -n '1p')
    dst=$(printf '%s' "$first" | cut -d'|' -f2)
    src=$(ctl_driver_src "$first")
    echo "  payload ($src):"
    ls -lZ "$src" 2>&1 | sed 's/^/    /'
    echo "  vendor (${GM_ROOT}${dst}):"
    ls -lZ "${GM_ROOT}${dst}" 2>&1 | sed 's/^/    /'
    echo "  (payload must be world-readable AND carry the vendor label;"
    echo "   an empty/mismatched label here = chcon is failing in your"
    echo "   su context -> apps get 'no vulkan device'. The module's"
    echo "   sepolicy.rule fallback covers this once loaded: reboot once"
    echo "   after installing the module, then re-apply.)"
  fi
  echo "---------------- stale staged mounts ----------------------------"
  zpid=$(pidof zygote64 2>/dev/null | awk '{print $1}')
  if [ -n "$zpid" ] && [ -d "/proc/$zpid" ]; then
    mounted=$(grep -o " /[^ ]*\.staging[^ ]*" "/proc/$zpid/mountinfo" 2>/dev/null | sort -u)
    found_stale=0
    for m in $mounted; do
      keep=0
      if [ -f "$MODDIR/.saved.mlist" ]; then
        while IFS='|' read -r s d k; do
          [ "$k" = "dir" ] || continue
          case "$m" in *"$(echo "$d" | sed 's|/|_|g')"*) keep=1 ;; esac
        done < "$MODDIR/.saved.mlist"
      fi
      if [ "$keep" = "0" ]; then
        found_stale=1
        echo "  WARNING: stale staged mount in zygote64 ns: $m"
        echo "  (left over from a previous driver selection)"
        echo "  fix: WebUI -> Use stock, then re-select the driver"
      fi
    done
    [ -z "$mounted" ] && echo "  none"
    [ -n "$mounted" ] && [ "$found_stale" = "0" ] && echo "  all staged mounts match the current plan"
  else
    echo "  zygote64 not found"
  fi
  echo "---------------- dependency check -------------------------------"
  miss=$(ctl_deps_report)
  if [ -n "$miss" ]; then
    echo "  referenced but UNRESOLVED libraries (dlopen will fail ->"
    echo "  'no vulkan device'). Fix: use a driver zip that ships them,"
    echo "  or pick the v849 Qualcomm package / Turnip instead:"
    printf '%s\n' "$miss" | sed 's/^/    /'
  else
    echo "  all referenced libraries resolve (payload or vendor)"
  fi
  echo "---------------- staged dir sanity ------------------------------"
  if [ -f "$MODDIR/.saved.mlist" ]; then
    while IFS='|' read -r s d k; do
      [ "$k" = "dir" ] || continue
      stage="$STAGE/dir$(echo "$d" | sed 's|/|_|g')"
      orig=$(ls "${GM_ROOT}$d" 2>/dev/null | wc -l)
      stag=$(ls "$stage" 2>/dev/null | wc -l)
      if [ "$stag" -lt "$orig" ]; then
        echo "  WARNING: staged $d has $stag entries, vendor has $orig —"
        echo "  staging copy is INCOMPLETE; re-select the driver"
      else
        sz=""
        command -v du >/dev/null 2>&1 && sz=$(du -sh "$stage" 2>/dev/null | awk '{print $1}')
        echo "  $d: staged $stag entries (vendor $orig) OK${sz:+ [$sz]}"
      fi
    done < "$MODDIR/.saved.mlist"
  else
    echo "  no staged dirs in the current plan"
  fi
  echo "---------------- recent SELinux denials (avc) -------------------"
  avc=$(timeout 5 logcat -d -t 500 2>/dev/null \
         | grep "avc.*denied" | grep -iE "gpu|vulkan|egl|vendor|live_gpu|adreno" | tail -n 5)
  if [ -n "$avc" ]; then
    printf '%s\n' "$avc" | sed 's/^/  /'
    echo "  (if these name the module payload: the bundled sepolicy.rule"
    echo "   should cover it after one reboot; if not, report this output)"
  else
    echo "  none in the recent log"
  fi
  echo "---------------- self-test (bind-mount primitives) --------------"
  GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" selftest 2>&1 | sed 's/^/  /'
  echo "---------------- engine.log (last 25 lines) --------------------"
  tail -n 25 "$MODDIR/engine.log" 2>/dev/null | sed 's/^/  /'
  echo "================================================================"
}

ctl_driver_clear() { # back to stock: empty payload, drop mounts
  # kill any pending background apply first — otherwise it would
  # remount the driver right after we clear it (race when
  # driver-select is immediately followed by driver-clear)
  pkill -f "$MODDIR/bin/autostart" 2>/dev/null
  pkill -f "$MODDIR/bin/gpu_mount.sh mount" 2>/dev/null
  pkill -f "$MODDIR/bin/webui_ctl.sh deps-report" 2>/dev/null
  pkill -f "$MODDIR/.drivercache" 2>/dev/null
  sleep 0.5
  if [ -z "$(ctl_pkgs)" ] && [ "$(ctl_backend)" = "ksu-native" ]; then
    had_staged=0
    ctl_ksu_staged && had_staged=1
    sh "$MODDIR/bin/perapp.sh" stop >/dev/null 2>&1
    if ctl_has_manual_bind; then
      GLOBAL_BACKEND=ksu-native GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >/dev/null 2>&1 || true
    fi
    GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" ksu-clean >/dev/null 2>&1 || true
    rm -f "$LIST"
    rm -rf "$MODDIR/.drivercache" 2>/dev/null
    mkdir -p "$MODDIR/system"
    rm -f "$SELFILE" "$MODDIR/.saved.list" "$MODDIR/.saved.mlist" "$MODDIR/.deps_report" 2>/dev/null
    [ "$had_staged" = "1" ] && ctl_mark_soft_reboot
    ctl_run_metamount || true
    if ctl_soft_reboot_needed; then srn=true; else srn=false; fi
    echo "{\"ok\":true,\"backend\":\"ksu-native\",\"metamount_ran\":$CTL_MM_RAN,\"metamount_ok\":$CTL_MM_OK,\"soft_reboot_needed\":$srn}"
    return 0
  fi
  # bind / perapp: sometimes the background job isn't fully dead yet — retry
  # up to 3 times until the driver sel file is actually gone
  i=0
  while [ $i -lt 3 ]; do
    GLOBAL_BACKEND=bind GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount >/dev/null 2>&1
    # staging is removed by the engine's unmount (which refuses to delete
    # it while still mounted — see gm_stage_clean). Never rm it here:
    # it may still be the live mount source for /vendor/lib64.
    rm -rf "$MODDIR/system" "$MODDIR/.drivercache" 2>/dev/null
    mkdir -p "$MODDIR/system"
    rm -f "$SELFILE" "$LIST" "$MODDIR/.saved.list" "$MODDIR/.saved.mlist" "$MODDIR/.deps_report" 2>/dev/null
    # check: is the selection marker gone and system empty?
    if [ ! -f "$SELFILE" ] && [ ! -f "$MODDIR/system/vendor/lib64/hw/vulkan.adreno.so" ]; then
      break
    fi
    pkill -f "$MODDIR/bin/autostart" 2>/dev/null
    pkill -f "$MODDIR/bin/gpu_mount.sh" 2>/dev/null
    sleep 0.5
    i=$((i+1))
  done
  echo '{"ok":true}'
}

case "${1:-}" in
  status)       ctl_status ;;
  drivers)      ctl_drivers_list ;;
  doctor)       ctl_doctor "${2:-}" ;;
  deps-report)  ctl_deps_report ;;
  config-get)    ctl_config_get ;;
  config-set)    [ -n "${2:-}" ] && [ -n "${3:-}" ] || pa_die "usage: config-set <key> <0|1>"; ctl_config_set "$2" "$3" ;;
  driver-select) [ -n "${2:-}" ] || pa_die "usage: driver-select <zip>"; ctl_driver_select "$2" ;;
  driver-clear) ctl_driver_clear ;;
  set-pkgs)     [ -n "${2:-}" ] || pa_die "usage: set-pkgs <list|->"; ctl_set_pkgs "$2" ;;
  set-backend)  [ -n "${2:-}" ] || pa_die "usage: set-backend <ksu-native|bind>"; ctl_set_backend "$2" ;;
  list-apps)
    out=""
    for p in $(pm list packages -3 2>/dev/null | sed 's/^package://'); do
      ctl_pkg_ok "$p" || continue
      [ -n "$out" ] && out="$out,"
      out="$out\"$p\""
    done
    echo "[$out]"
    ;;
  start-watcher) sh "$MODDIR/bin/perapp.sh" start 2>&1 ;;
  stop-watcher)  sh "$MODDIR/bin/perapp.sh" stop 2>&1 ;;
  apply)
    GM_RUN_METAMOUNT=1 sh "$MODDIR/bin/autostart.sh" 2>&1
    rc=$?
    if [ -z "$(ctl_pkgs)" ] && [ "$(ctl_backend)" = "ksu-native" ]; then
      if [ "$rc" != "0" ]; then
        echo "apply failed — check doctor/engine.log"
        exit "$rc"
      fi
      ctl_mark_soft_reboot
      if [ -f "$GM_METAMOUNT" ]; then
        echo "staged & metamount.sh ran — soft reboot to apply"
      else
        echo "staged — $GM_METAMOUNT not found; cold reboot + re-run DFRoot to mount"
      fi
      exit 0
    fi
    [ "$rc" = "0" ] || exit "$rc"
    echo "applied"
    ;;
  unmount)
    sh "$MODDIR/bin/perapp.sh" stop >/dev/null 2>&1
    if [ -z "$(ctl_pkgs)" ] && [ "$(ctl_backend)" = "ksu-native" ]; then
      had_staged=0
      ctl_ksu_staged && had_staged=1
      if ctl_has_manual_bind; then
        GLOBAL_BACKEND=ksu-native GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount 2>&1 || true
      fi
      GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" ksu-clean 2>&1 || true
      rm -f "$SELFILE" "$LIST" "$MODDIR/.deps_report" "$MODDIR/.saved.list" "$MODDIR/.saved.mlist"
      [ "$had_staged" = "1" ] && ctl_mark_soft_reboot
      ctl_run_metamount || true
      if [ "$CTL_MM_RAN" = "true" ] && [ "$CTL_MM_OK" = "true" ]; then
        echo "removed system/vendor & ran metamount.sh — soft reboot to restore stock"
      elif [ "$CTL_MM_RAN" = "true" ]; then
        echo "removed system/vendor (metamount.sh failed — check engine.log or cold reboot + re-run DFRoot)"
      else
        echo "removed system/vendor — $GM_METAMOUNT not found; cold reboot + re-run DFRoot"
      fi
      exit 0
    fi
    GM_QUIET=1 sh "$MODDIR/bin/gpu_mount.sh" unmount 2>&1
    echo "unmounted"
    ;;
  soft-reboot)
    if [ -x "$GM_KSUD" ]; then
      "$GM_KSUD" soft-reboot
      rc=$?
      if [ "$rc" = "0" ]; then
        rm -f "$MODDIR/.soft_reboot_pending"
        echo '{"ok":true,"method":"ksud"}'
        exit 0
      fi
      pa_die "ksud soft-reboot failed (exit $rc)"
    elif command -v setprop >/dev/null 2>&1; then
      setprop ctl.restart zygote
      rc=$?
      if [ "$rc" = "0" ]; then
        rm -f "$MODDIR/.soft_reboot_pending"
        echo '{"ok":true,"method":"zygote"}'
        exit 0
      fi
      pa_die "setprop ctl.restart zygote failed (exit $rc)"
    else
      pa_die "neither $GM_KSUD nor setprop found"
    fi
    ;;
  force-stop)
    pkg=${2:-}
    ctl_pkg_ok "$pkg" || pa_die "invalid package name"
    am force-stop "$pkg" 2>&1 && echo '{"ok":true}' || echo '{"ok":false}'
    ;;
  log)
    tail -n 80 "$MODDIR/engine.log" 2>/dev/null | base64 | tr -d '\n'
    echo
    ;;
  *) pa_die "unknown command: ${1:-}" ;;
esac
