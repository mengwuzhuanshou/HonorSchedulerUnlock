#!/system/bin/sh
# ota_wp_fix (v2.4.7): remove OTA slot write protection (read-only dm-linear maps
# and write-protected preloader/lk block nodes).
#
# Honor creates preloader_raw_<slot> as a dm-linear mapping with the -ro flag
# (e.g. /dev/block/mapper/pl_a -> dm-74, sysfs ro=1), and lk/preloader_raw may
# report getro=1 after an OTA install. NEBUMTK's stock route is
# `blockdev --setrw` followed by a getro read-back, but on a dm-linear map
# created read-only that call returns 0 while getro stays 1 (verified live on
# pl_a: blockdev --setrw rc=0, --getro still 1). The real fix is to rebuild the
# same table without -ro via `dmctl replace <name> <targets...>`, then verify
# BOTH blockdev --getro and /sys/block/dm-XX/ro read 0. No data is written;
# idempotent; the vendor recreates -ro maps on the next boot, so this runs at
# every daemon start (boot + panel toggle) when the switch is on.
#
#   $1 = module dir   $2 = 0|1 (ota_wp_fix)
MODDIR=$1
WP_ON=$2
. "$MODDIR/state.sh"
st_init
WP_STF=$ST/otawp
WP_LOG=$ST/log
BLOCK=/dev/block/by-name

if [ "$WP_ON" != "1" ]; then
  echo "off" > "$WP_STF" 2>/dev/null
  exit 0
fi

wp_result=""
wp_ok=0
wp_fail=0
wp_add() {
  # $1 = "name=status", $2 = 0 ok / 1 fail
  wp_result="$wp_result $1"
  if [ "$2" = "0" ]; then wp_ok=$((wp_ok + 1)); else wp_fail=$((wp_fail + 1)); fi
}

wp_one() {
  wp_name=$1
  wp_dev=$BLOCK/$wp_name
  if [ ! -e "$wp_dev" ]; then
    wp_add "$wp_name=missing" 1
    return
  fi
  wp_ro=$(blockdev --getro "$wp_dev" 2>/dev/null)
  case "$wp_ro" in
    0)
      wp_add "$wp_name=rw" 0
      return ;;
    1) ;;
    *)
      wp_add "$wp_name=getro-fail" 1
      return ;;
  esac

  wp_real=$(readlink -f "$wp_dev" 2>/dev/null)
  wp_dm=${wp_real##*/}

  # 1) stock NEBUMTK step: try blockdev --setrw and always read getro back.
  blockdev --setrw "$wp_dev" >/dev/null 2>&1
  wp_ro=$(blockdev --getro "$wp_dev" 2>/dev/null)
  if [ "$wp_ro" = "0" ]; then
    wp_sys=""
    [ -r "/sys/block/$wp_dm/ro" ] && wp_sys=$(cat "/sys/block/$wp_dm/ro" 2>/dev/null)
    if [ -z "$wp_sys" ] || [ "$wp_sys" = "0" ]; then
      wp_add "$wp_name=rw(setrw)" 0
    else
      wp_add "$wp_name=ro-fail(sys=$wp_sys)" 1
    fi
    return
  fi

  # 2) dm-linear read-only map: rebuild the exact table without -ro.
  case "$wp_real" in
    /dev/block/dm-*) ;;
    *)
      wp_add "$wp_name=ro-fail($wp_real)" 1
      return ;;
  esac
  wp_dmname=$(cat "/sys/block/$wp_dm/dm/name" 2>/dev/null)
  if [ -z "$wp_dmname" ]; then
    wp_add "$wp_name=dm-name-missing" 1
    return
  fi
  wp_tbl=$(dmctl table "$wp_dmname" 2>/dev/null)
  if [ -z "$wp_tbl" ]; then
    wp_add "$wp_name=dm-table-fail" 1
    return
  fi

  # dmctl table format, one target per line:
  #   0-15736: linear, 8:0 648
  #   -> dmctl replace <name> linear 0 15736 8:0 648
  set --
  wp_cnt=0
  while IFS= read -r wp_line; do
    case "$wp_line" in
      [0-9]*-[0-9]*:*)
        wp_left=${wp_line%%:*}
        wp_rest=${wp_line#*:}
        wp_rest=${wp_rest# }
        wp_start=${wp_left%-*}
        wp_end=${wp_left#*-}
        wp_len=$((wp_end - wp_start))
        wp_type=${wp_rest%%,*}
        wp_data=""
        case "$wp_rest" in
          *,*) wp_data=${wp_rest#*,}; wp_data=${wp_data# } ;;
        esac
        [ "$wp_len" -gt 0 ] 2>/dev/null || continue
        # shellcheck disable=SC2086
        set -- "$@" "$wp_type" "$wp_start" "$wp_len" $wp_data
        wp_cnt=$((wp_cnt + 1))
        ;;
    esac
  done <<TBL
$wp_tbl
TBL

  if [ "$wp_cnt" -eq 0 ]; then
    wp_add "$wp_name=dm-parse-fail" 1
    return
  fi
  if ! dmctl replace "$wp_dmname" "$@" >/dev/null 2>&1; then
    wp_add "$wp_name=dm-replace-fail" 1
    return
  fi
  wp_ro=$(blockdev --getro "$wp_dev" 2>/dev/null)
  wp_sys=$(cat "/sys/block/$wp_dm/ro" 2>/dev/null)
  if [ "$wp_ro" = "0" ] && [ "$wp_sys" = "0" ]; then
    wp_add "$wp_name=rw(dmctl)" 0
  else
    wp_add "$wp_name=ro-fail(ro=$wp_ro,sys=$wp_sys)" 1
  fi
}

# Both slots: active and inactive. lk is a raw LUN node (getro 0 normally,
# but setrw is attempted if a firmware/OTA marks it read-only), preloader_raw
# is the dm-linear map created -ro by the vendor boot scripts.
for wp_p in preloader_raw_a preloader_raw_b lk_a lk_b; do
  wp_one "$wp_p"
done

wp_result=${wp_result# }
if [ "$wp_fail" -eq 0 ]; then
  wp_state="ok $wp_result"
else
  wp_state="partial($wp_ok/$((wp_ok + wp_fail))) $wp_result"
fi
wp_prev=$(cat "$WP_STF" 2>/dev/null)
echo "$wp_state" > "$WP_STF" 2>/dev/null
if [ "$wp_state" != "$wp_prev" ]; then
  echo "$(date '+%m-%d %H:%M:%S') otawp: $wp_state" >> "$WP_LOG" 2>/dev/null
fi
