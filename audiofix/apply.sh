#!/system/bin/sh
# Honor Charge Unlock - speaker pause/resume swelling fix (spk_resume_fix)
# usage: audiofix/apply.sh <moddir> <0|1> [boot|runtime]
#
# On LDY-AN00 (MagicOS 10/11) speaker playback has a ~100-300 ms +6..11 dB
# swell when resuming after pause. A clean on-device A/B (MiXplorer, 1 kHz
# constant tone, PC microphone) showed the factory PlaybackDRC_AudioParam.xml
# / MTK BesLoudness path is NOT loaded on this ROM (MTK_BESLOUDNESS_SUPPORT=no
# and the audio HAL plays through the SmartPA path, bypassing Aurisys), and
# zeroing DRC_Gn changed nothing. The resume-specific overshoot instead comes
# from Honor SWS/Xisten speaker post-processing, which is forced always-on for
# the speaker by ro.config.swsAlwaysActiveForSPK=true:
#   - first play: onset ratio ~1.04 (flat)
#   - pause -> resume: onset peak ~1.6-2.3x steady for ~100-150 ms
#   - with ro.config.swsAlwaysActiveForSPK=false: resume ratio drops to ~1.04
#     at normal volume, matching first play.
# The property is read when the audio HAL/audioserver starts, so:
#   - boot mode: called from post-fs-data.sh before audioserver starts
#   - runtime mode: called from service.sh; if the value changed, the audio HAL
#     and audioserver are restarted so the toggle lands without a reboot.
# Off restores the stock value (true). Nothing on any partition is modified.
MODDIR=$1
ON=$2
MODE=$3
. "$MODDIR/state.sh"

STF=$ST/spk
PR=ro.config.swsAlwaysActiveForSPK
RP=/data/adb/ksu/bin/resetprop
[ -x "$RP" ] || RP=resetprop

if [ "$ON" = "1" ]; then WANT=false; else WANT=true; fi

cur() { getprop "$PR" 2>/dev/null; }
setp() { "$RP" -n "$PR" "$1" 2>/dev/null; }

[ -d "$ST" ] || mkdir -p "$ST" 2>/dev/null

if [ "$MODE" = "boot" ]; then
  setp "$WANT"
  if [ "$(cur)" = "$WANT" ]; then
    if [ "$ON" = "1" ]; then echo "on" > "$STF" 2>/dev/null; else echo "off" > "$STF" 2>/dev/null; fi
  else
    echo "prop-failed" > "$STF" 2>/dev/null
  fi
  exit 0
fi

# runtime: change prop only when needed, then bounce audio services so the
# already-running HAL picks the new value up. On a plain boot the value set by
# post-fs-data already matches, so no audio restart happens.
CHANGED=0
if [ "$(cur)" != "$WANT" ]; then
  setp "$WANT"
  CHANGED=1
fi
if [ "$(cur)" != "$WANT" ]; then
  echo "prop-failed" > "$STF" 2>/dev/null
  exit 0
fi
if [ "$CHANGED" = "1" ]; then
  for nm in android.hardware.audio.service-aidl.mediatek audioserver; do
    for p in $(pidof "$nm" 2>/dev/null); do
      kill -9 "$p" 2>/dev/null
    done
  done
  i=0
  while [ "$i" -lt 25 ]; do
    pidof android.hardware.audio.service-aidl.mediatek >/dev/null 2>&1 \
      && pidof audioserver >/dev/null 2>&1 && break
    sleep 0.2
    i=$((i + 1))
  done
fi
if [ "$ON" = "1" ]; then echo "on" > "$STF" 2>/dev/null; else echo "off" > "$STF" 2>/dev/null; fi
exit 0
