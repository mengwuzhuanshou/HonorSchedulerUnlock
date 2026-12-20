#!/system/bin/sh
# HonorSchedulerUnlock - always-on high touch sampling (touch_rate_fix, v2.6.0)
# usage: touchfix/apply.sh <moddir> <0|1> [boot|runtime]
#
# LDY-AN00 defaults to a 120 Hz touch scan rate (TSA project params list
# 120/180/240/300 Hz). Stock Game Assistant / iTouch does NOT raise it for a
# plain foreground game on this ROM (checked with Reverse 1999: scenario stays
# 0x1, runtime rate stays 120), and the ITouchservice V2 support mask here lacks
# the touch-sampling-rate bit. The TSA scenario bit 0x4 ("high-rate game")
# makes TSA_ScenarioProcess select prm+0x12b0 = 300 Hz. We assert only that bit
# through aptouch_daemon's THP command interface; app_feature / typing / DAE
# scenario bits are left untouched, and no partition is written.
#
# thpctl ensure is idempotent (returns without a THP write when 0x4 is already
# set), so the daemon main loop can cheaply re-assert it if DAE rewrites the
# scenario mask. State is only rewritten when it actually changes.
MODDIR=$1
ON=$2
. "$MODDIR/state.sh"

STF=$ST/touchrate
SRC=$MODDIR/touchfix/thpctl
# Android's linker namespace for executables under /data/adb/modules is the
# restricted "(default)" namespace (no /vendor/lib64), so dlopen of
# libthpinterface.so fails there. /data/local/tmp is the ld.config dir.unrestricted
# path, so run a copy from there; refresh it when the module payload changes.
BIN=/data/local/tmp/.hsu_thpctl

[ -d "$ST" ] || mkdir -p "$ST" 2>/dev/null

if [ ! -x "$SRC" ]; then
  echo "missing" > "$STF" 2>/dev/null
  exit 0
fi
if [ ! -x "$BIN" ] || ! cmp -s "$SRC" "$BIN" 2>/dev/null; then
  cp -f "$SRC" "$BIN" 2>/dev/null && chmod 755 "$BIN" 2>/dev/null
fi

if [ "$ON" = "1" ]; then
  if "$BIN" ensure >/dev/null 2>&1; then cur=on; else cur=failed; fi
else
  "$BIN" off >/dev/null 2>&1
  r=$("$BIN" get 2>/dev/null)
  case "$r" in
    OK#*)
      n=${r#OK#}
      if [ $((n & 4)) -ne 0 ]; then cur=failed; else cur=off; fi ;;
    *) cur=off ;;   # aptouch not up yet: stock scenario, nothing to undo
  esac
fi

[ "$(cat "$STF" 2>/dev/null)" = "$cur" ] || echo "$cur" > "$STF" 2>/dev/null
exit 0
