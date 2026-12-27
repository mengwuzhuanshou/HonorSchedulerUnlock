#!/system/bin/sh
# One-click dual-slot unlock for LDY-AN00 (MT6993), invoked from the module WebUI.
#
# While Android is running with temporary root (GhostKey / GhostLock / KSU), write
# the unlocked lk + preloader to BOTH slots: inactive slot first, active slot last.
# Never touches misc, never switches slots, never reboots. The active slot's
# preloader dm-linear read-only map is temporarily rebuilt via `dmctl replace`
# with the verified single-target table (0-15736 linear <dev> 648). Never bypass
# the dm layer to write the raw LUN: if dmctl replace fails or leaves the dm node
# read-only, abort with zero data written. Every partition whose read-only state
# we lifted is restored read-only (blockdev --setro + getro/sysfs readback) after
# final verify, after rollback, on EXIT, and on HUP/INT/TERM.
#
# Commands:
#   apply.sh start       spawn detached worker and return immediately
#   apply.sh run         worker body (internal)
#   apply.sh boot-reset  clear a stale running state at daemon boot
#
# Status file (read by dashboard.sh -> WebUI):
#   /data/adb/honor_charge_unlock/unlock/status
# state=idle|running|done|already|failed
# step=starting|preflight|stage|backup|prepare_rw|write_*|verify|rollback|done
# msg=<human detail>
set -u

SELF=$0
case "$SELF" in
  */*) MODDIR=$(cd "${SELF%/*}/.." 2>/dev/null && pwd) ;;
  *) MODDIR=/data/adb/modules/honor_charge_unlock ;;
esac
[ -n "${MODDIR:-}" ] || MODDIR=/data/adb/modules/honor_charge_unlock
. "$MODDIR/state.sh" || exit 2
st_init || exit 2

UN=$ST/unlock
STATUS=$UN/status
LOCKD=$UN/lock
W=/data/local/tmp/honor_unlock_kit
B=/dev/block/by-name
LK_GZ=$MODDIR/unlock/lk_unlocked.img.gz
PL_GZ=$MODDIR/unlock/preloader_unlocked.img.gz

LK_SHA=44221ecc3703982c48a383a3f19b0f6c8744946627d109a6a408ba0be2b833a6
PL_SHA=4c93eb3c14468e50742bc73cd31312c7ffef4565b1e1b0401a11f28e44c3485a
LK_SIZE=16777216
PL_SIZE=8056832
DM_OFFSET=648
DM_LEN=$((PL_SIZE / 512))
MIN_BATTERY=30
MIN_FREE_KB=131072
EXPECT_MODEL=LDY-AN00
EXPECT_DEVICE=HNLDY-M
EXPECT_PLATFORM=mt6993

write_status() {
  u_st=$1; u_step=$2; u_msg=$3
  mkdir -p "$UN" 2>/dev/null
  u_tmp=$STATUS.tmp.$$
  {
    printf 'state=%s\n' "$u_st"
    printf 'step=%s\n' "$u_step"
    printf 'msg=%s\n' "$u_msg"
    printf 'ts=%s\n' "$(date '+%m-%d %H:%M:%S')"
    printf 'boot=%s\n' "$(st_boot_id)"
  } > "$u_tmp" 2>/dev/null && mv -f "$u_tmp" "$STATUS" 2>/dev/null
  chmod 644 "$STATUS" 2>/dev/null
  chmod 755 "$UN" 2>/dev/null
  return 0
}

release_lock() {
  [ -f "$LOCKD/pid" ] || return 0
  u_lp=$(cat "$LOCKD/pid" 2>/dev/null)
  [ "$u_lp" = "$$" ] || return 0
  rm -f "$LOCKD/pid" "$LOCKD/ts" 2>/dev/null
  rmdir "$LOCKD" 2>/dev/null
  return 0
}

cleanup_work() {
  rm -f "$W/stage/lk.img" "$W/stage/preloader.img" 2>/dev/null
  rm -f "$W/probe/rb.img" "$W/probe/sha.tmp" "$W/probe/misc.first64k" 2>/dev/null
  rm -f "$W/probe/dmctl.err" "$W/probe/write.err" 2>/dev/null
  rmdir "$W/probe" "$W/stage" 2>/dev/null
  release_lock
}

on_exit() {
  u_rc=$?
  trap - EXIT
  trap '' HUP INT TERM
  restore_ro_all
  if [ -n "$RO_RESTORE_FAIL" ]; then
    printf 'CRITICAL: failed to restore read-only on:%s (vendor rebuilds -ro at next boot)\n' "$RO_RESTORE_FAIL" >&2
  fi
  cleanup_work
  return $u_rc
}

lock_is_active() {
  [ -d "$LOCKD" ] || return 1
  u_lpid=$(cat "$LOCKD/pid" 2>/dev/null)
  if [ -n "$u_lpid" ] && [ "$u_lpid" != "starting" ] && kill -0 "$u_lpid" 2>/dev/null; then
    return 0
  fi
  if [ -f "$LOCKD/ts" ]; then
    u_now=$(date +%s 2>/dev/null)
    u_lts=$(cat "$LOCKD/ts" 2>/dev/null)
    case "$u_lts" in
      ''|*[!0-9]*) ;;
      *) [ $((u_now - u_lts)) -lt 30 ] && return 0 ;;
    esac
  fi
  return 1
}

acquire_lock() {
  mkdir -p "$UN" 2>/dev/null || return 1
  if lock_is_active; then return 1; fi
  rm -rf "$LOCKD" 2>/dev/null
  mkdir "$LOCKD" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$LOCKD/pid" 2>/dev/null
  date +%s > "$LOCKD/ts" 2>/dev/null
  return 0
}

fail_abort() {
  write_status failed "$1" "$2"
  printf 'error=%s:%s\n' "$1" "$2"
  exit 2
}

sha_file() {
  sha256sum "$1" 2>/dev/null | cut -d' ' -f1
}

file_size() {
  stat -c %s "$1" 2>/dev/null
}

# Read-only state tracking for temporary write-unlock. Fixed names only, never
# eval. A flag is 1 iff we lifted a partition that was originally read-only and
# must set it read-only again before the worker exits.
RO_FIX_lk_a=0
RO_FIX_lk_b=0
RO_FIX_preloader_raw_a=0
RO_FIX_preloader_raw_b=0
RO_RESTORE_FAIL=""
WO_FAIL_ERR=""

rofix_get() {
  case "$1" in
    lk_a) printf '%s\n' "$RO_FIX_lk_a" ;;
    lk_b) printf '%s\n' "$RO_FIX_lk_b" ;;
    preloader_raw_a) printf '%s\n' "$RO_FIX_preloader_raw_a" ;;
    preloader_raw_b) printf '%s\n' "$RO_FIX_preloader_raw_b" ;;
    *) printf '0\n' ;;
  esac
}

rofix_set() {
  case "$1" in
    lk_a) RO_FIX_lk_a=$2 ;;
    lk_b) RO_FIX_lk_b=$2 ;;
    preloader_raw_a) RO_FIX_preloader_raw_a=$2 ;;
    preloader_raw_b) RO_FIX_preloader_raw_b=$2 ;;
  esac
}

part_dump_to() {
  pd_name=${1##*/}
  pd_out=$2
  dd if="$B/$pd_name" of="$pd_out" bs=1M 2>/dev/null
}

part_sha() {
  mkdir -p "$W/probe" 2>/dev/null || true
  part_dump_to "$1" "$W/probe/sha.tmp" || { rm -f "$W/probe/sha.tmp"; return 1; }
  u_s=$(sha256sum "$W/probe/sha.tmp" 2>/dev/null | cut -d' ' -f1)
  rm -f "$W/probe/sha.tmp"
  [ -n "$u_s" ] || return 1
  printf '%s\n' "$u_s"
}

brief_err() {
  tr '\r\n' '  ' < "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' | cut -c1-160
}

# Read-only validation of misc first 64 KiB: BCB empty, suffix matches active
# slot, BCAB metadata version/slots, CRC32, active slot booted OK and its
# priority strictly above the other slot (no pending OTA / slot switch).
# Uses single-line od reads only (no od -v dependency, no duplicate-line "*").
check_misc() {
  MISC_ERR=""
  mf=$1; act=$2
  msz=$(stat -c %s "$mf" 2>/dev/null)
  [ "$msz" = "65536" ] || { MISC_ERR="misc 前 64K 读取长度异常（$msz）"; return 1; }
  m_i=0
  while [ "$m_i" -lt 32 ]; do
    m_hex=$(od -An -tx1 -j "$m_i" -N 4 "$mf" 2>/dev/null | tr -d ' \r\n')
    [ "$m_hex" = "00000000" ] || { MISC_ERR="misc BCB 命令非空，存在待执行的 recovery/升级命令，请先正常开机等待清空"; return 1; }
    m_i=$((m_i + 4))
  done
  if [ "$act" = "_a" ]; then m_swhex=5f610000; else m_swhex=5f620000; fi
  m_hex=$(od -An -tx1 -j 2048 -N 4 "$mf" 2>/dev/null | tr -d ' \r\n')
  [ "$m_hex" = "$m_swhex" ] || { MISC_ERR="misc slot_suffix 与当前活动槽 $act 不一致，疑似存在未完成切槽，请先正常重启一次"; return 1; }
  m_hex=$(od -An -tx1 -j 2052 -N 4 "$mf" 2>/dev/null | tr -d ' \r\n')
  [ "$m_hex" = "42434142" ] || { MISC_ERR="misc 中找不到 BCAB 槽位元数据魔数"; return 1; }
  m_hex=$(od -An -tx1 -j 2056 -N 2 "$mf" 2>/dev/null | tr -d ' \r\n')
  [ "$m_hex" = "0102" ] || { MISC_ERR="misc 槽位元数据版本/槽数不支持（$m_hex）"; return 1; }
  m_a=$(od -An -tu1 -j 2060 -N 1 "$mf" 2>/dev/null | tr -d ' \r\n')
  m_b=$(od -An -tu1 -j 2062 -N 1 "$mf" 2>/dev/null | tr -d ' \r\n')
  case "$m_a:$m_b" in
    *[!0-9:]*|:*|*:) MISC_ERR="misc 槽位元数据读取异常"; return 1 ;;
  esac
  # CRC32 (IEEE, poly 0xEDB88320) over bytes 2048..2075. mksh arithmetic is
  # 32-bit signed: 0xFFFFFFFF wraps to -1 and >> is an arithmetic shift, so a
  # plain 32-bit CRC loop computes garbage as soon as the CRC's MSB is set.
  # Run the CRC as two 16-bit halves (0..65535) so nothing ever goes negative.
  set -- $(od -An -tu1 -j 2076 -N 4 "$mf" 2>/dev/null | tr '\r\n' '  ')
  [ $# -eq 4 ] || { MISC_ERR="misc 槽位元数据 CRC 读取异常"; return 1; }
  for m_byte in "$@"; do
    case "$m_byte" in ''|*[!0-9]*) MISC_ERR="misc 槽位元数据 CRC 读取异常"; return 1 ;; esac
  done
  m_stored_lo=$(( $1 + $2 * 256 ))
  m_stored_hi=$(( $3 + $4 * 256 ))
  set -- $(od -An -tu1 -j 2048 -N 28 "$mf" 2>/dev/null | tr '\r\n' '  ')
  [ $# -eq 28 ] || { MISC_ERR="misc 槽位元数据读取异常"; return 1; }
  m_crp_lo=65535
  m_crp_hi=65535
  for m_byte in "$@"; do
    case "$m_byte" in ''|*[!0-9]*) MISC_ERR="misc 槽位元数据读取异常"; return 1 ;; esac
    m_crp_lo=$(( (m_crp_lo ^ m_byte) & 65535 ))
    m_bit=0
    while [ "$m_bit" -lt 8 ]; do
      m_lsb=$(( m_crp_lo & 1 ))
      m_crp_lo=$(( (m_crp_lo >> 1) | ((m_crp_hi & 1) * 32768) ))
      m_crp_hi=$(( m_crp_hi >> 1 ))
      if [ "$m_lsb" -ne 0 ]; then
        m_crp_lo=$(( m_crp_lo ^ 33568 ))  # poly low  half: 0x8320
        m_crp_hi=$(( m_crp_hi ^ 60856 ))  # poly high half: 0xEDB8
      fi
      m_bit=$((m_bit + 1))
    done
  done
  m_calc_lo=$(( m_crp_lo ^ 65535 ))
  m_calc_hi=$(( m_crp_hi ^ 65535 ))
  if [ "$m_stored_hi" != "$m_calc_hi" ] || [ "$m_stored_lo" != "$m_calc_lo" ]; then
    MISC_ERR=$(printf 'misc 槽位元数据 CRC 不正确（盘上 0x%04x%04x，计算 0x%04x%04x）' \
      "$m_stored_hi" "$m_stored_lo" "$m_calc_hi" "$m_calc_lo")
    return 1
  fi
  if [ "$act" = "_a" ]; then m_cur=$m_a; m_oth=$m_b; else m_cur=$m_b; m_oth=$m_a; fi
  m_cur_prio=$(( m_cur & 15 ))
  m_cur_tries=$(( (m_cur >> 4) & 7 ))
  m_cur_ok=$(( (m_cur >> 7) & 1 ))
  m_oth_prio=$(( m_oth & 15 ))
  if [ "$m_cur_prio" -eq 0 ] || [ "$m_cur_tries" -eq 0 ] || [ "$m_cur_ok" -ne 1 ]; then
    MISC_ERR="misc 活动槽 $act 不是已成功启动状态（prio=$m_cur_prio tries=$m_cur_tries ok=$m_cur_ok）"
    return 1
  fi
  if [ "$m_oth_prio" -ge "$m_cur_prio" ]; then
    MISC_ERR="misc 对槽优先级不低于活动槽（活动 $m_cur_prio / 对槽 $m_oth_prio），疑似存在待生效 OTA 切槽"
    return 1
  fi
  return 0
}

sysfs_ro() {
  u_sp=$1
  u_real=$(readlink -f "$B/$u_sp" 2>/dev/null)
  u_base=${u_real##*/}
  for u_path in "/sys/class/block/$u_base/ro" "/sys/block/$u_base/ro"; do
    if [ -r "$u_path" ]; then
      cat "$u_path" 2>/dev/null | tr -d '\r\n'
      return 0
    fi
  done
  printf ''
}

# Restore read-only on every partition whose ro state this worker lifted.
# Idempotent and non-fatal internally: safe to call from rollback and on_exit.
restore_ro_all() {
  for rr_p in lk_a lk_b preloader_raw_a preloader_raw_b; do
    [ "$(rofix_get "$rr_p")" = "1" ] || continue
    rr_dev=$B/$rr_p
    [ -e "$rr_dev" ] || continue
    rr_real=$(readlink -f "$rr_dev" 2>/dev/null)
    case "$rr_real" in *loop*) continue ;; esac
    blockdev --setro "$rr_dev" >/dev/null 2>&1 || true
    rr_ro=$(blockdev --getro "$rr_dev" 2>/dev/null)
    rr_sro=$(sysfs_ro "$rr_p")
    if [ "$rr_ro" = "1" ] && { [ -z "$rr_sro" ] || [ "$rr_sro" = "1" ]; }; then
      rofix_set "$rr_p" 0
    else
      case " $RO_RESTORE_FAIL " in
        *" $rr_p "*) ;;
        *) RO_RESTORE_FAIL="$RO_RESTORE_FAIL $rr_p"; RO_RESTORE_FAIL=${RO_RESTORE_FAIL# } ;;
      esac
    fi
  done
}

# Temporarily make a target partition writable, recording that we lifted its
# original read-only state so restore_ro_all will set it back. Never falls back
# to raw LUN access: failure here aborts with zero partition data written.
ensure_writable() {
  ew_p=$1
  ew_act=$2
  ew_dev=$B/$ew_p
  [ -e "$ew_dev" ] || fail_abort prepare_rw "缺少分区节点：$ew_p"
  ew_real=$(readlink -f "$ew_dev" 2>/dev/null)
  case "$ew_real" in *loop*) fail_abort prepare_rw "分区 $ew_p 指向 loop（$ew_real），拒绝写入" ;; esac
  if [ -e "$B/.$ew_p.hsu-real" ] || [ -L "$B/.$ew_p.hsu-real" ]; then
    fail_abort prepare_rw "分区 $ew_p 存在 HSU 虚拟化现场，拒绝写入"
  fi

  # Record original ro BEFORE any setrw attempt so exit always restores it.
  ew_ro0=$(blockdev --getro "$ew_dev" 2>/dev/null)
  ew_sro0=$(sysfs_ro "$ew_p")
  if [ "$ew_ro0" = "0" ] && { [ -z "$ew_sro0" ] || [ "$ew_sro0" = "0" ]; }; then
    return 0
  fi

  blockdev --setrw "$ew_dev" >/dev/null 2>&1 || true
  ew_ro=$(blockdev --getro "$ew_dev" 2>/dev/null)
  ew_sro=$(sysfs_ro "$ew_p")
  if [ "$ew_ro" = "0" ] && { [ -z "$ew_sro" ] || [ "$ew_sro" = "0" ]; }; then
    rofix_set "$ew_p" 1
    return 0
  fi

  case "$ew_p" in
    preloader_raw_a|preloader_raw_b) ;;
    *) fail_abort prepare_rw "分区 $ew_p 仍为只读（ro=$ew_ro sysro=$ew_sro），拒绝解除" ;;
  esac
  case "$ew_real" in
    /dev/block/dm-*) ew_base=${ew_real##*/} ;;
    *) fail_abort prepare_rw "只读 preloader $ew_p 不是 dm 映射（$ew_real），拒绝绕过 dm 直写" ;;
  esac

  ew_dm=$(cat "/sys/block/$ew_base/dm/name" 2>/dev/null | tr -d '\r\n')
  case "$ew_dm" in
    ''|*[!a-zA-Z0-9_-]*) fail_abort prepare_rw "读取或校验 dm 名失败（$ew_base: $ew_dm）" ;;
  esac
  ew_tbl=$(dmctl table "$ew_dm" 2>/dev/null | tr -d '\r')
  [ -n "$ew_tbl" ] || fail_abort prepare_rw "读取 dm 表失败（$ew_dm）"

  ew_cnt=0
  ew_type=""; ew_start=""; ew_len=""; ew_tdev=""; ew_toff=""
  while IFS= read -r ew_line; do
    case "$ew_line" in
      [0-9]*-[0-9]*:*)
        ew_left=${ew_line%%:*}
        ew_rest=${ew_line#*:}
        ew_rest=${ew_rest# }
        ew_st=${ew_left%-*}
        ew_en=${ew_left#*-}
        case "$ew_st:$ew_en" in
          *[!0-9:]*|:*|*:) fail_abort prepare_rw "dm 表区间异常（$ew_left）" ;;
        esac
        ew_l=$((ew_en - ew_st))
        ew_typ=${ew_rest%%,*}
        case "$ew_rest" in
          *,*) ew_data=${ew_rest#*,}; ew_data=${ew_data# } ;;
          *) ew_data="" ;;
        esac
        # shellcheck disable=SC2086
        set -- $ew_data
        ew_dtok=${1:-}
        ew_otok=${2:-}
        ew_extra=${3:-}
        ew_cnt=$((ew_cnt + 1))
        ew_type=$ew_typ
        ew_start=$ew_st
        ew_len=$ew_l
        ew_tdev=$ew_dtok
        ew_toff=$ew_otok
        [ "$ew_cnt" -eq 1 ] || fail_abort prepare_rw "dm 表存在多个 target（$ew_dm），拒绝重建"
        [ -z "$ew_extra" ] || fail_abort prepare_rw "dm 表字段异常（$ew_dm）"
        ;;
      "" ) ;;
      *) fail_abort prepare_rw "dm 表存在无法识别的行（$ew_dm）" ;;
    esac
  done <<TBL
$ew_tbl
TBL

  [ "$ew_cnt" -eq 1 ] || fail_abort prepare_rw "dm 表为空（$ew_dm）"
  [ "$ew_type" = "linear" ] || fail_abort prepare_rw "dm 表不是 linear（$ew_dm:$ew_type）"
  [ "$ew_start" = "0" ] || fail_abort prepare_rw "dm 表起始异常（$ew_dm:$ew_start）"
  [ "$ew_len" = "$DM_LEN" ] || fail_abort prepare_rw "dm 表长度异常（$ew_dm:$ew_len != $DM_LEN）"
  [ "$ew_toff" = "$DM_OFFSET" ] || fail_abort prepare_rw "dm 表偏移异常（$ew_dm:$ew_toff != $DM_OFFSET）"
  case "$ew_tdev" in
    *[!0-9:]*|:*|*:) fail_abort prepare_rw "dm 表设备号异常（$ew_dm:$ew_tdev）" ;;
  esac

  # Underlying target of preloader dm-linear must be a physical non-loop block
  # device (checked via /sys/dev/block/<major:minor> when sysfs is available).
  if [ -e "/sys/dev/block/$ew_tdev" ]; then
    ew_under=$(readlink -f "/sys/dev/block/$ew_tdev" 2>/dev/null)
    ew_ubase=${ew_under##*/}
    case "$ew_ubase" in
      ''|dm-*|loop*|*/*) fail_abort prepare_rw "dm 底层设备异常（$ew_tdev -> $ew_ubase）" ;;
    esac
  fi

  # Mark before replace so even a partial table change is restored on exit.
  rofix_set "$ew_p" 1
  mkdir -p "$W/probe" 2>/dev/null || true
  ew_errf="$W/probe/dmctl.err"
  ew_rc=0
  dmctl replace "$ew_dm" "$ew_type" "$ew_start" "$ew_len" "$ew_tdev" "$ew_toff" >/dev/null 2>"$ew_errf" || ew_rc=$?
  if [ "$ew_rc" -ne 0 ]; then
    ew_why=$(brief_err "$ew_errf")
    [ -n "$ew_why" ] || ew_why="dmctl 退出码 $ew_rc"
    fail_abort prepare_rw "dmctl replace 重建 $ew_dm 失败（$ew_why），已中止（零分区写入，不启用裸 LUN 后备）"
  fi
  ew_ro=$(blockdev --getro "$ew_dev" 2>/dev/null)
  ew_sro=$(sysfs_ro "$ew_p")
  if [ "$ew_ro" = "0" ] && { [ -z "$ew_sro" ] || [ "$ew_sro" = "0" ]; }; then
    return 0
  fi
  fail_abort prepare_rw "dmctl 重建后 $ew_p 仍只读（ro=$ew_ro sysro=$ew_sro），已中止（零分区写入，不启用裸 LUN 后备）"
}

backup_path() {
  u_bp=$1
  u_bcur=$2
  u_short=$(printf '%s' "$u_bcur" | cut -c1-12)
  printf '%s/backup/%s.%s.img\n' "$W" "$u_bp" "$u_short"
}

prepare_backup() {
  bk_p=$1
  bk_cur=$2
  bk_file=$3
  if [ ! -f "$bk_file" ]; then
    part_dump_to "$bk_p" "$bk_file" || fail_abort backup "备份 $bk_p 失败"
    chmod 644 "$bk_file" 2>/dev/null || true
    bk_sha=$(sha_file "$bk_file")
    [ "$bk_sha" = "$bk_cur" ] || fail_abort backup "备份 $bk_p 校验不一致"
    printf '%s\n' "$bk_sha" > "$bk_file.sha256" 2>/dev/null || true
    chmod 644 "$bk_file.sha256" 2>/dev/null || true
  else
    bk_sha=$(sha_file "$bk_file")
    [ "$bk_sha" = "$bk_cur" ] || fail_abort backup "已有备份 $bk_file 与当前分区不一致，拒绝覆盖或用它回滚"
  fi
  return 0
}

write_one() {
  wo_p=$1
  wo_img=$2
  wo_sha=$3
  wo_size=$4
  wo_dev=$B/$wo_p
  wo_errf="$W/probe/write.err"
  WO_FAIL_ERR=""
  mkdir -p "$W/probe" 2>/dev/null || true
  # Safety net: never write a node that currently reports read-only, nor a loop.
  wo_real=$(readlink -f "$wo_dev" 2>/dev/null)
  case "$wo_real" in *loop*) WO_FAIL_ERR="目标 $wo_p 指向 loop（$wo_real）"; return 1 ;; esac
  wo_gro=$(blockdev --getro "$wo_dev" 2>/dev/null)
  wo_gsro=$(sysfs_ro "$wo_p")
  if [ "$wo_gro" != "0" ] || { [ -n "$wo_gsro" ] && [ "$wo_gsro" != "0" ]; }; then
    WO_FAIL_ERR="目标 $wo_p 仍处于只读（ro=$wo_gro sysro=$wo_gsro），拒绝写入"
    return 1
  fi
  dd if="$wo_img" of="$wo_dev" bs=1M conv=fsync 2>"$wo_errf" || { WO_FAIL_ERR=$(brief_err "$wo_errf"); return 1; }
  sync
  blockdev --flushbufs "$wo_dev" >/dev/null 2>&1 || true
  wo_rb="$W/probe/rb.img"
  dd if="$wo_dev" of="$wo_rb" bs=1M 2>/dev/null || { rm -f "$wo_rb"; WO_FAIL_ERR="写后读回失败"; return 1; }
  wo_rsize=$(file_size "$wo_rb")
  wo_rsha=$(sha_file "$wo_rb")
  rm -f "$wo_rb"
  [ "$wo_rsize" = "$wo_size" ] || { WO_FAIL_ERR="读回长度 $wo_rsize != $wo_size"; return 1; }
  [ "$wo_rsha" = "$wo_sha" ] || { WO_FAIL_ERR="读回 sha256 不符"; return 1; }
  return 0
}

# Extract the underlying major:minor from a verified single linear dm table
# with start=0, len=DM_LEN, offset=DM_OFFSET. Prints nothing and fails otherwise.
dm_table_tdev() {
  dt_dm=$1
  case "$dt_dm" in ''|*[!a-zA-Z0-9_-]*) return 1 ;; esac
  dt_tbl=$(dmctl table "$dt_dm" 2>/dev/null | tr -d '\r')
  dt_cnt=0
  dt_td=""
  while IFS= read -r dt_line; do
    case "$dt_line" in
      [0-9]*-[0-9]*:*)
        dt_left=${dt_line%%:*}
        dt_rest=${dt_line#*:}
        dt_rest=${dt_rest# }
        dt_st=${dt_left%-*}
        dt_en=${dt_left#*-}
        [ "$dt_st" = "0" ] || return 1
        case "$dt_st:$dt_en" in *[!0-9:]*|:*|*:) return 1 ;; esac
        dt_l=$((dt_en - dt_st))
        dt_typ=${dt_rest%%,*}
        [ "$dt_typ" = "linear" ] || return 1
        case "$dt_rest" in *,*) dt_args=${dt_rest#*,}; dt_args=${dt_args# } ;; *) return 1 ;; esac
        # shellcheck disable=SC2086
        set -- $dt_args
        [ $# -eq 2 ] || return 1
        dt_td=$1
        [ "$2" = "$DM_OFFSET" ] || return 1
        [ "$dt_l" = "$DM_LEN" ] || return 1
        dt_cnt=$((dt_cnt + 1))
        ;;
      "") ;;
      *) return 1 ;;
    esac
  done <<TBL
$dt_tbl
TBL
  [ "$dt_cnt" = "1" ] || return 1
  case "$dt_td" in ''|*[!0-9:]*|:*|*:) return 1 ;; esac
  printf '%s\n' "$dt_td"
}

restore_one() {
  ro_p=$1
  ro_bk=$2
  [ -n "$ro_bk" ] && [ -f "$ro_bk" ] || return 1
  ro_sha=$(sha_file "$ro_bk")
  [ -n "$ro_sha" ] || return 1
  ro_dev=$B/$ro_p
  # Rollback may run after a partition was set read-only again: temporarily
  # re-open rw, restore backup, and keep RO_FIX flag set so on_exit re-locks it.
  ro_gro=$(blockdev --getro "$ro_dev" 2>/dev/null)
  if [ "$ro_gro" != "0" ]; then
    blockdev --setrw "$ro_dev" >/dev/null 2>&1 || true
    ro_gro=$(blockdev --getro "$ro_dev" 2>/dev/null)
    [ "$ro_gro" = "0" ] || {
      ro_real=$(readlink -f "$ro_dev" 2>/dev/null)
      ro_base=${ro_real##*/}
      ro_dm=$(cat "/sys/block/$ro_base/dm/name" 2>/dev/null | tr -d '\r\n')
      ro_td=$(dm_table_tdev "$ro_dm" 2>/dev/null || true)
      if [ -n "$ro_dm" ] && [ -n "$ro_td" ]; then
        rofix_set "$ro_p" 1
        dmctl replace "$ro_dm" linear 0 "$DM_LEN" "$ro_td" "$DM_OFFSET" >/dev/null 2>&1 || true
      fi
    }
    ro_gro=$(blockdev --getro "$ro_dev" 2>/dev/null)
    [ "$ro_gro" = "0" ] || return 1
    rofix_set "$ro_p" 1
  fi
  dd if="$ro_bk" of="$ro_dev" bs=1M conv=fsync 2>/dev/null || return 1
  sync
  blockdev --flushbufs "$ro_dev" >/dev/null 2>&1 || true
  ro_got=$(part_sha "$ro_dev" 2>/dev/null)
  [ "$ro_got" = "$ro_sha" ] || return 1
  return 0
}

CH_ACTIVE_PRE=0
CH_ACTIVE_LK=0
CH_INACTIVE_PRE=0
CH_INACTIVE_LK=0
BK_ACTIVE_PRE=""
BK_ACTIVE_LK=""
BK_INACTIVE_PRE=""
BK_INACTIVE_LK=""
ROLLBACK_OK=1
ACTIVE=""
INACTIVE=""

rollback_all() {
  if [ "$CH_ACTIVE_PRE" = "1" ]; then
    restore_one "preloader_raw$ACTIVE" "$BK_ACTIVE_PRE" || ROLLBACK_OK=0
  fi
  if [ "$CH_ACTIVE_LK" = "1" ]; then
    restore_one "lk$ACTIVE" "$BK_ACTIVE_LK" || ROLLBACK_OK=0
  fi
  if [ "$CH_INACTIVE_PRE" = "1" ]; then
    restore_one "preloader_raw$INACTIVE" "$BK_INACTIVE_PRE" || ROLLBACK_OK=0
  fi
  if [ "$CH_INACTIVE_LK" = "1" ]; then
    restore_one "lk$INACTIVE" "$BK_INACTIVE_LK" || ROLLBACK_OK=0
  fi
}

fail_and_rollback() {
  fr_err=$1
  trap '' HUP INT TERM
  printf 'error=%s\n' "$fr_err"
  write_status running rollback "写入失败（$fr_err），正在从备份回滚…"
  ROLLBACK_OK=1
  rollback_all
  restore_ro_all
  if [ "$ROLLBACK_OK" = "1" ] && [ -z "$RO_RESTORE_FAIL" ]; then
    write_status failed "$fr_err" "写入失败（$fr_err），已自动回滚到原分区并恢复只读保护，设备未重启"
  elif [ "$ROLLBACK_OK" = "1" ]; then
    write_status failed "$fr_err" "写入失败（$fr_err），已回滚到原分区，但只读恢复未完成（$RO_RESTORE_FAIL）；请勿重启，厂商下次开机会重建 -ro"
  else
    write_status failed "$fr_err" "写入失败（$fr_err），自动回滚未完全成功！请保持供电、不要重启并立即检查"
  fi
  exit 2
}

cmd_run() {
  trap on_exit EXIT
  trap 'fail_and_rollback "interrupted-by-signal"' HUP INT TERM
  mkdir -p "$UN" 2>/dev/null
  if [ "${UNLOCK_LOCK_HELD:-0}" = "1" ]; then
    printf '%s\n' "$$" > "$LOCKD/pid" 2>/dev/null
    date +%s > "$LOCKD/ts" 2>/dev/null
  else
    acquire_lock || { printf 'busy\n'; exit 3; }
  fi
  ROLLBACK_OK=1

  write_status running preflight "检查设备身份、电量与 misc 现场…"
  if [ "$(id -u 2>/dev/null)" != "0" ]; then
    fail_abort preflight "未以 root 运行，请确认临时 root 已授权"
  fi
  ACTIVE=$(getprop ro.boot.slot_suffix)
  case "$ACTIVE" in
    _a|_b) ;;
    *) fail_abort preflight "无法识别活动槽（ro.boot.slot_suffix=$ACTIVE）" ;;
  esac
  if [ "$ACTIVE" = "_a" ]; then INACTIVE=_b; else INACTIVE=_a; fi

  umodel=$(getprop ro.product.model)
  udevice=$(getprop ro.product.device)
  uplatform=$(getprop ro.board.platform)
  [ "$umodel" = "$EXPECT_MODEL" ] || fail_abort preflight "机型不符（$umodel，仅支持 $EXPECT_MODEL）"
  [ "$udevice" = "$EXPECT_DEVICE" ] || fail_abort preflight "设备标识不符（$udevice，仅支持 $EXPECT_DEVICE）"
  [ "$uplatform" = "$EXPECT_PLATFORM" ] || fail_abort preflight "平台不符（$uplatform，仅支持 $EXPECT_PLATFORM）"
  # Version-agnostic on LDY-AN00: factory-to-current builds all work with the
  # bundled unlocked preloader/lk; model/device/platform, misc state, partition
  # geometry and image sha256 are the real gates below.
  [ "$(getprop sys.boot_completed)" = "1" ] || fail_abort preflight "系统尚未完成开机启动"

  ulevel=$(dumpsys battery 2>/dev/null | awk -F': ' '/^[[:space:]]*level:/{gsub(/[^0-9]/,"",$2); print $2; exit}')
  case "$ulevel" in
    ''|*[!0-9]*) fail_abort preflight "无法读取电池电量" ;;
  esac
  [ "$ulevel" -ge "$MIN_BATTERY" ] || fail_abort preflight "电量 ${ulevel}% 低于 ${MIN_BATTERY}%，请先充电"

  mkdir -p "$W" "$W/stage" "$W/backup" "$W/probe" 2>/dev/null || fail_abort preflight "创建临时目录 $W 失败"
  chmod 755 "$W" "$W/stage" "$W/backup" "$W/probe" 2>/dev/null || true
  ufree=$(df -k "$W" 2>/dev/null | awk 'NR==2 {print $4}')
  case "$ufree" in
    ''|*[!0-9]*) fail_abort preflight "无法读取临时目录可用空间" ;;
  esac
  [ "$ufree" -ge "$MIN_FREE_KB" ] || fail_abort preflight "临时目录可用空间不足（${ufree}KB < ${MIN_FREE_KB}KB）"

  dd if="$B/misc" of="$W/probe/misc.first64k" bs=64K count=1 2>/dev/null || fail_abort preflight "读取 misc 失败"
  check_misc "$W/probe/misc.first64k" "$ACTIVE" || fail_abort preflight "${MISC_ERR:-misc 校验失败}"
  rm -f "$W/probe/misc.first64k"

  # Geometry and virtualization guard for all four target partitions.
  umissing=""
  for up in lk_a lk_b preloader_raw_a preloader_raw_b; do
    [ -e "$B/$up" ] || { umissing=$up; break; }
  done
  [ -z "$umissing" ] || fail_abort preflight "缺少分区节点：$umissing"

  uvirt=0
  for up in lk_a lk_b preloader_raw_a preloader_raw_b; do
    ureal=$(readlink -f "$B/$up" 2>/dev/null)
    case "$ureal" in */loop*) uvirt=1 ;; esac
    if [ -e "$B/.$up.hsu-real" ] || [ -L "$B/.$up.hsu-real" ]; then uvirt=1; fi
  done

  if [ "$uvirt" = "1" ]; then
    # Guarded by ota_native_fix (loop virtualized by-name). Read the physical
    # backing nodes; if both slots already carry the unlocked images, do nothing.
    uok=1
    for up in lk_a lk_b preloader_raw_a preloader_raw_b; do
      if [ -e "$B/.$up.hsu-real" ] || [ -L "$B/.$up.hsu-real" ]; then uphys=$B/.$up.hsu-real; else uphys=$B/$up; fi
      case "$up" in lk_*) uwant=$LK_SHA ;; *) uwant=$PL_SHA ;; esac
      ugot=$(part_sha "$uphys" 2>/dev/null) || { uok=0; break; }
      [ "$ugot" = "$uwant" ] || { uok=0; break; }
    done
    if [ "$uok" = "1" ]; then
      write_status already already "两槽 lk/preloader 已是解锁版（当前 by-name 被 OTA 静态源哈希保护虚拟化，物理分区无需写入）"
      exit 0
    fi
    fail_abort virtualized "检测到 by-name 指向 loop 虚拟分区（OTA 静态源哈希保护已布防），无法写入真实分区；请先在主页关闭『OTA 静态源哈希保护』开关，等待恢复真实分区链接后重试（已解锁设备无需重复执行）"
  fi

  for up in lk_a lk_b; do
    [ "$(blockdev --getsize64 "$B/$up" 2>/dev/null)" = "$LK_SIZE" ] || fail_abort preflight "分区 $up 容量不符（期望 $LK_SIZE）"
  done
  for up in preloader_raw_a preloader_raw_b; do
    [ "$(blockdev --getsize64 "$B/$up" 2>/dev/null)" = "$PL_SIZE" ] || fail_abort preflight "分区 $up 容量不符（期望 $PL_SIZE）"
  done

  write_status running stage "校验模块内置解锁镜像…"
  [ -f "$LK_GZ" ] || fail_abort stage "缺少模块内置解锁 lk 镜像（$LK_GZ）"
  [ -f "$PL_GZ" ] || fail_abort stage "缺少模块内置解锁 preloader 镜像（$PL_GZ）"
  rm -f "$W/stage/lk.img" "$W/stage/preloader.img"
  gzip -dc "$LK_GZ" > "$W/stage/lk.img" 2>/dev/null || fail_abort stage "解压解锁 lk 失败"
  gzip -dc "$PL_GZ" > "$W/stage/preloader.img" 2>/dev/null || fail_abort stage "解压解锁 preloader 失败"
  [ "$(file_size "$W/stage/lk.img")" = "$LK_SIZE" ] || fail_abort stage "解锁 lk 大小校验失败"
  [ "$(file_size "$W/stage/preloader.img")" = "$PL_SIZE" ] || fail_abort stage "解锁 preloader 大小校验失败"
  [ "$(sha_file "$W/stage/lk.img")" = "$LK_SHA" ] || fail_abort stage "解锁 lk sha256 校验失败"
  [ "$(sha_file "$W/stage/preloader.img")" = "$PL_SHA" ] || fail_abort stage "解锁 preloader sha256 校验失败"

  write_status running preflight "读取当前分区哈希并生成写入计划…"
  cur_act_lk=$(part_sha "$B/lk$ACTIVE") || fail_abort preflight "读取 lk$ACTIVE 失败"
  cur_act_pl=$(part_sha "$B/preloader_raw$ACTIVE") || fail_abort preflight "读取 preloader_raw$ACTIVE 失败"
  cur_ina_lk=$(part_sha "$B/lk$INACTIVE") || fail_abort preflight "读取 lk$INACTIVE 失败"
  cur_ina_pl=$(part_sha "$B/preloader_raw$INACTIVE") || fail_abort preflight "读取 preloader_raw$INACTIVE 失败"

  need_act_lk=1; need_act_pl=1; need_ina_lk=1; need_ina_pl=1
  [ "$cur_act_lk" = "$LK_SHA" ] && need_act_lk=0
  [ "$cur_act_pl" = "$PL_SHA" ] && need_act_pl=0
  [ "$cur_ina_lk" = "$LK_SHA" ] && need_ina_lk=0
  [ "$cur_ina_pl" = "$PL_SHA" ] && need_ina_pl=0

  if [ "$need_act_lk" = "0" ] && [ "$need_act_pl" = "0" ] && [ "$need_ina_lk" = "0" ] && [ "$need_ina_pl" = "0" ]; then
    write_status already already "两槽 lk/preloader 已是解锁版，无需写入"
    exit 0
  fi

  write_status running backup "备份待修改分区…"
  if [ "$need_ina_lk" = "1" ]; then
    BK_INACTIVE_LK=$(backup_path "lk$INACTIVE" "$cur_ina_lk")
    prepare_backup "lk$INACTIVE" "$cur_ina_lk" "$BK_INACTIVE_LK"
  fi
  if [ "$need_ina_pl" = "1" ]; then
    BK_INACTIVE_PRE=$(backup_path "preloader_raw$INACTIVE" "$cur_ina_pl")
    prepare_backup "preloader_raw$INACTIVE" "$cur_ina_pl" "$BK_INACTIVE_PRE"
  fi
  if [ "$need_act_lk" = "1" ]; then
    BK_ACTIVE_LK=$(backup_path "lk$ACTIVE" "$cur_act_lk")
    prepare_backup "lk$ACTIVE" "$cur_act_lk" "$BK_ACTIVE_LK"
  fi
  if [ "$need_act_pl" = "1" ]; then
    BK_ACTIVE_PRE=$(backup_path "preloader_raw$ACTIVE" "$cur_act_pl")
    prepare_backup "preloader_raw$ACTIVE" "$cur_act_pl" "$BK_ACTIVE_PRE"
  fi

  write_status running prepare_rw "解除目标分区写保护…"
  [ "$need_ina_lk" = "1" ] && ensure_writable "lk$INACTIVE" "$ACTIVE"
  [ "$need_ina_pl" = "1" ] && ensure_writable "preloader_raw$INACTIVE" "$ACTIVE"
  [ "$need_act_lk" = "1" ] && ensure_writable "lk$ACTIVE" "$ACTIVE"
  [ "$need_act_pl" = "1" ] && ensure_writable "preloader_raw$ACTIVE" "$ACTIVE"

  # Inactive slot first: active slot stays bootable if anything fails.
  if [ "$need_ina_lk" = "1" ]; then
    CH_INACTIVE_LK=1
    write_status running write_inactive_lk "正在写入对槽 lk$INACTIVE…"
    write_one "lk$INACTIVE" "$W/stage/lk.img" "$LK_SHA" "$LK_SIZE" || fail_and_rollback "write_lk$INACTIVE: ${WO_FAIL_ERR:-dd 失败}"
  fi
  if [ "$need_ina_pl" = "1" ]; then
    CH_INACTIVE_PRE=1
    write_status running write_inactive_preloader "正在写入对槽 preloader_raw$INACTIVE…"
    write_one "preloader_raw$INACTIVE" "$W/stage/preloader.img" "$PL_SHA" "$PL_SIZE" || fail_and_rollback "write_preloader_raw$INACTIVE: ${WO_FAIL_ERR:-dd 失败}"
  fi
  # Active slot: lk first, preloader last (smallest, most critical write last).
  if [ "$need_act_lk" = "1" ]; then
    CH_ACTIVE_LK=1
    write_status running write_active_lk "正在写入活动槽 lk$ACTIVE…"
    write_one "lk$ACTIVE" "$W/stage/lk.img" "$LK_SHA" "$LK_SIZE" || fail_and_rollback "write_lk$ACTIVE: ${WO_FAIL_ERR:-dd 失败}"
  fi
  if [ "$need_act_pl" = "1" ]; then
    CH_ACTIVE_PRE=1
    write_status running write_active_preloader "正在写入活动槽 preloader_raw$ACTIVE…"
    write_one "preloader_raw$ACTIVE" "$W/stage/preloader.img" "$PL_SHA" "$PL_SIZE" || fail_and_rollback "write_preloader_raw$ACTIVE: ${WO_FAIL_ERR:-dd 失败}"
  fi

  write_status running verify "读回校验四个目标分区…"
  sync
  f_lka=$(part_sha "$B/lk_a") || fail_and_rollback "final_probe_lk_a"
  f_lkb=$(part_sha "$B/lk_b") || fail_and_rollback "final_probe_lk_b"
  f_pla=$(part_sha "$B/preloader_raw_a") || fail_and_rollback "final_probe_preloader_raw_a"
  f_plb=$(part_sha "$B/preloader_raw_b") || fail_and_rollback "final_probe_preloader_raw_b"
  if [ "$f_lka" != "$LK_SHA" ] || [ "$f_lkb" != "$LK_SHA" ] || \
     [ "$f_pla" != "$PL_SHA" ] || [ "$f_plb" != "$PL_SHA" ]; then
    fail_and_rollback "final_hash_mismatch"
  fi

  restore_ro_all
  u_done_msg="两槽 lk/preloader 已写入并读回校验一致，分区只读保护已恢复；请确认电量充足后自行重启，下次开机应出现荣耀解锁黄字（不会自动重启）"
  [ -n "$RO_RESTORE_FAIL" ] && u_done_msg="两槽 lk/preloader 已写入并读回一致，但临时解除的只读标志恢复未完成（$RO_RESTORE_FAIL），下次开机会由厂商重建 -ro，重启前请勿对分区做任何写操作"
  write_status done done "$u_done_msg"
  exit 0
}

cmd_start() {
  mkdir -p "$UN" 2>/dev/null || { printf 'ERR cannot create state dir\n'; exit 2; }
  if lock_is_active; then
    printf 'ERR busy\n'
    exit 3
  fi
  rm -rf "$LOCKD" 2>/dev/null
  mkdir "$LOCKD" 2>/dev/null || { printf 'ERR busy\n'; exit 3; }
  printf 'starting\n' > "$LOCKD/pid" 2>/dev/null
  date +%s > "$LOCKD/ts" 2>/dev/null
  write_status running starting "已启动解锁任务，正在准备…"
  UNLOCK_LOCK_HELD=1
  export UNLOCK_LOCK_HELD
  nohup sh "$SELF" run >/dev/null 2>&1 </dev/null &
  printf 'OK unlock started\n'
}

cmd_boot_reset() {
  mkdir -p "$UN" 2>/dev/null || exit 0
  if pgrep -f "[u]nlock/apply.sh run" >/dev/null 2>&1; then exit 0; fi
  if lock_is_active; then exit 0; fi
  ust=$(sed -n 's/^state=//p' "$STATUS" 2>/dev/null | head -n 1)
  if [ "$ust" = "running" ]; then
    write_status failed interrupted "上次解锁任务被中断（进程已退出或设备重启）；请重新执行并等待完成"
  fi
  rm -f "$W/stage/lk.img" "$W/stage/preloader.img" 2>/dev/null
  rm -rf "$LOCKD" 2>/dev/null
  exit 0
}

case "${1:-}" in
  start) cmd_start ;;
  run) cmd_run ;;
  boot-reset) cmd_boot_reset ;;
  *) printf 'usage: apply.sh {start|run|boot-reset}\n' >&2; exit 2 ;;
esac
