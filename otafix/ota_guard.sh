#!/system/bin/sh
# ota_guard.sh (v2.4.7): native update_engine source/target guard.
#
# Why: HnOUC sets `mscw.hnouc.update_engine.up=true`, which makes init start
# update_engine (/system/etc/init/update_engine.rc). update_engine verifies the
# *source* partition hash (lk/preloader) against the OTA manifest before applying
# a delta. Both slots carry unlocked lk/preloader images, so the stock check
# fails (`Source hash from RAW device mismatched` -> kVabErrorCode 5009).
# Simply skipping that check is unsafe: the delta would be applied against the
# wrong source and could produce a broken image.
#
# This guard keeps update_engine seeing stock sources while physical images stay
# unlocked:
#   - current slot lk<cur> points at a read-only loop over stock-lk.img
#     (the stock lk of the running build, bundled as stock-lk.img.gz and updated
#     after every successful OTA from the newly written stock image);
#   - target slot lk<tgt> and preloader_raw<tgt> point at scratch loop files
#     (stock-lk.next.img / preloader-target.img), so update_engine writes the
#     new stock images into scratch files instead of overwriting unlocked
#     physical partitions.
#
# Power / event model (no background listener): service.sh calls `start` once
# per boot / feature toggle; it is a one-shot script that verifies and installs
# the guarded links, then exits. There is no logcat, FIFO, monitor or polling
# process. HnOUC flips the update_engine property immediately at OTA start, so
# pre-arming at boot is the only race-free moment; the guard simply stays in
# place with no runtime cost. After the install and reboot, the next `start`
# sees a new boot id and reconciles: if the slot switched to the guarded target
# the newly written stock lk becomes the next seed, otherwise scratch files are
# discarded. Same-boot `stop`/uninstall restores the unlocked links; if the
# scratch target lk is a valid new stock image it is kept as a pending seed and
# committed next boot only when the slot actually switched to that target.
#
# Hard invariant: the target slot's physical unlocked lk/preloader must stay
# untouched in the target slot BEFORE the slot switch. Once a slot boots with
# locked lk/preloader the bootloader is relocked and there is no root left to
# repair it, so there is no post-switch unlock remedy anywhere in this script.
# That is guaranteed up front: while armed, by-name links for the target
# lk/preloader point at scratch loops, so update_engine can never write the
# physical target partitions. No partition data is written, the guard is
# hash/geometry/label checked before arming. Reconcile after a reboot only
# updates the stock lk seed for the next build; if the physical images were
# not preserved, preflight fails and the guard stays off.
#
# usage: ota_guard.sh <moddir> {start|stop|preflight|arm|disarm|status}
set -u

MODDIR=${1:-}
if [ -z "$MODDIR" ]; then
  MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)
fi
CMD=${2:-status}
case "$CMD" in
  start|stop|preflight|arm|disarm|status) ;;
  *) echo "usage: $0 <moddir> {start|stop|preflight|arm|disarm|status}" >&2; exit 2 ;;
esac
. "$MODDIR/state.sh" || exit 2
st_init || exit 2

ROOT=${OTA_ROOT:-$ST/ota}
STOCK_GZ=$MODDIR/otafix/stock-lk.img.gz
STOCK=$ROOT/stock-lk.img
NEXT=$ROOT/stock-lk.next.img
PRE_TARGET=$ROOT/preloader-target.img
STATE=$ROOT/state
SEED_SHA=$ROOT/stock-lk.sha256
SEED_NEXT=$ROOT/stock-lk.sha256.next
LOCK=$ROOT/lock
STATUSFILE=$ROOT/status
LOG=$ROOT/log
PENDING=$ROOT/stock-lk.pending.img
PENDING_SHA=$ROOT/stock-lk.pending.sha256
PENDING_TGT=$ROOT/pending-target
STF=$ST/otanative
BYNAME=/dev/block/by-name
STOCK_SHA_INITIAL=e88fdbc496a99680cb6f655e170c4f91de6121f013d8999b5edd5cbb53fe100b
# Factory (locked) lk payload is per firmware build: the unlocked lk is universal on
# both slots, but update_engine verifies the source against the running build's
# factory lk. It is NOT shared across all OS11 (or all OS10) builds: 11.0.0.110
# lk is d1e09f.. raw / 3b8acb.. padded, while 11.0.0.117 lk is e88f.. padded
# (manifest new_hash 58e26b.. matches e88f[:7979008]); both are OS11 yet differ by
# ~201 KB. Select the factory seed by build id; 117/125 share stock-lk.img.gz.
# OS10 10.0.0.127 / 10.0.0.170 factory lk were extracted from the official
# remote full-base payloads (manifest new_hash c377f29d.. / 7d5ea18a..), padded
# to 16 MiB: 02990b97.. / 6ccdeb05...
case "$(getprop ro.build.display.id 2>/dev/null)" in
  *10.0.0.127*)
    STOCK_GZ=$MODDIR/otafix/stock-lk.127.img.gz
    STOCK_SHA_INITIAL=02990b97da813402bc109114781d81e84660a57b19ab94d2fda5948ed5aaf691 ;;
  *10.0.0.160*)
    STOCK_GZ=$MODDIR/otafix/stock-lk.160.img.gz
    STOCK_SHA_INITIAL=cd074f70e7c5d3788539a4d90bc929070db5c90083c3f681f73754da5c47ff33 ;;
  *11.0.0.110*)
    STOCK_GZ=$MODDIR/otafix/stock-lk.110.img.gz
    STOCK_SHA_INITIAL=3b8acb3515c5691c40631400a892569ab5c544f8e97292842cf33da9830e14a1 ;;
  *10.0.0.170*)
    STOCK_GZ=$MODDIR/otafix/stock-lk.170.img.gz
    STOCK_SHA_INITIAL=6ccdeb05ef33b527edb56255e927544716fb4bb7ba96fc193f42f906c77ed705 ;;
esac
ULK_SHA=44221ecc3703982c48a383a3f19b0f6c8744946627d109a6a408ba0be2b833a6
UPRE_SHA=4c93eb3c14468e50742bc73cd31312c7ffef4565b1e1b0401a11f28e44c3485a
LK_SIZE=16777216
PRE_SIZE=8056832

log() {
  [ -d "$ROOT" ] || return 0
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null
}

set_status() {
  [ -d "$ROOT" ] && printf '%s\n' "$1" > "$STATUSFILE" 2>/dev/null
  [ -d "$ST" ] && printf '%s\n' "${2:-$1}" > "$STF" 2>/dev/null
}

sha_file() {
  sha256sum "$1" 2>/dev/null | cut -d ' ' -f1
}

file_context() {
  ls -Zd "$1" 2>/dev/null | cut -d ' ' -f1
}

slots() {
  CUR=${ro_boot_slot_suffix:-$(getprop ro.boot.slot_suffix)}
  case "$CUR" in
    _a) TGT=_b ;;
    _b) TGT=_a ;;
    *) echo "unsupported current slot: $CUR" >&2; return 2 ;;
  esac
  CUR_LK=$BYNAME/lk$CUR
  TGT_LK=$BYNAME/lk$TGT
  CUR_PRE=$BYNAME/preloader_raw$CUR
  TGT_PRE=$BYNAME/preloader_raw$TGT
}

ensure_stock() {
  mkdir -p "$ROOT" || return 2
  if [ -f "$SEED_SHA" ]; then
    if [ ! -f "$STOCK" ]; then
      # stock seed exists but image is gone: only the bundled payload with the
      # exact same hash can restore it. After an OTA the new seed intentionally
      # has no bundled copy; fail loudly instead of guessing.
      seed=$(cat "$SEED_SHA" 2>/dev/null)
      [ -n "$seed" ] && [ -f "$STOCK_GZ" ] || return 0
      if [ "$seed" = "$STOCK_SHA_INITIAL" ]; then
        gzip -dc "$STOCK_GZ" > "$STOCK.tmp" 2>/dev/null || { rm -f "$STOCK.tmp"; return 2; }
        if [ "$(sha_file "$STOCK.tmp")" = "$seed" ] && [ "$(stat -c %s "$STOCK.tmp")" = "$LK_SIZE" ]; then
          mv -f "$STOCK.tmp" "$STOCK" || return 2
        else
          rm -f "$STOCK.tmp"
        fi
      fi
    fi
    return 0
  fi
  if [ -f "$STOCK" ]; then
    cur=$(sha_file "$STOCK")
    if [ "$cur" = "$STOCK_SHA_INITIAL" ]; then
      printf '%s\n' "$STOCK_SHA_INITIAL" > "$SEED_SHA.tmp" && mv -f "$SEED_SHA.tmp" "$SEED_SHA" || return 2
      sync
      return 0
    fi
    echo "stock image exists without trusted seed" >&2
    return 2
  fi
  [ -f "$STOCK_GZ" ] || { echo "missing stock image payload: $STOCK_GZ" >&2; return 2; }
  gzip -dc "$STOCK_GZ" > "$STOCK.tmp" 2>/dev/null || {
    rm -f "$STOCK.tmp"; echo "stock image decompress failed" >&2; return 2;
  }
  if [ "$(stat -c %s "$STOCK.tmp")" != "$LK_SIZE" ] || \
     [ "$(sha_file "$STOCK.tmp")" != "$STOCK_SHA_INITIAL" ]; then
    rm -f "$STOCK.tmp"
    echo "stock image payload hash/size mismatch" >&2
    return 2
  fi
  printf '%s\n' "$STOCK_SHA_INITIAL" > "$SEED_SHA.tmp" || { rm -f "$STOCK.tmp" "$SEED_SHA.tmp"; return 2; }
  mv -f "$STOCK.tmp" "$STOCK" && mv -f "$SEED_SHA.tmp" "$SEED_SHA" || return 2
  sync
  return 0
}

release_dead_lock() {
  [ -d "$LOCK" ] || return 0
  if [ -f "$LOCK/pid" ]; then
    pid=$(cat "$LOCK/pid" 2>/dev/null)
    if [ -n "$pid" ] && [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    rm -f "$LOCK/pid"
  fi
  rmdir "$LOCK" 2>/dev/null
  return 0
}

detach_loop() {
  [ -n "${1:-}" ] || return 0
  losetup "$1" >/dev/null 2>&1 || return 0
  losetup -d "$1"
}

restore_link() {
  path=$1; loop=$2; real=$3
  if [ -L "$real" ]; then
    if [ -L "$path" ]; then
      [ "$(readlink "$path")" = "$loop" ] || {
        echo "refusing to replace unexpected link: $path" >&2; return 1;
      }
      rm -f "$path" || return 1
    elif [ -e "$path" ]; then
      echo "refusing to replace unexpected node: $path" >&2
      return 1
    fi
    mv "$real" "$path" || return 1
  elif [ -L "$path" ] && [ "$(readlink "$path")" = "$loop" ]; then
    echo "missing backup link: $real" >&2
    return 1
  fi
}

swap_link() {
  path=$1; loop=$2; real=$3
  mv "$path" "$real" || return 1
  if ! ln -s "$loop" "$path"; then
    mv "$real" "$path"
    return 1
  fi
}

label_guard() {
  chcon u:object_r:lk_block_device:s0 "$SRC_LOOP" "$TGT_LK_LOOP" || return 1
  chcon u:object_r:preloader_block_device:s0 "$TGT_PRE_LOOP" || return 1
  chcon -h "$SRC_LINK_LABEL" "$BYNAME/lk$CUR" || return 1
  chcon -h "$TGT_LK_LINK_LABEL" "$BYNAME/lk$TGT" || return 1
  chcon -h "$TGT_PRE_LINK_LABEL" "$BYNAME/preloader_raw$TGT" || return 1
  [ "$(file_context "$SRC_LOOP")" = u:object_r:lk_block_device:s0 ] || return 1
  [ "$(file_context "$TGT_LK_LOOP")" = u:object_r:lk_block_device:s0 ] || return 1
  [ "$(file_context "$TGT_PRE_LOOP")" = u:object_r:preloader_block_device:s0 ] || return 1
  [ "$(file_context "$BYNAME/lk$CUR")" = "$SRC_LINK_LABEL" ] || return 1
  [ "$(file_context "$BYNAME/lk$TGT")" = "$TGT_LK_LINK_LABEL" ] || return 1
  [ "$(file_context "$BYNAME/preloader_raw$TGT")" = "$TGT_PRE_LINK_LABEL" ] || return 1
}

preflight() {
  [ "$(id -u)" = 0 ] || { echo "root required" >&2; return 2; }
  [ "$(getprop ro.product.model)" = LDY-AN00 ] || {
    echo "unsupported model: $(getprop ro.product.model)" >&2; return 2;
  }
  slots || return 2
  ensure_stock || return 2
  if grep -q " $BYNAME " /proc/mounts; then
    echo "refusing: $BYNAME is a mount point" >&2
    return 2
  fi
  STOCK_SHA=$STOCK_SHA_INITIAL
  [ ! -f "$SEED_SHA" ] || STOCK_SHA=$(cat "$SEED_SHA")
  case "$STOCK_SHA" in
    *[!0-9a-f]*|'') echo "invalid stock seed hash" >&2; return 2 ;;
  esac
  [ "${#STOCK_SHA}" = 64 ] || { echo "invalid stock seed hash" >&2; return 2; }
  for spec in "$STOCK:$STOCK_SHA:$LK_SIZE"; do
    p=${spec%%:*}; rest=${spec#*:}; want=${rest%%:*}; size=${rest##*:}
    [ -f "$p" ] || { echo "missing: $p" >&2; return 2; }
    [ "$(stat -c %s "$p")" = "$size" ] || { echo "bad size: $p" >&2; return 2; }
    got=$(sha_file "$p")
    [ "$got" = "$want" ] || { echo "bad sha256: $p ($got)" >&2; return 2; }
  done
  for spec in "$CUR_LK:$LK_SIZE" "$TGT_LK:$LK_SIZE" "$CUR_PRE:$PRE_SIZE" "$TGT_PRE:$PRE_SIZE"; do
    p=${spec%%:*}; want=${spec##*:}
    [ -b "$p" ] || { echo "missing block node: $p" >&2; return 2; }
    [ "$(blockdev --getsize64 "$p")" = "$want" ] || { echo "bad geometry: $p" >&2; return 2; }
  done
  [ "$(sha_file "$CUR_LK")" = "$ULK_SHA" ] || {
    echo "running LK is not the expected unlocked image" >&2; return 2;
  }
  [ "$(sha_file "$TGT_LK")" = "$ULK_SHA" ] || {
    echo "target LK is not the expected unlocked image" >&2; return 2;
  }
  [ "$(sha_file "$CUR_PRE")" = "$UPRE_SHA" ] || {
    echo "running preloader is not the expected unlocked image" >&2; return 2;
  }
  [ "$(sha_file "$TGT_PRE")" = "$UPRE_SHA" ] || {
    echo "target preloader is not the expected unlocked image" >&2; return 2;
  }
  [ "$(file_context "$CUR_LK")" = u:object_r:lk_block_device:s0 ] || {
    echo "unexpected running LK link label" >&2; return 2;
  }
  [ "$(file_context "$TGT_LK")" = u:object_r:lk_block_device:s0 ] || {
    echo "unexpected target LK link label" >&2; return 2;
  }
  [ "$(file_context "$TGT_PRE")" = u:object_r:postinstall_block_device:s0 ] || {
    echo "unexpected target preloader link label" >&2; return 2;
  }
  for p in "$BYNAME/.lk$CUR.hsu-real" "$BYNAME/.lk$TGT.hsu-real" \
           "$BYNAME/.preloader_raw$TGT.hsu-real"; do
    [ ! -e "$p" ] && [ ! -L "$p" ] || { echo "stale backup link: $p" >&2; return 2; }
  done
  echo "PREFLIGHT_OK current=$CUR target=$TGT stock=$STOCK_SHA unlocked_lk=$ULK_SHA unlocked_preloader=$UPRE_SHA"
}

finish_seed() {
  [ -f "$SEED_NEXT" ] || return 0
  want=$(cat "$SEED_NEXT")
  case "$want" in
    *[!0-9a-f]*|'') echo "invalid pending stock hash" >&2; return 5 ;;
  esac
  [ "${#want}" = 64 ] || { echo "invalid pending stock hash" >&2; return 5; }
  if [ -f "$NEXT" ]; then
    [ "$(sha_file "$NEXT")" = "$want" ] || { echo "pending stock hash mismatch" >&2; return 5; }
    [ "$(stat -c %s "$NEXT")" = "$LK_SIZE" ] || { echo "bad pending stock size" >&2; return 5; }
    mv -f "$NEXT" "$STOCK" || return 5
  fi
  [ "$(sha_file "$STOCK")" = "$want" ] || { echo "installed stock hash mismatch" >&2; return 5; }
  mv -f "$SEED_NEXT" "$SEED_SHA" || return 5
  sync
}

valid_next_stock() {
  [ -f "$NEXT" ] || return 1
  [ "$(stat -c %s "$NEXT")" = "$LK_SIZE" ] || return 1
  next_sha=$(sha_file "$NEXT")
  [ "$next_sha" != "$ULK_SHA" ] || return 1
  cmp -s "$NEXT" /dev/zero && return 1
  return 0
}

commit_stock() {
  valid_next_stock || { echo "target LK does not contain a new stock image" >&2; return 5; }
  printf '%s\n' "$next_sha" > "$SEED_NEXT" || return 5
  finish_seed
}

arm() {
  preflight || return 2
  [ "$(getprop init.svc.update_engine)" != running ] || {
    echo "update_engine already running; arm before starting OTA" >&2; return 3;
  }
  [ ! -e "$STATE" ] || { echo "stale state; run disarm first" >&2; return 3; }
  [ ! -e "$NEXT" ] && [ ! -e "$PRE_TARGET" ] && [ ! -e "$SEED_NEXT" ] || {
    echo "stale target files; run disarm first" >&2; return 3;
  }
  release_dead_lock || { echo "guard already running" >&2; return 3; }
  SRC_LINK_LABEL=$(file_context "$CUR_LK") || return 3
  TGT_LK_LINK_LABEL=$(file_context "$TGT_LK") || return 3
  TGT_PRE_LINK_LABEL=$(file_context "$TGT_PRE") || return 3
  mkdir "$ROOT" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || { echo "already armed or locked" >&2; return 3; }
  printf '%s\n' "$$" > "$LOCK/pid"
  truncate -s "$LK_SIZE" "$NEXT" || { rm -f "$LOCK/pid"; rmdir "$LOCK"; return 3; }
  truncate -s "$PRE_SIZE" "$PRE_TARGET" || {
    rm -f "$NEXT" "$LOCK/pid"; rmdir "$LOCK"; return 3;
  }
  SRC_LOOP=$(losetup -rfs "$STOCK") || {
    rm -f "$NEXT" "$PRE_TARGET" "$LOCK/pid"; rmdir "$LOCK"; return 3;
  }
  TGT_LK_LOOP=$(losetup -fs "$NEXT") || {
    detach_loop "$SRC_LOOP"; rm -f "$NEXT" "$PRE_TARGET" "$LOCK/pid"; rmdir "$LOCK"; return 3;
  }
  TGT_PRE_LOOP=$(losetup -fs "$PRE_TARGET") || {
    detach_loop "$TGT_LK_LOOP"; detach_loop "$SRC_LOOP"
    rm -f "$NEXT" "$PRE_TARGET" "$LOCK/pid"; rmdir "$LOCK"; return 3;
  }
  SRC_REAL=$BYNAME/.lk$CUR.hsu-real
  TGT_LK_REAL=$BYNAME/.lk$TGT.hsu-real
  TGT_PRE_REAL=$BYNAME/.preloader_raw$TGT.hsu-real
  printf 'BOOTID=%s\nCUR=%s\nTGT=%s\nSRC_LOOP=%s\nSRC_REAL=%s\nTGT_LK_LOOP=%s\nTGT_LK_REAL=%s\nTGT_PRE_LOOP=%s\nTGT_PRE_REAL=%s\nSRC_LINK_LABEL=%s\nTGT_LK_LINK_LABEL=%s\nTGT_PRE_LINK_LABEL=%s\n' \
    "$(st_boot_id)" "$CUR" "$TGT" "$SRC_LOOP" "$SRC_REAL" "$TGT_LK_LOOP" "$TGT_LK_REAL" \
    "$TGT_PRE_LOOP" "$TGT_PRE_REAL" "$SRC_LINK_LABEL" "$TGT_LK_LINK_LABEL" \
    "$TGT_PRE_LINK_LABEL" > "$STATE.tmp" || {
      detach_loop "$TGT_PRE_LOOP"; detach_loop "$TGT_LK_LOOP"; detach_loop "$SRC_LOOP"
      rm -f "$NEXT" "$PRE_TARGET" "$STATE.tmp" "$LOCK/pid"; rmdir "$LOCK"; return 3;
    }
  mv "$STATE.tmp" "$STATE" || {
    detach_loop "$TGT_PRE_LOOP"; detach_loop "$TGT_LK_LOOP"; detach_loop "$SRC_LOOP"
    rm -f "$NEXT" "$PRE_TARGET" "$STATE.tmp" "$LOCK/pid"; rmdir "$LOCK"; return 3;
  }
  if ! swap_link "$CUR_LK" "$SRC_LOOP" "$SRC_REAL" ||
     ! swap_link "$TGT_LK" "$TGT_LK_LOOP" "$TGT_LK_REAL" ||
     ! swap_link "$TGT_PRE" "$TGT_PRE_LOOP" "$TGT_PRE_REAL"; then
    disarm
    echo "failed to install guarded links" >&2
    return 3
  fi
  if ! label_guard; then
    disarm
    echo "failed to label guarded loops for update_engine" >&2
    return 3
  fi
  [ "$(sha_file "$CUR_LK")" = "$STOCK_SHA" ] || {
    disarm; echo "source hash mismatch" >&2; return 3;
  }
  [ "$(blockdev --getsize64 "$TGT_LK")" = "$LK_SIZE" ] || {
    disarm; echo "target LK loop geometry mismatch" >&2; return 3;
  }
  [ "$(blockdev --getsize64 "$TGT_PRE")" = "$PRE_SIZE" ] || {
    disarm; echo "target preloader loop geometry mismatch" >&2; return 3;
  }
  rm -f "$ROOT/done" "$ROOT/ready" "$ROOT/failed" "$ROOT/started" "$ROOT/reboot-pending"
  set_status "armed current=$CUR target=$TGT source_loop=$SRC_LOOP target_lk_loop=$TGT_LK_LOOP target_preloader_loop=$TGT_PRE_LOOP" "armed $CUR->$TGT"
  log "armed current=$CUR target=$TGT source_loop=$SRC_LOOP target_lk_loop=$TGT_LK_LOOP target_preloader_loop=$TGT_PRE_LOOP"
  rm -f "$LOCK/pid" 2>/dev/null
  rmdir "$LOCK" 2>/dev/null
  echo "ARM_OK current=$CUR target=$TGT source=stock targets=loops"
}

disarm() {
  [ -f "$STATE" ] || return 0
  . "$STATE"
  restore_link "$BYNAME/lk$CUR" "$SRC_LOOP" "$SRC_REAL" || return 4
  restore_link "$BYNAME/lk$TGT" "$TGT_LK_LOOP" "$TGT_LK_REAL" || return 4
  restore_link "$BYNAME/preloader_raw$TGT" "$TGT_PRE_LOOP" "$TGT_PRE_REAL" || return 4
  [ "$(sha_file "$BYNAME/lk$CUR")" = "$ULK_SHA" ] || {
    echo "restored running LK hash mismatch" >&2; return 4;
  }
  [ "$(sha_file "$BYNAME/lk$TGT")" = "$ULK_SHA" ] || {
    echo "restored target LK hash mismatch" >&2; return 4;
  }
  [ "$(sha_file "$BYNAME/preloader_raw$TGT")" = "$UPRE_SHA" ] || {
    echo "restored target preloader hash mismatch" >&2; return 4;
  }
  # Only touch loops still backed by OUR files. A stale state from before a
  # reboot must not detach a loop number later reused by APEX or other daemons.
  for loop in "$SRC_LOOP" "$TGT_LK_LOOP" "$TGT_PRE_LOOP"; do
    [ -b "$loop" ] || continue
    case "$loop" in
      "$SRC_LOOP") back=$STOCK ;;
      "$TGT_LK_LOOP") back=$NEXT ;;
      "$TGT_PRE_LOOP") back=$PRE_TARGET ;;
      *) back= ;;
    esac
    [ -n "$back" ] || continue
    losetup "$loop" 2>/dev/null | grep -Fq "$back" || continue
    chcon u:object_r:loop_device:s0 "$loop" || return 4
    detach_loop "$loop" || return 4
  done
  finish_seed || return 5
  # Keep a valid newly written target lk as a pending seed. It is committed on
  # a later boot only if the slot really switched to TGT (proves OTA success);
  # this covers disabling the feature after a successful install but before
  # the reboot.
  if valid_next_stock; then
    psha=$(sha_file "$NEXT")
    if mv -f "$NEXT" "$PENDING" && printf '%s\n' "$psha" > "$PENDING_SHA" && \
       printf '%s\n' "$TGT" > "$PENDING_TGT"; then
      log "saved pending stock image sha=$psha target=$TGT"
    else
      rm -f "$PENDING" "$PENDING_SHA" "$PENDING_TGT" 2>/dev/null
    fi
  fi
  rm -f "$NEXT" "$PRE_TARGET" "$STATE"
  if [ -f "$LOCK/pid" ]; then
    pid=$(cat "$LOCK/pid" 2>/dev/null)
    if [ -z "$pid" ] || [ "$pid" = "$$" ] || ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$LOCK/pid"
      rmdir "$LOCK" 2>/dev/null
    fi
  fi
  set_status "disarmed" "disarmed"
  log "disarmed source_loop=$SRC_LOOP target_lk_loop=$TGT_LK_LOOP target_preloader_loop=$TGT_PRE_LOOP"
}

adopt_guard() {
  [ -f "$STATE" ] || return 4
  . "$STATE"
  now_slot=${ro_boot_slot_suffix:-$(getprop ro.boot.slot_suffix)}
  [ "$now_slot" = "$CUR" ] || { echo "slot changed since guard was armed" >&2; return 4; }
  STOCK_SHA=$STOCK_SHA_INITIAL
  [ ! -f "$SEED_SHA" ] || STOCK_SHA=$(cat "$SEED_SHA")
  case "$STOCK_SHA" in
    *[!0-9a-f]*|'') echo "invalid stock seed hash" >&2; return 4 ;;
  esac
  [ "${#STOCK_SHA}" = 64 ] || { echo "invalid stock seed hash" >&2; return 4; }
  for spec in "$BYNAME/lk$CUR:$SRC_LOOP:$STOCK:$LK_SIZE" \
              "$BYNAME/lk$TGT:$TGT_LK_LOOP:$NEXT:$LK_SIZE" \
              "$BYNAME/preloader_raw$TGT:$TGT_PRE_LOOP:$PRE_TARGET:$PRE_SIZE"; do
    path=${spec%%:*}; rest=${spec#*:}; loop=${rest%%:*}; rest=${rest#*:}
    backing=${rest%%:*}; size=${rest##*:}
    [ -L "$path" ] && [ "$(readlink "$path")" = "$loop" ] || {
      echo "guard link missing: $path" >&2; return 4;
    }
    [ -b "$loop" ] && [ "$(blockdev --getsize64 "$loop")" = "$size" ] || {
      echo "guard loop missing or wrong size: $loop" >&2; return 4;
    }
    losetup "$loop" 2>/dev/null | grep -Fq "$backing" || {
      echo "guard loop backing mismatch: $loop" >&2; return 4;
    }
  done
  [ "$(sha_file "$BYNAME/lk$CUR")" = "$STOCK_SHA" ] || {
    echo "guarded source hash mismatch" >&2; return 4;
  }
  label_guard || return 4
  return 0
}

# Previous boot's state: /dev/block/by-name was recreated by the new boot, so
# the guarded links are already gone. If the active slot is the old target and
# the scratch lk is a valid new stock image, that image becomes the next seed;
# otherwise the scratch files are discarded. Also detach any of our loops that
# still happen to be attached to our backing files (backing-checked).
reconcile_boot() {
  [ -f "$STATE" ] || return 0
  . "$STATE"
  old_cur=$CUR
  old_tgt=$TGT
  now_slot=${ro_boot_slot_suffix:-$(getprop ro.boot.slot_suffix)}
  if [ "$now_slot" = "$old_tgt" ] && [ -f "$NEXT" ]; then
    if commit_stock; then
      log "boot reconcile: OTA applied $old_cur->$old_tgt; new stock seed $(cat "$SEED_SHA" 2>/dev/null)"
    else
      log "boot reconcile: OTA slot switched but scratch lk rejected; stock seed unchanged"
    fi
  else
    log "boot reconcile: previous guard not applied (active=$now_slot old_target=$old_tgt); discarding scratch"
  fi
  for loop in "$SRC_LOOP" "$TGT_LK_LOOP" "$TGT_PRE_LOOP"; do
    [ -b "$loop" ] || continue
    case "$loop" in
      "$SRC_LOOP") back=$STOCK ;;
      "$TGT_LK_LOOP") back=$NEXT ;;
      "$TGT_PRE_LOOP") back=$PRE_TARGET ;;
      *) back= ;;
    esac
    [ -n "$back" ] || continue
    losetup "$loop" 2>/dev/null | grep -Fq "$back" || continue
    chcon u:object_r:loop_device:s0 "$loop" 2>/dev/null
    detach_loop "$loop"
  done
  rm -f "$STATE" "$NEXT" "$PRE_TARGET" "$SEED_NEXT" "$ROOT/ready" "$ROOT/failed" \
        "$ROOT/started" "$ROOT/reboot-pending" "$ROOT/logcat.fifo" 2>/dev/null
  rm -rf "$LOCK" "$ROOT/monitor.lock" 2>/dev/null
  rm -f "$ROOT/guard.pid" 2>/dev/null
  return 0
}

# Commit a pending stock image saved by an earlier same-boot disarm, but only
# when the active slot is the target that pending image was written for.
finish_pending() {
  [ -f "$PENDING" ] || [ -f "$PENDING_SHA" ] || [ -f "$PENDING_TGT" ] || return 0
  now_slot=${ro_boot_slot_suffix:-$(getprop ro.boot.slot_suffix)}
  want=$(cat "$PENDING_SHA" 2>/dev/null)
  ptgt=$(cat "$PENDING_TGT" 2>/dev/null)
  ok=0
  if [ -f "$PENDING" ] && [ "$now_slot" = "$ptgt" ] && \
     [ "$(stat -c %s "$PENDING")" = "$LK_SIZE" ] && \
     [ "$(sha_file "$PENDING")" = "$want" ] && [ "$want" != "$ULK_SHA" ] && \
     [ -n "$want" ] && ! cmp -s "$PENDING" /dev/zero; then
    if mv -f "$PENDING" "$STOCK" && printf '%s\n' "$want" > "$SEED_SHA.tmp" && \
       mv -f "$SEED_SHA.tmp" "$SEED_SHA"; then
      ok=1
      sync
      log "boot reconcile: committed pending stock seed $want slot=$now_slot"
    fi
  fi
  [ "$ok" = 1 ] || log "boot reconcile: discarded pending stock image (active=$now_slot target=$ptgt)"
  rm -f "$PENDING" "$PENDING_SHA" "$PENDING_TGT" "$SEED_SHA.tmp" 2>/dev/null
  return 0
}

cmd_start() {
  mkdir -p "$ROOT" 2>/dev/null || return 2
  # Drop any watcher left by an older guard version (this version is one-shot
  # and starts no background process).
  pkill -f "[o]tafix/ota_guard.sh.* monitor" 2>/dev/null
  pkill -f "logcat -v brief -s update_engine:I HnOUC:I" 2>/dev/null
  rm -rf "$ROOT/monitor.lock" 2>/dev/null
  rm -f "$ROOT/guard.pid" "$ROOT/logcat.fifo" 2>/dev/null
  nowid=$(st_boot_id)
  if [ -f "$STATE" ]; then
    sid=$(sed -n 's/^BOOTID=//p' "$STATE" 2>/dev/null | head -n 1)
    now_slot=${ro_boot_slot_suffix:-$(getprop ro.boot.slot_suffix)}
    if [ -n "$sid" ] && [ "$sid" = "$nowid" ]; then
      # Same boot: verify the armed links/hash/labels without changing them.
      if adopt_guard; then
        set_status "armed current=$CUR target=$TGT (verified)" "armed $CUR->$TGT"
        return 0
      fi
      if [ "$(getprop init.svc.update_engine)" = running ]; then
        set_status "adopt-failed-engine-running" "armed (engine running, not verified)"
        return 0
      fi
      log "same-boot guard verify failed; re-arming"
      disarm || { set_status "recover-failed" "recover-failed"; return 4; }
    elif [ -z "$sid" ] && [ "$now_slot" = "$(sed -n 's/^CUR=//p' "$STATE" 2>/dev/null | head -n 1)" ]; then
      # Legacy watcher-era state from the same boot: adopt and tag boot id.
      if adopt_guard; then
        printf 'BOOTID=%s\n' "$nowid" >> "$STATE"
        set_status "armed current=$CUR target=$TGT (verified)" "armed $CUR->$TGT"
        return 0
      fi
      if [ "$(getprop init.svc.update_engine)" = running ]; then
        set_status "adopt-failed-engine-running" "armed (engine running, not verified)"
        return 0
      fi
      disarm || { set_status "recover-failed" "recover-failed"; return 4; }
    else
      # New boot (or stale state): reconcile seed/scratch first.
      reconcile_boot || return 5
    fi
  fi
  finish_pending
  if [ "$(getprop init.svc.update_engine)" = running ]; then
    set_status "engine-running-no-guard" "engine-running-no-guard"
    log "update_engine running without armed guard; cannot arm safely"
    return 4
  fi
  finish_seed || { set_status "seed-failed" "seed-failed"; return 5; }
  rm -f "$NEXT" "$PRE_TARGET" 2>/dev/null
  if ! preflight; then
    set_status "preflight-failed" "preflight-failed"
    return 2
  fi
  if ! arm; then
    set_status "arm-failed" "arm-failed"
    return 3
  fi
  return 0
}

cmd_stop() {
  pkill -f "[o]tafix/ota_guard.sh.* monitor" 2>/dev/null
  pkill -f "logcat -v brief -s update_engine:I HnOUC:I" 2>/dev/null
  rm -rf "$ROOT/monitor.lock" 2>/dev/null
  rm -f "$ROOT/guard.pid" "$ROOT/logcat.fifo" 2>/dev/null
  if [ -f "$STATE" ]; then
    sid=$(sed -n 's/^BOOTID=//p' "$STATE" 2>/dev/null | head -n 1)
    nowid=$(st_boot_id)
    if [ -n "$sid" ] && [ "$sid" != "$nowid" ]; then
      reconcile_boot
      finish_pending
      set_status "off" "off"
      return 0
    fi
    if [ "$(getprop init.svc.update_engine)" = running ]; then
      . "$STATE"
      set_status "deferred-stop-engine-running" "armed $CUR->$TGT (engine running)"
      return 0
    fi
    disarm || return 4
  fi
  finish_pending
  set_status "off" "off"
  return 0
}

cmd_status() {
  echo "summary=$(cat "$STF" 2>/dev/null)"
  echo "status=$(cat "$STATUSFILE" 2>/dev/null)"
  echo "engine=$(getprop init.svc.update_engine)"
  echo "slot=$(getprop ro.boot.slot_suffix)"
  [ -f "$STATE" ] && cat "$STATE"
  return 0
}

case "$CMD" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  preflight) preflight ;;
  arm) arm ;;
  disarm) disarm ;;
  status) cmd_status ;;
esac
