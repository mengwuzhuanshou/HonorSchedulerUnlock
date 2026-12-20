# -*- coding: utf-8 -*-
"""系统修复 hook 构建配置（HonorSchedulerUnlock 内置，随 esim_fix / para_reboot_fix / ota_check_fix / fingerprint_vibrate 开关交付）。"""
MODULE = {
    "package": "com.tamer.esimfix",
    "version_name": "1.9.0",
    "version_code": 12,
    "app_label": u"系统修复 Hook (HonorSchedulerUnlock)",
    "xposed_description": u"HonorSchedulerUnlock 内置系统修复：① 去除荣耀 eSIM 下载/激活的电子围栏（com.hihonor.esimservice 的 checkLocationAndOperator 恒放行，随 esim_fix）；② 去除参数版本冷更新完成后的 20 秒自动重启倒计时（PARA_IS_FROM_DIALOG_UPDATE 读取恒 false，冷更新只发手动重启通知），并拦截 OTA/夜间升级/VAB 完成后的自动重启（kh.p 的 auto/nightupdate 来源与 z6.a/a7.a 热安装收尾流程，125 另拦截 w6.e.B 热补丁安装完成倒计时弹窗，不再弹窗也不自动重启），手动重启、回滚与恢复模式重启不受影响（随 para_reboot_fix）；③ 去除 OTA 增量包下载完成后的系统校验（r9.w1 的 x2/b7/h0/q8/K5/X4/n4/e6/f6 固定为通过/增量包，r9.g3.c 与 lb.j0 的 w/o/l 副本一并旁路，并适配 125 版 HnOUC 的混淆重排（PayCenter 逻辑 r9.i3.c / lb.i0.c，PhoneUtil.checkVerifyFailByOVMODE 改名 lb.j0.x，另带同签名扫描与 Settings.Secure/SystemPropertiesEx 平台锚点兜底）；并适配 OS10 127 的另一套未混淆 HnOUC 锚点（util.p1 的 A2/j7/Z/v8/Z5/i5/v4/t6/u6/s8、basemodule.utils.a0 的 w/p/m、util.c3.c 与 basemodule.utils.y.c、vab.util.o.E、install.manager.a.m、install.reboot.a.a、adapter.f.a、install.d.B），同时适配 OS10 160 旧版 HnOUC 未混淆类名（com.hihonor.android.hnouc.util.q1 的 E2/r7/d0/F8/c6/l5/y4/y6/z6/C8、basemodule.utils.f0 的 w/p/m、d3.c 与 basemodule.utils.d0.c、para.utils.a.f、adapter.f.a、vab.util.o.D/F、install.manager.a.m、install.reboot.a.a、install.e.B），以及 OS10 160 HnESIMService 的 defpackage.a.e(String) 电子围栏入口；并适配 OS10 170 的另一套未混淆 HnOUC 锚点（util.y1 的 J2/D7/j0/U8/i6/q5/D4/E6/F6/R8、basemodule.utils.k0 的 w/p/m、util.k3.c/basemodule.utils.i0.c、vab.util.q 的 E/G），随 ota_check_fix / esim_fix / para_reboot_fix）；④ 指纹解锁成功短震动（com.android.systemui 的 KeyguardUpdateMonitor.onFingerprintAuthenticated 返回后震 20ms，受 fingerprint_vibrate 开关控制；系统原生只有解锁失败震动，无解锁成功震动）；⑤ 解锁动画满频信号（com.android.systemui 的 KeyguardUpdateMonitor.dispatchKeyguardGoingAway / dispatchKeyguardDismissAnimationFinished 打 HSU_UNLOCK_GOING_AWAY / HSU_UNLOCK_DISMISS_FINISHED 日志标记，供守护进程 unlock_boost 事件驱动满频）。",
    "xposed_scope": "com.hihonor.esimservice\ncom.hihonor.ouc\ncom.android.systemui",
    "dist_name": "esimfix-v%s.apk",
    "libxposed": True,
    "xposed_entry": "com.tamer.esimfix.MainHook",
}
