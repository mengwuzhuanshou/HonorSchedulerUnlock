#!/system/bin/sh
# ota_wp_fix (safety revision): protect the vendor read-only barrier instead of
# stripping it. The preloader dm-linear map of the active slot is created with
# -ro by the vendor; removing it via `dmctl replace` and leaving it rw until the
# next reboot allowed an accidental shell redirection to overwrite physical
# preloader headers. This script NEVER runs `dmctl replace` and NEVER turns a
# read-only preloader writable. Instead, when WP_ON=1 (and as a safety sweep also
# when WP_ON=0), it verifies read-only state and restores `blockdev --setro` on
# the active slot's non-loop dm preloader node if it was left rw (e.g. by an older
# module build). Inactive preloader keeps its vendor default state. `lk_*` nodes
# are status-reported only. Loop / virtualized by-name links are never touched.
#
#   $1 = module dir   $2 = 0|1 (ota_wp_fix)
MODDIR=$1
WP_ON=$2
. "$MODDIR/state.sh"
st_init
WP_STF=$ST/otawp
WP_LOG=$ST/log
BLOCK=/dev/block/by-name

wp_sys_ro() {
  wr_real=$(readlink -f "$BLOCK/$1" 2>/dev/null)
  wr_base=${wr_real##*/}
  for wr_path in "/sys/class/block/$wr_base/ro" "/sys/block/$wr_base/ro"; do
    if [ -r "$wr_path" ]; then
      cat "$wr_path" 2>/dev/null | tr -d '\r\n'
      return 0
    fi
  done
  printf ''
}

wp_result=""
wp_ok=0
wp_fail=0
wp_add() {
  wp_result="$wp_result $1"
  if [ "$2" = "0" ]; then wp_ok=$((wp_ok + 1)); else wp_fail=$((wp_fail + 1)); fi
}

act_slot=$(getprop ro.boot.slot_suffix 2>/dev/null)
case "$act_slot" in
  _a|_b) ;;
  *) act_slot="" ;;
esac

for wp_p in preloader_raw_a preloader_raw_b; do
  wp_dev=$BLOCK/$wp_p
  if [ ! -e "$wp_dev" ]; then
    wp_add "$wp_p=missing" 1
    continue
  fi
  wp_real=$(readlink -f "$wp_dev" 2>/dev/null)
  if [ -e "$BLOCK/.$wp_p.hsu-real" ] || [ -L "$BLOCK/.$wp_p.hsu-real" ]; then
    wp_add "$wp_p=virtualized" 0
    continue
  fi
  case "$wp_real" in
    *loop*) wp_add "$wp_p=loop-skip" 0; continue ;;
  esac
  wp_ro=$(blockdev --getro "$wp_dev" 2>/dev/null)
  wp_sro=$(wp_sys_ro "$wp_p")
  wp_is_active=0
  [ -n "$act_slot" ] && [ "$wp_p" = "preloader_raw$act_slot" ] && wp_is_active=1

  if [ "$wp_is_active" = "1" ]; then
    # Vendor guarantees active-slot preloader ro=1; restore it if found rw.
    if [ "$wp_ro" = "1" ] && { [ -z "$wp_sro" ] || [ "$wp_sro" = "1" ]; }; then
      wp_add "$wp_p=ro" 0
      continue
    fi
    case "$wp_real" in
      /dev/block/dm-*) ;;
      *)
        wp_add "$wp_p=active-rw-nondm(ro=$wp_ro,sys=$wp_sro)" 1
        continue ;;
    esac
    blockdev --setro "$wp_dev" >/dev/null 2>&1 || true
    wp_ro=$(blockdev --getro "$wp_dev" 2>/dev/null)
    wp_sro=$(wp_sys_ro "$wp_p")
    if [ "$wp_ro" = "1" ] && { [ -z "$wp_sro" ] || [ "$wp_sro" = "1" ]; }; then
      wp_add "$wp_p=ro-restored" 0
    else
      wp_add "$wp_p=ro-restore-fail(ro=$wp_ro,sys=$wp_sro)" 1
    fi
  else
    # Inactive slot preloader defaults to rw in vendor layout: report only.
    wp_add "$wp_p=inactive(ro=$wp_ro,sys=$wp_sro)" 0
  fi
done

for wp_p in lk_a lk_b; do
  wp_dev=$BLOCK/$wp_p
  if [ ! -e "$wp_dev" ]; then
    wp_add "$wp_p=missing" 0
    continue
  fi
  wp_real=$(readlink -f "$wp_dev" 2>/dev/null)
  wp_ro=$(blockdev --getro "$wp_dev" 2>/dev/null)
  case "$wp_real" in
    *loop*) wp_add "$wp_p=loop(ro=$wp_ro)" 0 ;;
    *) wp_add "$wp_p=lk(ro=$wp_ro)" 0 ;;
  esac
done

if [ "$WP_ON" != "1" ]; then
  printf '%s\n' "off" > "$WP_STF" 2>/dev/null
  exit 0
fi

wp_result=${wp_result# }
if [ "$wp_fail" -eq 0 ]; then
  wp_state="ok $wp_result"
else
  wp_state="partial($wp_ok/$((wp_ok + wp_fail))) $wp_result"
fi
wp_prev=$(cat "$WP_STF" 2>/dev/null)
printf '%s\n' "$wp_state" > "$WP_STF" 2>/dev/null
if [ "$wp_state" != "$wp_prev" ]; then
  printf '%s otawp: %s\n' "$(date '+%m-%d %H:%M:%S')" "$wp_state" >> "$WP_LOG" 2>/dev/null
fi
exit 0
