#!/system/bin/sh
# HonorSchedulerUnlock - unified event-window CPU state machine (v2.7.0)
#
# All perfserv_freq writers go through this file so events cannot fight over
# priority with ad-hoc flag files. An event starts a named profile with a TTL;
# profiles declare p0/p4/p7 min/max and whether the scroll cap may override
# them. Touch down/up is a layer, not a separate writer: when the active profile
# allows it, p4 max is clamped to scroll_cap; otherwise the profile wins.
#
# State ($ST/perf_state, five key=value lines):
#   profile=base|boost|<future profile>
#   kind=cold|page|unlock|... (event detail shown in the panel)
#   touch=0|1 + touch_until=<monotonic s> (scroll layer TTL safety)
#   epoch=<n> (invalidates stale renewal timers)
#   boot=<boot_id>
# Display line ($ST/perf): base / boost:cold / boost:page / boost:unlock /
# scroll / <profile>+scroll. dashboard.sh exposes it as PERF_STATE.
#
# Caller must define ST and NODE before sourcing, plus optional
# scroll_cap (mA, 0=off), scroll_cap_ms (touch-layer safety TTL, default 60000).
# Base values are the device's stock cluster ceilings:
#   policy0 (cores 0-3) 2.7G, policy4 (cores 4-6) 3.5G, policy7 (core 7) 4.21G.

PS_STATE=$ST/perf_state
PS_OUT=$ST/perf
PS_LOCK=$ST/perfserv_freq.lock
PS_P0MIN=300000; PS_P0MAX=2700000
PS_P4MIN=300000; PS_P4MAX=3500000
PS_P7MIN=300000; PS_P7MAX=4210000

[ -n "$scroll_cap_ms" ] || scroll_cap_ms=60000
case "$scroll_cap_ms" in ''|*[!0-9]*) scroll_cap_ms=60000 ;; esac
[ "$scroll_cap_ms" -lt 5000 ] && scroll_cap_ms=5000
[ "$scroll_cap_ms" -gt 600000 ] && scroll_cap_ms=600000

# profileName -> "p0min p0max p4min p4max p7min p7max allow_scroll"
# New event types (game/typing/...) only need a line here + a ps_start caller.
ps_spec() {
  case "$1" in
    base)
      echo "$PS_P0MIN $PS_P0MAX $PS_P4MIN $PS_P4MAX $PS_P7MIN $PS_P7MAX 1" ;;
    boost)
      echo "$PS_P0MAX $PS_P0MAX $PS_P4MAX $PS_P4MAX $PS_P7MAX $PS_P7MAX 0" ;;
    *)
      echo "$PS_P0MIN $PS_P0MAX $PS_P4MIN $PS_P4MAX $PS_P7MIN $PS_P7MAX 1" ;;
  esac
}

ps_load() {
  s_epoch=0; s_profile=base; s_kind=none; s_touch=0; s_touch_until=0; s_boot=""
  [ -f "$PS_STATE" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      epoch) s_epoch=${v:-0} ;;
      profile) s_profile=${v:-base} ;;
      kind) s_kind=${v:-none} ;;
      touch) s_touch=${v:-0} ;;
      touch_until) s_touch_until=${v:-0} ;;
      boot) s_boot=$v ;;
    esac
  done < "$PS_STATE"
  case "$s_epoch" in ''|*[!0-9]*) s_epoch=0 ;; esac
  case "$s_touch_until" in ''|*[!0-9]*) s_touch_until=0 ;; esac
  [ -n "$s_profile" ] || s_profile=base
}

ps_save() {
  printf 'epoch=%s\nprofile=%s\nkind=%s\ntouch=%s\ntouch_until=%s\nboot=%s\n' \
    "$s_epoch" "$s_profile" "$s_kind" "$s_touch" "$s_touch_until" "$s_boot" > "$PS_STATE.tmp" 2>/dev/null \
    && mv -f "$PS_STATE.tmp" "$PS_STATE" 2>/dev/null
}

ps_now_s() {
  read -r ps_up _ < /proc/uptime 2>/dev/null
  ps_up=${ps_up%%.*}
  case "$ps_up" in ''|*[!0-9]*) ps_up=0 ;; esac
  printf '%s\n' "$ps_up"
}

# compute effective spec under lock, apply node + display
# sets e_profile, e_kind, and writes all three clusters for the active profile
ps_apply_locked() {
  set -- $(ps_spec "$s_profile")
  e_p0min=$1; e_p0max=$2
  e_p4min=$3; e_p4max=$4
  e_p7min=$5; e_p7max=$6
  e_allow=${7:-1}
  e_profile=$s_profile
  # scroll cap is a layer: only if the active profile explicitly allows it
  if [ "$e_allow" = "1" ] && [ "$s_touch" = "1" ] \
     && [ -n "$scroll_cap" ] && [ "$scroll_cap" != "0" ] \
     && [ "$scroll_cap" -lt "$e_p4max" ] 2>/dev/null; then
    e_p4max=$scroll_cap
    [ "$e_profile" = "base" ] && e_profile=scroll || e_profile="${e_profile}+scroll"
  fi
  e_kind=$s_kind
  case "$e_profile" in
    base) e_kind=none ;;
    scroll) e_kind=touch ;;
  esac
  echo 0 "$e_p0min" "$e_p0max" > "$NODE" 2>/dev/null
  echo 4 "$e_p4min" "$e_p4max" > "$NODE" 2>/dev/null
  echo 7 "$e_p7min" "$e_p7max" > "$NODE" 2>/dev/null
  case "$e_profile" in
    base) e_line=base ;;
    scroll) e_line=scroll ;;
    *) e_line="$e_profile:$e_kind" ;;
  esac
  e_old=""
  [ -f "$PS_OUT" ] && read -r e_old < "$PS_OUT" 2>/dev/null
  if [ "$e_old" != "$e_line" ]; then
    printf '%s\n' "$e_line" > "$PS_OUT.tmp" 2>/dev/null \
      && mv -f "$PS_OUT.tmp" "$PS_OUT" 2>/dev/null
  fi
}

# reset on daemon start; $1=1 legacy active flags from <=v2.7.0 rollout
# same-boot active state -> restore base so a killed daemon cannot strand a pin.
ps_init() (
  flock -x 9
  ps_load
  ps_boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  ps_had=0
  if [ "$s_boot" = "$ps_boot" ] && { [ "$s_profile" != "base" ] || [ "$s_touch" = "1" ]; }; then
    ps_had=1
  fi
  [ "${1:-0}" = "1" ] && ps_had=1
  s_epoch=0; s_profile=base; s_kind=none; s_touch=0; s_touch_until=0; s_boot=$ps_boot
  ps_save
  if [ "$ps_had" = "1" ]; then
    ps_apply_locked
  else
    printf 'base\n' > "$PS_OUT.tmp" 2>/dev/null \
      && mv -f "$PS_OUT.tmp" "$PS_OUT" 2>/dev/null
  fi
) 9>"$PS_LOCK"

# output epoch of started profile on stdout
ps_start() (  # $1=profile $2=kind $3=ttl_ms (ttl recorded for panel only; timer is caller)
  flock -x 9
  ps_load
  s_epoch=$((s_epoch + 1))
  s_profile=$1
  s_kind=$2
  s_boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  ps_save
  ps_apply_locked
  printf '%s\n' "$s_epoch"
) 9>"$PS_LOCK"

# explicit end of whatever profile is active (Displayed line / manual stop)
ps_end() (
  flock -x 9
  ps_load
  s_epoch=$((s_epoch + 1))
  s_profile=base
  s_kind=none
  ps_save
  ps_apply_locked
) 9>"$PS_LOCK"

# timeout end: only clear if no newer event took over
ps_stop_if_epoch() (  # $1=epoch
  flock -x 9
  ps_load
  [ "$s_epoch" = "$1" ] || exit 0
  [ "$s_profile" != "base" ] || exit 0
  s_epoch=$((s_epoch + 1))
  s_profile=base
  s_kind=none
  ps_save
  ps_apply_locked
) 9>"$PS_LOCK"

# renewal tick: re-pin the current effective profile while epoch is unchanged
ps_tick() (  # $1=epoch
  flock -x 9
  ps_load
  [ "$s_epoch" = "$1" ] || exit 0
  [ "$s_profile" != "base" ] || exit 0
  ps_apply_locked
) 9>"$PS_LOCK"

ps_epoch_is() {  # $1=expected, no forks
  [ -r "$PS_STATE" ] || return 1
  e=""
  while IFS='=' read -r k v; do
    if [ "$k" = "epoch" ]; then e=$v; break; fi
  done < "$PS_STATE"
  [ "$e" = "$1" ]
}

ps_event() {  # $1=profile $2=kind $3=ttl_ms -> stdout epoch
  ps_start "$1" "$2" "$3"
}

ps_touch_on() (
  flock -x 9
  ps_load
  now=$(ps_now_s)
  until_s=$((now + scroll_cap_ms / 1000))
  if [ "$s_touch" != "1" ] || [ "$s_touch_until" -lt "$now" ] 2>/dev/null; then
    s_touch=1; s_touch_until=$until_s
    ps_save
  else
    # refresh safety TTL on a fresh touch event even if already 1
    s_touch_until=$until_s
    ps_save
  fi
  ps_apply_locked
) 9>"$PS_LOCK"

ps_touch_off() (
  flock -x 9
  ps_load
  if [ "$s_touch" != "0" ] || [ "$s_touch_until" != "0" ]; then
    s_touch=0; s_touch_until=0
    ps_save
    ps_apply_locked
  fi
) 9>"$PS_LOCK"

ps_touch_expire() (
  flock -x 9
  ps_load
  [ "$s_touch" = "1" ] || exit 0
  now=$(ps_now_s)
  [ "$s_touch_until" -gt "$now" ] 2>/dev/null && exit 0
  s_touch=0; s_touch_until=0
  ps_save
  ps_apply_locked
) 9>"$PS_LOCK"

# cheap main-loop safety check (read-only outside lock; actual clear re-checks)
ps_touch_check() {
  [ -r "$PS_STATE" ] || return 0
  t=""; u=""
  while IFS='=' read -r k v; do
    case "$k" in
      touch) t=$v ;;
      touch_until) u=$v ;;
    esac
  done < "$PS_STATE"
  [ "$t" = "1" ] || return 0
  now=$(ps_now_s)
  [ "${u:-0}" -le "$now" ] 2>/dev/null || return 0
  ps_touch_expire
}

# restore base only (uninstall / shutdown)
ps_restore_base() (
  flock -x 9
  echo 0 "$PS_P0MIN" "$PS_P0MAX" > "$NODE" 2>/dev/null
  echo 4 "$PS_P4MIN" "$PS_P4MAX" > "$NODE" 2>/dev/null
  echo 7 "$PS_P7MIN" "$PS_P7MAX" > "$NODE" 2>/dev/null
) 9>"$PS_LOCK"
