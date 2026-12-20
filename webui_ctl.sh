#!/system/bin/sh
# Honor Charge Unlock - WebUI control bridge (called from webroot JS via ksu.exec)
# usage: webui_ctl.sh set <key> <value> | pause | resume | restart | unlock [start|status]
MODDIR=/data/adb/modules/honor_charge_unlock
. "$MODDIR/state.sh"
st_init
CONF=$ST/conf
PIDF=$ST/pid

do_restart() {
  (
    flock -x 9
    if [ -f "$ST/scroll_touch" ]; then
      echo 4 300000 3500000 > /proc/powerhal_cpu_ctrl/perfserv_freq 2>/dev/null
    fi
  ) 9>"$ST/perfserv_freq.lock"
  pkill -9 -f "[g]etevent -lt /dev/input/event2" 2>/dev/null
  rm -f "$ST/scroll_touch" /data/local/tmp/.hcu_tick2
  [ -f "$PIDF" ] && kill -9 "$(cat $PIDF)" 2>/dev/null
  pkill -9 -f "[h]onor_charge_unlock/service.sh" 2>/dev/null
  pkill -9 -f "[A]ctivityManager:I" 2>/dev/null
  pkill -9 -f "sleep 99999999" 2>/dev/null
  pkill -9 -f "sleep 99999998" 2>/dev/null
  rm -f "$PIDF"
  nohup sh "$MODDIR/service.sh" >/dev/null 2>&1 &
}

case "$1" in
  set)
    k=$2; v=$3
    case "$k" in
      screen_on_unlock|unlock_when_screen_off|launch_boost|unlock_boost|disable_preload|fcm_unlock|vpn_lock|lsp_fix|thirdparty_home|volte_fix|qr_fix|esim_fix|para_reboot_fix|ota_check_fix|ota_wp_fix|ota_native_fix|fingerprint_vibrate|spk_resume_fix|touch_rate_fix)
        case "$v" in 0|1) ;; *) echo "ERR bad value"; exit 1 ;; esac ;;
      region_mode)
        case "$v" in default|cn|overseas) ;; *) echo "ERR bad value"; exit 1 ;; esac ;;
      smartae_target)
        # rear-main AE luma target: 0 = off, sane band 100..250 (factory 200)
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -ne 0 ] && { [ "$v" -lt 100 ] && v=100; [ "$v" -gt 250 ] && v=250; } ;;
      sharpen_level)
        # rear-main EE sharpening tier: 0 = off (factory), 1..4 (default x1.5)
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 4 ] && v=4 ;;
      beauty_cut)
        # front-beauty intensity cut in percent: 0 = off (factory curves), 1..90
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 90 ] && v=90 ;;
      scroll_cap)
        case "$v" in 0|600000|700000|800000|900000) ;; *) echo "ERR bad value"; exit 1 ;; esac ;;
      uw_exp_ms)
        # ultra-wide low-light exposure ceiling: 0 = off (factory 200ms),
        # sane band 150..999; 200-499 selects the fps2 stage, 500+ fps1
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 0 ] && { [ "$v" -lt 150 ] && v=150; [ "$v" -gt 999 ] && v=999; } ;;
      uw_iso_gain)
        # ultra-wide AE table ISO scale in percent: factory 100, cap 250;
        # measured >=150 trades exposure for gain and shifts color red
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -lt 100 ] && v=100
        [ "$v" -gt 250 ] && v=250 ;;
      launch_boost_ms)
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 5000 ] && v=5000 ;;
      page_boost_ms)
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 3000 ] && v=3000 ;;
      unlock_boost_ms)
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 3000 ] && v=3000 ;;
      scroll_cap_ms)
        case "$v" in ""|*[!0-9]*) echo "ERR bad value"; exit 1 ;; esac
        [ "$v" -gt 600000 ] && v=600000 ;;
      *) echo "ERR unknown key"; exit 1 ;;
    esac
    if grep -q "^$k=" "$CONF" 2>/dev/null; then
      sed -i "s/^$k=.*/$k=$v/" "$CONF"
    else
      echo "$k=$v" >> "$CONF"
    fi
    do_restart
    echo "OK $k=$v daemon reloading"
    ;;
  pause)
    touch $ST/paused
    echo "OK paused" ;;
  resume)
    rm -f $ST/paused
    echo "OK resumed" ;;
  restart)
    do_restart
    echo "OK restarted" ;;
  unlock)
    # One-click dual-slot unlock (unlock/apply.sh). WebUI exec is normally root
    # under KSU; for temporary root (GhostLock/GhostKey) re-exec through su once
    # if the bridge runs unprivileged.
    sub=${2:-start}
    case "$sub" in start|status) ;; *) echo "ERR bad unlock command"; exit 1 ;; esac
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
      for rsu in su /data/local/tmp/su; do
        if [ -x "$rsu" ] || command -v "$rsu" >/dev/null 2>&1; then
          if "$rsu" -c 'id -u' 2>/dev/null | grep -qx 0; then
            exec "$rsu" -c "sh '$MODDIR/webui_ctl.sh' unlock $sub"
          fi
        fi
      done
      echo "ERR not_root"
      exit 1
    fi
    case "$sub" in
      start) sh "$MODDIR/unlock/apply.sh" start ;;
      status)
        for f in state step msg ts; do
          [ -f "$ST/unlock/status" ] && sed -n "s/^$f=//p" "$ST/unlock/status" | head -n 1
        done ;;
    esac ;;
  *)
    echo "usage: webui_ctl.sh set <key> <value> | pause | resume | restart | unlock [start|status]" ;; 
esac
