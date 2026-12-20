#!/usr/bin/env python
# Build the distributable KSU module zip.
#
# PowerShell's Compress-Archive writes backslash entry names (camfix\x.xml) and
# drops the unix mode, which makes the module silently fail to run its scripts,
# so packaging goes through this script instead. Entries are copied byte-for-byte
# from the working tree (no newline translation).
#
#   python tools/pack.py            # -> dist/HonorSchedulerUnlock-<ver>.zip
import glob
import os
import re
import stat
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXEC = {"META-INF/com/google/android/update-binary", "customize.sh", "action.sh",
        "post-fs-data.sh", "service.sh", "dashboard.sh", "webui_ctl.sh",
        "tph_restore.sh", "uninstall.sh", "eidfix/apply.sh", "otafix/apply.sh",
        "otafix/ota_guard.sh", "unlock/apply.sh", "state.sh", "perfstate.sh",
        "audiofix/apply.sh", "touchfix/apply.sh", "touchfix/thpctl"}# Byte-exact payloads: the shipped camera/QR override files must keep their
# original CRLF/encoding, so they are never rewritten by an editor round-trip.
FIXED = ["META-INF/com/google/android/update-binary",
         "META-INF/com/google/android/updater-binary",
         "customize.sh", "module.prop", "action.sh", "post-fs-data.sh",
         "service.sh", "dashboard.sh", "webui_ctl.sh", "tph_restore.sh",
         "uninstall.sh", "state.sh", "perfstate.sh",
         "eidfix/apply.sh", "eidfix/patch.bin",
         "otafix/apply.sh", "otafix/ota_guard.sh", "otafix/stock-lk.img.gz",
         "otafix/stock-lk.110.img.gz", "otafix/stock-lk.160.img.gz",
         "otafix/stock-lk.127.img.gz", "otafix/stock-lk.170.img.gz",
         "unlock/apply.sh", "unlock/lk_unlocked.img.gz",
         "unlock/preloader_unlocked.img.gz",
         "audiofix/apply.sh",
         "touchfix/apply.sh", "touchfix/thpctl",
         "esimhook/esimfix.apk",
         "qrfix/facemaskconfig.xml", "camfix/SmartAE_back_orig.xml",
         "camfix/hwbeauty_front_orig.xml",
         "camfix/hwbeauty_front_lp_orig.xml",
         "camfix/hwbeauty_front_lp_orig.127.xml",
         "camfix/beauty.awk",
         "webroot/index.html",
         "system/vendor/lib64/libmtk_wrapper.so",
         "system/vendor/lib64/libmtk_wrapper.110.so",
         "system/vendor/lib64/libmtk_wrapper.160.so",
         "system/vendor/lib64/libmtk_wrapper.127.so",
         "system/vendor/lib64/libpowerhal.so",
         "system/vendor/lib64/libpowerhal.110.so",
         "system/vendor/lib64/libpowerhal.160.so",
         "system/vendor/lib64/libpowerhal.170.so",
         "system/vendor/lib64/libpowerhal.127.so"]
# EE tuning-DB page patches (v2.2.0 sharpen_level): one .bin/.txt/.sha per tier.
# Deliberately dynamic so a tier added/removed in ee_patch/ is packaged as-is.
FIXED += sorted(
    os.path.relpath(p, ROOT).replace(os.sep, "/")
    for p in glob.glob(os.path.join(ROOT, "ee_patch", "*"))
    if os.path.isfile(p)
)


def version():
    with open(os.path.join(ROOT, "module.prop"), "rb") as f:
        txt = f.read().decode("utf-8")
    name = re.search(r"^version=(.+)$", txt, re.M).group(1).strip()
    code = int(re.search(r"^versionCode=(\d+)$", txt, re.M).group(1))
    return name, code


def main():
    ver, code = version()
    missing = [p for p in FIXED if not os.path.isfile(os.path.join(ROOT, p.replace("/", os.sep)))]
    if missing:
        raise SystemExit("MISSING: " + ", ".join(missing))
    out = os.path.join(ROOT, "dist", "HonorSchedulerUnlock-%s.zip" % ver)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for rel in FIXED:
            with open(os.path.join(ROOT, rel.replace("/", os.sep)), "rb") as f:
                data = f.read()
            if rel.endswith((".sh", ".awk", "update-binary")) and b"\r\n" in data:
                raise SystemExit("CRLF in %s - module would fail to run" % rel)
            mode = 0o755 if rel in EXEC else 0o644
            zi = zipfile.ZipInfo(rel, date_time=(2026, 1, 1, 0, 0, 0))
            zi.external_attr = stat.S_IMODE(mode) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED if rel.endswith((".sh", ".prop", ".html", ".xml", ".bin", ".txt", ".sha", "update-binary")) else zipfile.ZIP_STORED
            z.writestr(zi, data)
    print("BUILT", out, os.path.getsize(out), "bytes,", len(FIXED), "entries, version=%s (%d)" % (ver, code))


if __name__ == "__main__":
    main()
