package com.tamer.esimfix;

import android.util.Log;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.util.concurrent.atomic.AtomicBoolean;

import io.github.libxposed.api.XposedInterface;
import io.github.libxposed.api.XposedModule;
import io.github.libxposed.api.XposedModuleInterface;

/**
 * HonorSchedulerUnlock 内置的 libxposed 修复 Hook，一套 APK 服务三个系统 App：
 *
 * 1) com.hihonor.esimservice —— eSIM 电子围栏去除（随 esim_fix 开关）
 *   defpackage.e#checkLocationAndOperator(String) 是整条 eSIM 栈里唯一的位置门。
 *   它只被两处消费：
 *     - HnEuiccServiceImpl#onDownloadSubscription:863（下载/激活流，checkResult!=0 即 290 拦截）
 *     - EsimServiceProvider#is_allowd_to_download:42（Manager DownloadSwitchFragment 查询）
 *   内部 getCurrentArea() 经 HiGeo binder(com.hihonor.lbs tx85) 拿 GPS 落 china.geojson
 *   多边形的 CN/非CN 判定：外置外国 profile（profileMcc!=460、非中国运营商）必须 area==1
 *   （海外）才返回 0 放行；area==0(CN) 返回 1 拦截。本 hook 恒 0（放行）。
 *
 * 2) com.hihonor.ouc —— 参数更新与 OTA 完成的自动重启去除（随 para_reboot_fix 开关）
 *   a) 参数版本冷更新（HnOUC 18.0.4.115 反编译坐实）：
 *      冷参数安装完成 → l8.b#g("Cold Install Success")
 *        → 读 r8.a#e() = SharedPreferences "PARA_IS_FROM_DIALOG_UPDATE"
 *        → true：a8.e CountdownDialog 20 秒倒计时 → a5.f.a → PowerManager.reboot("ota")
 *        → false：只发一条 RESTART 通知，由用户自己决定何时重启
 *      该 pref 是粘性的（任一手动弹窗/列表/通知动作把它置 true，之后自动下载安装也会
 *      继承 true），所以这里把 r8.a#e() 短路成 false，让 ColdResult 永远走通知分支。
 *   b) OTA / VAB 安装完成后的自动重启：
 *      所有自动重启最终都落到 a5.f.a(Context) -> PowerManager.reboot("ota")，但手动
 *      重启按钮也走同一函数，所以不能一刀切。这里在自动流程入口挂 ThreadLocal 护栏：
 *        - kh.p.C(String)：来源 "auto"（w6.e VAB 倒计时超时、TV 倒计时）与
 *          "nightupdate"（fh.e 夜间升级）由 HnOUC 自己写成自动重启；仅对这些来源拦截。
 *        - z6.a.m()（ManualUpgradeManager#handleVabReboot）：热安装完成后的 VAB
 *          收尾流程；其中强制升级分支会误传 "manul"，在护栏内由 kh.p.E 拦截。
 *        - a7.a.a()（DirectReboot）：热安装完成后的直接重启流程。
 *      护栏内只在 a5.f.a 处跳过 reboot：kh.p.C（auto/nightupdate）与 a7.a.a 的
 *      状态更新/清理照常跑完；z6.a.m 锁定分支误传的 "manul" 无法安全区分其后续
 *      异步与用户手动 manul，故在 kh.p.E 处直接拦截该次调用（不进入重启链）。
 *      用户手动点击「立即重启 / 稍后」、通知栏「立即重启」、手动重启按钮、回滚等
 *      不带护栏的路径完全放行。恢复模式重启 a5.f.c(Context)（a7.f RecoveryReboot）
 *      不动，避免影响需要进 recovery 安装的固件流程。
 *
 * 3) com.android.systemui —— 指纹解锁成功短震动（随 fingerprint_vibrate 开关）
 *   MagicOS 11 SystemUI 原生只有解锁失败震动（KeyguardUpdateMonitor 的
 *   setFingerUnlockFailHwVibrator，受 secure 设置 fingerprint_failure_vibrating_reminder_db
 *   控制），成功路径没有任何震动。本 hook 在
 *   KeyguardUpdateMonitor#onFingerprintAuthenticated(int,int) 返回后触发一次 20ms 单发震动
 *   （VibratorManager#getDefaultVibrator + VibrationEffect.createOneShot，旧 vibrator 服务兜底），
 *   每次解锁时读取 persist.sys.hsu_fp_vibrate 决定是否震动（面板开关由守护进程同步，
 *   无需重启 SystemUI）。震动全程反射、异常静默，绝不影响宿主解锁流程。
 *
 * 混淆名 "e"/"r8.a"/"kh.p"/"z6.a"/"a7.a"/"a5.f" 是按当前固件构建钉死的；若固件版本漂移，
 * 各 hook 会独立打 ERROR 日志暴露，不会静默失效，也不会互相阻断安装。
 * 125 版 HnOUC 中 r9.g3.c 与 lb.j0.w 发生漂移（r9.g3 变成 ParseUtils，PayCenter 逻辑搬到
 * r9.i3.c / lb.i0.c，lb.j0.w 改名为 x），已加 125 精确目标与同签名扫描/平台 API 锚点兜底
 * （见 installOtaCheckHooks / installPayRootFallback / recoverPhoneUtilW）。
 */
public class MainHook extends XposedModule {
    private static final String TAG = "EsimFix";

    private static final String ESIM_PKG = "com.hihonor.esimservice";
    private static final String ESIM_CLS = "e";
    private static final String ESIM_METHOD = "checkLocationAndOperator";
    // OS10 160 (HnESIMService 1.9MB) 使用默认包类 a#e(String) 做同一位置门，返回 int 0=放行
    private static final String ESIM_OS10_CLS = "a";
    private static final String ESIM_OS10_METHOD = "e";

    private static final String SYSTEMUI_PKG = "com.android.systemui";
    private static final String KUM_CLS = "com.android.keyguard.KeyguardUpdateMonitor";
    private static final String KUM_FP_AUTH = "onFingerprintAuthenticated";
    // v2.7.0 unlock animation boost signals: KeyguardUpdateMonitor broadcasts
    // going-away when keyguard starts dismissing (any unlock method) and
    // dismiss-animation-finished when the transition ends.
    private static final String KUM_GOING_AWAY = "dispatchKeyguardGoingAway";
    private static final String KUM_DISMISS_DONE = "dispatchKeyguardDismissAnimationFinished";
    private static final String UNLOCK_MARK_GOING = "HSU_UNLOCK_GOING_AWAY";
    private static final String UNLOCK_MARK_DONE = "HSU_UNLOCK_DISMISS_FINISHED";
    // 指纹解锁成功震动的运行开关：守护进程按 conf fingerprint_vibrate 写入该属性，
    // hook 每次解锁时读取（未设置按默认开）。
    private static final String FP_VIB_PROP = "persist.sys.hsu_fp_vibrate";
    private static final int FP_VIB_MS = 20;

    private static final String OUC_PKG = "com.hihonor.ouc";
    private static final String OUC_PREF_CLS = "r8.a";
    private static final String OUC_PREF_METHOD = "e";

    private static final String OUC_REBOOT_CLS = "kh.p";
    private static final String OUC_REBOOT_C = "C";
    private static final String OUC_REBOOT_E = "E";
    private static final String OUC_POWER_CLS = "a5.f";
    private static final String OUC_POWER_METHOD = "a";
    private static final String OUC_MANUAL_CLS = "z6.a";
    private static final String OUC_MANUAL_VAB_METHOD = "m";
    private static final String OUC_DIRECT_CLS = "a7.a";
    private static final String OUC_DIRECT_METHOD = "a";
    // 125 热补丁/冷补丁安装完成后的“软件更新…N 秒后重启”倒计时弹窗（InstallUtils）
    private static final String OUC_COUNTDOWN_CLS = "w6.e";
    private static final String OUC_COUNTDOWN_METHOD = "B";

    // OS10 160（10.0.0.160）HnOUC 类名未混淆、部分方法名与 OS11 不同，以下为对应锚点：
    private static final String OUC10_PREF_CLS = "com.hihonor.android.hnouc.para.utils.a"; // f() = PARA_IS_FROM_DIALOG_UPDATE
    private static final String OUC10_POWER_CLS = "com.hihonor.android.hnouc.adapter.f";   // a(Context) = PowerHelper
    private static final String OUC10_REBOOT_CLS = "com.hihonor.hnouc.vab.util.o";         // D/F(String) = OucUtility 重启入口
    private static final String OUC10_MANUAL_CLS = "com.hihonor.android.hnouc.install.manager.a"; // m() = handleVabReboot
    private static final String OUC10_DIRECT_CLS = "com.hihonor.android.hnouc.install.reboot.a";  // a() = DirectReboot
    private static final String OUC10_COUNTDOWN_CLS = "com.hihonor.android.hnouc.install.e";      // B() = 倒计时弹窗
    private static final String OUC10_CHECK_CLS = "com.hihonor.android.hnouc.util.q1";     // 校验工具类
    private static final String OUC10_PAY_CLS = "com.hihonor.android.hnouc.util.d3";       // PayCenterUtils
    private static final String OUC10_PAY_UPD_CLS = "com.hihonor.basemodule.utils.d0";     // HnUpdateService PayCenter 副本
    private static final String OUC10_PHONE_UTIL_CLS = "com.hihonor.basemodule.utils.f0";  // HnUpdateService PhoneUtil
    // OS10 170（10.0.0.170）HnOUC 同为未混淆类名，但校验/重启辅助类又换了一批名字
    private static final String OUC10_170_CHECK_CLS = "com.hihonor.android.hnouc.util.y1";
    private static final String OUC10_170_PHONE_UTIL_CLS = "com.hihonor.basemodule.utils.k0";
    private static final String OUC10_170_PAY_CLS = "com.hihonor.android.hnouc.util.k3";
    private static final String OUC10_170_PAY_UPD_CLS = "com.hihonor.basemodule.utils.i0";
    private static final String OUC10_170_REBOOT_CLS = "com.hihonor.hnouc.vab.util.q";
    // OS10 127（10.0.0.127）HnOUC 未混淆类名，校验/重启辅助类名又与 160/170 不同
    private static final String OUC10_127_CHECK_CLS = "com.hihonor.android.hnouc.util.p1";
    private static final String OUC10_127_PHONE_UTIL_CLS = "com.hihonor.basemodule.utils.a0";
    private static final String OUC10_127_PAY_CLS = "com.hihonor.android.hnouc.util.c3";
    private static final String OUC10_127_PAY_UPD_CLS = "com.hihonor.basemodule.utils.y";
    private static final String OUC10_127_REBOOT_CLS = "com.hihonor.hnouc.vab.util.o";
    private static final String OUC10_127_COUNTDOWN_CLS = "com.hihonor.android.hnouc.install.d";

    // OTA 下载完成后的系统校验旁路（HnOUC 18.0.4.115）
    private static final String OUC_CHECK_CLS = "r9.w1";
    private static final String OUC_PAY_CLS = "r9.g3";          // 117: PayCenterUtils
    private static final String OUC_PAY_125_CLS = "r9.i3";      // 125: PayCenterUtils (HnOUC)；r9.g3 已重排成 ParseUtils
    private static final String OUC_PAY_UPD_CLS = "lb.i0";      // 125: isRootedByUserForPay 的 HnUpdateService 副本
    private static final String OUC_PHONE_UTIL_CLS = "lb.j0";   // 117: w(String)；125: x(String)
    // 125 兼容兜底锚点：SystemPropertiesEx / Settings.Secure 是平台稳定 API，
    // r9.g3.c() 在 11.0.0.117 里用它们读 root.status 与 trustspace 开关。
    private static final String SETTINGS_SECURE_CLS = "android.provider.Settings$Secure";
    private static final String CONTENT_RESOLVER_CLS = "android.content.ContentResolver";
    private static final String SYSPROP_EX_CLS = "com.hihonor.android.os.SystemPropertiesEx";
    private static final String TRUSTSPACE_KEY = "is_trustspace_enabled";
    private static final String ROOT_STATUS_PROP = "persist.sys.root.status";

    private final AtomicBoolean installed = new AtomicBoolean(false);
    private final AtomicBoolean firedEsimProbe = new AtomicBoolean(false);
    private final AtomicBoolean firedOucProbe = new AtomicBoolean(false);
    private final AtomicBoolean firedFpVib = new AtomicBoolean(false);
    private final AtomicBoolean loggedFpVibNone = new AtomicBoolean(false);
    private final AtomicBoolean fpVibPropErrorLogged = new AtomicBoolean(false);
    // true = 当前线程处于 HnOUC 自动重启流程里，a5.f.a(Context) 只跳过 reboot
    private final ThreadLocal<Boolean> otaAutoFlow = new ThreadLocal<>();
    private volatile String processName = "unknown";

    public MainHook() {
    }

    @Override
    public void onModuleLoaded(XposedModuleInterface.ModuleLoadedParam param) {
        this.processName = param.getProcessName();
        log(Log.INFO, TAG, "module loaded: process=" + processName
                + " framework=" + getFrameworkName() + " api=" + getApiVersion());
    }

    @Override
    public void onPackageReady(XposedModuleInterface.PackageReadyParam param) {
        try {
            String pkg = param.getPackageName();
            if (ESIM_PKG.equals(pkg)) {
                installEsimHook(param);
            } else if (OUC_PKG.equals(pkg)) {
                installOucHooks(param);
            } else if (SYSTEMUI_PKG.equals(pkg)) {
                installSystemUiHooks(param);
            }
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "onPackageReady crashed", t);
        }
    }

    private void installSystemUiHooks(XposedModuleInterface.PackageReadyParam param) {
        if (!installed.compareAndSet(false, true)) {
            return;
        }
        installFingerprintVibrateHook(param.getClassLoader());
        installUnlockSignalHooks(param.getClassLoader());
    }

    /**
     * 解锁动画满频信号（unlock_boost，v2.7.0）：只往 logcat 打一行固定标记，由守护进程
     * 的 logcat watcher 转成三簇满频窗口。锚点：
     *   KeyguardUpdateMonitor#dispatchKeyguardGoingAway(boolean) —— 任意解锁方式开始收起锁屏时
     *   KeyguardUpdateMonitor#dispatchKeyguardDismissAnimationFinished() —— 解锁动画结束
     * 不改变宿主行为；方法缺失只打 WARN 不影响其它 hook。
     */
    private void installUnlockSignalHooks(ClassLoader cl) {
        Class<?> cls;
        try {
            cls = cl.loadClass(KUM_CLS);
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "target class '" + KUM_CLS + "' not found in "
                    + SYSTEMUI_PKG + " - unlock animation boost signal NOT installed", t);
            return;
        }
        hookKumSignal(cls, KUM_GOING_AWAY, new Class<?>[]{boolean.class}, UNLOCK_MARK_GOING);
        hookKumSignal(cls, KUM_DISMISS_DONE, new Class<?>[0], UNLOCK_MARK_DONE);
    }

    private void hookKumSignal(Class<?> cls, String methodName, Class<?>[] params, final String marker) {
        Method m;
        try {
            m = cls.getDeclaredMethod(methodName, params);
        } catch (Throwable t) {
            log(Log.WARN, TAG, "method " + methodName + " not found on " + KUM_CLS
                    + " - unlock signal " + marker + " skipped", t);
            return;
        }
        try {
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            try {
                                Log.i(TAG, marker);
                            } catch (Throwable ignored) {
                            }
                            return chain.proceed();
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + SYSTEMUI_PKG + "/" + KUM_CLS + "."
                    + methodName + " -> log " + marker + " (process=" + processName + ")");
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "install unlock signal hook failed: " + methodName, t);
        }
    }

    /**
     * 指纹解锁成功短震动。锚点：
     * com.android.keyguard.KeyguardUpdateMonitor#onFingerprintAuthenticated(int,int)，
     * 仅在指纹校验成功回调里执行（失败/错误走 onAuthenticationFailed/Error，不经过这里）。
     * 先 chain.proceed() 放行系统解锁流程，返回后再震动；震动失败只记日志，不影响解锁。
     */
    private void installFingerprintVibrateHook(ClassLoader cl) {
        Class<?> cls;
        try {
            cls = cl.loadClass(KUM_CLS);
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "target class '" + KUM_CLS + "' not found in "
                    + SYSTEMUI_PKG + " - fingerprint unlock vibration NOT installed", t);
            return;
        }
        Method m;
        try {
            m = cls.getDeclaredMethod(KUM_FP_AUTH, int.class, int.class);
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "method " + KUM_FP_AUTH + "(int,int) not found on "
                    + KUM_CLS + " - fingerprint unlock vibration NOT installed", t);
            return;
        }
        hook(m).setPriority(Integer.MAX_VALUE)
                .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                .intercept(new XposedInterface.Hooker() {
                    @Override
                    public Object intercept(XposedInterface.Chain chain) throws Throwable {
                        Object ret = chain.proceed();
                        try {
                            if (fpVibrateEnabled()) {
                                String channel = vibrateFingerprint(chain.getThisObject());
                                if (channel != null) {
                                    if (firedFpVib.compareAndSet(false, true)) {
                                        log(Log.INFO, TAG, "fingerprint unlock vibration fired: "
                                                + FP_VIB_MS + "ms via " + channel
                                                + " (process=" + processName + ")");
                                    }
                                } else if (loggedFpVibNone.compareAndSet(false, true)) {
                                    log(Log.WARN, TAG, "fingerprint unlock vibration skipped: "
                                            + "no vibrator channel available");
                                }
                            }
                        } catch (Throwable t) {
                            log(Log.WARN, TAG, "fingerprint unlock vibration failed "
                                    + "(unlock unaffected)", t);
                        }
                        return ret;
                    }
                });
        log(Log.INFO, TAG, "hook installed: " + SYSTEMUI_PKG + "/" + KUM_CLS + "."
                + KUM_FP_AUTH + "(int,int) -> vibrate " + FP_VIB_MS
                + "ms after success, enabled=" + fpVibrateEnabled()
                + " (" + FP_VIB_PROP + ", process=" + processName + ")");
    }

    private boolean fpVibrateEnabled() {
        try {
            Class<?> sp = Class.forName("android.os.SystemProperties");
            Method get = sp.getMethod("get", String.class, String.class);
            Object v = get.invoke(null, FP_VIB_PROP, "1");
            return !"0".equals(v);
        } catch (Throwable t) {
            if (fpVibPropErrorLogged.compareAndSet(false, true)) {
                log(Log.WARN, TAG, "read " + FP_VIB_PROP + " failed, defaulting to enabled", t);
            }
            return true;
        }
    }

    /** 从 KeyguardUpdateMonitor 实例取 mContext，触发一次 20ms 短震动；返回实际通道。 */
    private static String vibrateFingerprint(Object kumInstance) {
        if (kumInstance == null) return null;
        Object ctx = getObjectField(kumInstance, "mContext");
        if (ctx == null) return null;
        // 首选：VibratorManager -> default Vibrator + VibrationEffect（API 31+）
        try {
            Object vmgr = callGetService(ctx, "vibrator_manager");
            if (vmgr != null) {
                Object vibrator = callMethod(vmgr, "getDefaultVibrator");
                if (vibrator != null && oneShot(vibrator, FP_VIB_MS)) {
                    return "vibrator_manager";
                }
            }
        } catch (Throwable ignored) {
        }
        // 兜底：旧 Vibrator 服务 + 已废弃 pattern 接口
        try {
            Object vibrator = callGetService(ctx, "vibrator");
            if (vibrator != null) {
                Method hasVibrator = vibrator.getClass().getMethod("hasVibrator");
                Object ok = hasVibrator.invoke(vibrator);
                if (Boolean.TRUE.equals(ok)) {
                    Method v = vibrator.getClass().getMethod(
                            "vibrate", long[].class, int.class);
                    v.invoke(vibrator, new long[]{0, (long) FP_VIB_MS}, new int[]{-1});
                    return "vibrator(pattern)";
                }
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    /** VibrationEffect.createOneShot(ms, DEFAULT_AMPLITUDE=-1) 并 vibrator.vibrate(effect)。 */
    private static boolean oneShot(Object vibrator, int ms) throws Throwable {
        Class<?> effectCls = Class.forName("android.os.VibrationEffect");
        Method create = effectCls.getMethod("createOneShot", long.class, int.class);
        Object effect = create.invoke(null, (long) ms, -1);
        Method hasVibrator = vibrator.getClass().getMethod("hasVibrator");
        Object ok = hasVibrator.invoke(vibrator);
        if (!Boolean.TRUE.equals(ok)) return false;
        Method v = vibrator.getClass().getMethod("vibrate", effectCls);
        v.invoke(vibrator, effect);
        return true;
    }

    private static Object callGetService(Object ctx, String name) {
        try {
            Method m = ctx.getClass().getMethod("getSystemService", String.class);
            return m.invoke(ctx, name);
        } catch (Throwable t) {
            return null;
        }
    }

    private static Object callMethod(Object target, String name) {
        try {
            Method m = target.getClass().getMethod(name);
            return m.invoke(target);
        } catch (Throwable t) {
            return null;
        }
    }

    private static Object getObjectField(Object obj, String name) {
        for (Class<?> c = obj.getClass(); c != null; c = c.getSuperclass()) {
            try {
                Field f = c.getDeclaredField(name);
                f.setAccessible(true);
                return f.get(obj);
            } catch (NoSuchFieldException ignored) {
            } catch (Throwable t) {
                return null;
            }
        }
        return null;
    }

    private void installEsimHook(XposedModuleInterface.PackageReadyParam param) {
        if (!installed.compareAndSet(false, true)) {
            return;
        }
        ClassLoader cl = param.getClassLoader();
        // OS11: defpackage.e#checkLocationAndOperator(String)
        if (tryInstallEsimHook(cl, ESIM_CLS, ESIM_METHOD)) {
            return;
        }
        // OS10 160: HnESIMService 1.9MB old implementation, same location gate at defpackage.a#e(String)
        log(Log.INFO, TAG, "esim target " + ESIM_CLS + "." + ESIM_METHOD
                + " absent, trying OS10 160 anchor " + ESIM_OS10_CLS + "." + ESIM_OS10_METHOD);
        if (tryInstallEsimHook(cl, ESIM_OS10_CLS, ESIM_OS10_METHOD)) {
            return;
        }
        log(Log.ERROR, TAG, "target class '" + ESIM_CLS + "'/'" + ESIM_OS10_CLS
                + "' or method not found in " + ESIM_PKG + " (obfuscation drift?) - geofence NOT bypassed");
    }

    private boolean tryInstallEsimHook(ClassLoader cl, final String clsName, final String methodName) {
        Method m;
        try {
            Class<?> cls = cl.loadClass(clsName);
            m = cls.getDeclaredMethod(methodName, String.class);
        } catch (Throwable t) {
            return false;
        }
        if (m.getReturnType() != Integer.TYPE) {
            log(Log.WARN, TAG, "method " + clsName + "." + methodName
                    + "(String) is not int - geofence hook skipped");
            return false;
        }
        hook(m).setPriority(Integer.MAX_VALUE)
                .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                .intercept(new XposedInterface.Hooker() {
                    @Override
                    public Object intercept(XposedInterface.Chain chain) throws Throwable {
                        if (firedEsimProbe.compareAndSet(false, true)) {
                            Object name = null;
                            try {
                                name = chain.getArg(0);
                            } catch (Throwable ignored) {
                            }
                            log(Log.INFO, TAG, "geofence bypass fired: "
                                    + clsName + "." + methodName + "(" + name + ") -> 0");
                        }
                        // Always 0 = allow download/activation without reading location.
                        return Integer.valueOf(0);
                    }
                });
        log(Log.INFO, TAG, "hook installed: " + ESIM_PKG + "/" + clsName
                + "." + methodName + " -> 0 (process=" + processName + ")");
        return true;
    }

    private void installOucHooks(XposedModuleInterface.PackageReadyParam param) {
        if (!installed.compareAndSet(false, true)) {
            return;
        }
        ClassLoader cl = param.getClassLoader();
        installParaRebootHook(cl);
        if (classExists(cl, OUC_CHECK_CLS)) {
            installOtaAutoRebootHooks(cl);
            installOtaCheckHooks(cl);
        } else if (methodExists(cl, OUC10_CHECK_CLS, "E2", new Class<?>[0])
                && methodExists(cl, OUC10_CHECK_CLS, "F8", new Class<?>[]{String.class})) {
            log(Log.INFO, TAG, "OS11 HnOUC classes (r9.w1) absent, using OS10 160 anchors");
            installOtaAutoRebootHooksOs10(cl);
            installOtaCheckHooksOs10(cl);
        } else if (methodExists(cl, OUC10_170_CHECK_CLS, "J2", new Class<?>[0])
                && methodExists(cl, OUC10_170_CHECK_CLS, "U8", new Class<?>[]{String.class})) {
            log(Log.INFO, TAG, "OS11/OS10.160 HnOUC classes absent, using OS10 170 anchors");
            installOtaAutoRebootHooksOs10_170(cl);
            installOtaCheckHooksOs10_170(cl);
        } else if (methodExists(cl, OUC10_127_CHECK_CLS, "A2", new Class<?>[0])
                && methodExists(cl, OUC10_127_CHECK_CLS, "v8", new Class<?>[]{String.class})) {
            log(Log.INFO, TAG, "OS11/OS10.160/OS10.170 HnOUC classes absent, using OS10 127 anchors");
            installOtaAutoRebootHooksOs10_127(cl);
            installOtaCheckHooksOs10_127(cl);
        } else {
            log(Log.ERROR, TAG, "unrecognized HnOUC hook family (no r9.w1 / util.q1 E2+F8 / util.y1 J2+U8) - "
                    + "ota check & auto-restart guards NOT installed");
        }
    }

    /**
     * OTA 下载完成后的系统校验旁路。HnOUC 用 r9.w1 里的静态判定决定包类型
     * (incremental "upgrade" vs full "recovery") 以及上报的 DependCheckInfo 各项
     * VerifySuccess 标志；lb.j0 是 HnUpdateService 侧的重复实现，r9.g3.c() 是
     * PayCenter/trustspace 的 root 判定。逐方法独立 hook/独立打日志，固件漂移
     * 只会让对应项失败并打 ERROR，不会影响其它 hook 或模块安装。
     */
    private void installOtaCheckHooks(ClassLoader cl) {
        // x2(): 包类型判定，直接固定为增量包类型 "upgrade"
        hookConst(cl, OUC_CHECK_CLS, "x2", new Class<?>[0], "upgrade",
                "getPackageTypeForChecking -> upgrade (incremental)");
        // b7(boolean,boolean): 增量包就绪判定（OVMODE 校验失败/root/verity/data cust）
        hookConst(cl, OUC_CHECK_CLS, "b7", new Class<?>[]{Boolean.TYPE, Boolean.TYPE}, Boolean.TRUE,
                "readyToUpgradeIncrementPackage -> true");
        // h0(): !e6() || q8(OVMODE) || q8(CUST) || q8(PRELOAD)
        hookConst(cl, OUC_CHECK_CLS, "h0", new Class<?>[0], Boolean.FALSE,
                "isVerifyFailByOVMODE -> false");
        // q8(String): ^verify_fail 判定（UPDATE/CUST/PRELOAD_OVMODE_STATE）
        hookConst(cl, OUC_CHECK_CLS, "q8", new Class<?>[]{String.class}, Boolean.FALSE,
                "checkVerifyFailByOVMODE -> false");
        // K5(): honor.check_root.hotapermit=="risk" 判定
        hookConst(cl, OUC_CHECK_CLS, "K5", new Class<?>[0], Boolean.FALSE,
                "isRootedByUser -> false");
        // X4(): /cache/recovery/last_hash_check 的 HWINIT_HASH_CHECK_FAIL 判定
        hookConst(cl, OUC_CHECK_CLS, "X4", new Class<?>[0], Boolean.FALSE,
                "isHwinitHashCheckFail -> false");
        // n4(): data cust/preload/base 目录是否需更新（DependCheckInfo.isDataVerifySuccess）
        hookConst(cl, OUC_CHECK_CLS, "n4", new Class<?>[0], Boolean.FALSE,
                "isDataNeedToUpdate -> false");
        // e6(): ro.boot.veritymode 是否 enforcing
        hookConst(cl, OUC_CHECK_CLS, "e6", new Class<?>[0], Boolean.TRUE,
                "isVeritySuccess -> true");
        // f6(): ro.boot.veritymode 是否 != not_support
        hookConst(cl, OUC_CHECK_CLS, "f6", new Class<?>[0], Boolean.TRUE,
                "isVeritySupport -> true");
        // g3.c(): trustspace + persist.sys.root.status + PayCenter 安装判定。
        // 117 在 r9.g3.c；125 混淆重排后 r9.g3 变成 ParseUtils，原逻辑搬到 r9.i3.c（HnOUC）
        // 与 lb.i0.c（HnUpdateService 副本，由 gk.f0 调用）。逐项尝试，全缺才走兜底。
        boolean pay117 = hookConstQuiet(cl, OUC_PAY_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "isRootedByUserForPay (117) -> false");
        boolean pay125 = hookConstQuiet(cl, OUC_PAY_125_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "isRootedByUserForPay (125 HnOUC) -> false");
        boolean payUpd = hookConstQuiet(cl, OUC_PAY_UPD_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "isRootedByUserForPay (125 HnUpdateService) -> false");
        if (!pay117 && !pay125 && !payUpd) {
            installPayRootFallback(cl);
        }
        // lb.j0: HnUpdateService 侧独立副本（w/x 判 ^verify_fail，o 判 HWINIT_HASH_CHECK_FAIL，l 判 data cust）
        boolean w117 = hookConstQuiet(cl, OUC_PHONE_UTIL_CLS, "w", new Class<?>[]{String.class}, Boolean.FALSE,
                "PhoneUtil.checkVerifyFailByOVMODE (117) -> false");
        boolean w125 = hookConstQuiet(cl, OUC_PHONE_UTIL_CLS, "x", new Class<?>[]{String.class}, Boolean.FALSE,
                "PhoneUtil.checkVerifyFailByOVMODE (125) -> false");
        if (!w117 && !w125) {
            recoverPhoneUtilW(cl);
        }
        hookConst(cl, OUC_PHONE_UTIL_CLS, "o", new Class<?>[0], Boolean.FALSE,
                "PhoneUtil.isHwinitHashCheckFail -> false");
        hookConst(cl, OUC_PHONE_UTIL_CLS, "l", new Class<?>[0], Boolean.FALSE,
                "PhoneUtil.isDataNeedToUpdate -> false");
    }

    /**
     * 125 兜底（r9.g3.c）：先按方法签名在本类里找 public static 无参 boolean（117 中只有 c()），
     * 改名也能挂上；类/方法都不在时钉住它读的两个平台 API，让 isRootedByUserForPay 仍为 false。
     */
    private void installPayRootFallback(ClassLoader cl) {
        try {
            Class<?> cls = cl.loadClass(OUC_PAY_CLS);
            int n = hookStaticConstBySignature(cls, new Class<?>[0], Boolean.TYPE, Boolean.FALSE,
                    "isRootedByUserForPay -> false (125 signature fallback)");
            if (n > 0) {
                log(Log.INFO, TAG, "hook recovered: " + OUC_PAY_CLS
                        + " root-pay check bypassed via signature fallback (" + n + " method)");
                return;
            }
        } catch (Throwable ignored) {
        }
        boolean trust = hookSettingsSecureInt(cl, TRUSTSPACE_KEY);
        boolean prop = hookSystemPropertiesGet(cl, ROOT_STATUS_PROP);
        if (trust || prop) {
            // c() = e(trustspace) && d(root.status) && b(PayCenter安装)，断任一环即为 false。
            log(Log.INFO, TAG, "hook recovered: isRootedByUserForPay bypassed via anchor hooks ("
                    + SETTINGS_SECURE_CLS + ".getInt[" + TRUSTSPACE_KEY + "]=" + trust + ", "
                    + SYSPROP_EX_CLS + ".get[" + ROOT_STATUS_PROP + "]=" + prop + ")");
        } else {
            log(Log.ERROR, TAG, "hook failed: isRootedByUserForPay NOT bypassed "
                    + "(no signature fallback and no anchor hook available)");
        }
    }

    /**
     * 125 兜底（lb.j0.w）：同签名扫描 public static boolean(String)。125 上 o()/l() 仍在而 w 缺失，
     * 若扫描不到则大概率是重复实现被移除，活跃 OVMODE 校验由已 hook 成功的 r9.w1.q8 覆盖。
     */
    private void recoverPhoneUtilW(ClassLoader cl) {
        try {
            Class<?> cls = cl.loadClass(OUC_PHONE_UTIL_CLS);
            int n = hookStaticConstBySignature(cls, new Class<?>[]{String.class}, Boolean.TYPE,
                    Boolean.FALSE, "PhoneUtil.checkVerifyFailByOVMODE -> false (125 signature fallback)");
            if (n > 0) {
                log(Log.INFO, TAG, "hook recovered: " + OUC_PHONE_UTIL_CLS
                        + " OVMODE check bypassed via signature fallback (" + n + " method)");
            } else {
                log(Log.WARN, TAG, "hook degraded: " + OUC_PHONE_UTIL_CLS
                        + " has no public static boolean(String) on this build; duplicate OVMODE check"
                        + " likely removed, active check covered by " + OUC_CHECK_CLS + ".q8");
            }
        } catch (Throwable t) {
            log(Log.WARN, TAG, "hook degraded: " + OUC_PHONE_UTIL_CLS
                    + " not loadable; active OVMODE check covered by " + OUC_CHECK_CLS + ".q8", t);
        }
    }

    /** 扫描并 hook 所有匹配签名的 public static 方法，使其恒返回 retVal；返回命中个数。 */
    private int hookStaticConstBySignature(Class<?> cls, Class<?>[] params, Class<?> retType,
                                           final Object retVal, String desc) {
        int n = 0;
        Method[] methods;
        try {
            methods = cls.getDeclaredMethods();
        } catch (Throwable t) {
            log(Log.WARN, TAG, "signature scan failed on " + cls.getName(), t);
            return 0;
        }
        for (Method m : methods) {
            int mod = m.getModifiers();
            if (!Modifier.isStatic(mod) || !Modifier.isPublic(mod)
                    || m.isSynthetic() || m.isBridge()) {
                continue;
            }
            if (m.getReturnType() != retType) {
                continue;
            }
            Class<?>[] ps = m.getParameterTypes();
            if (ps.length != params.length) {
                continue;
            }
            boolean match = true;
            for (int i = 0; i < ps.length; i++) {
                if (ps[i] != params[i]) {
                    match = false;
                    break;
                }
            }
            if (!match) {
                continue;
            }
            final String tag = cls.getName() + "." + m.getName();
            try {
                final AtomicBoolean first = new AtomicBoolean(false);
                hook(m).setPriority(Integer.MAX_VALUE)
                        .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                        .intercept(new XposedInterface.Hooker() {
                            @Override
                            public Object intercept(XposedInterface.Chain chain) throws Throwable {
                                if (first.compareAndSet(false, true)) {
                                    log(Log.INFO, TAG, "ota check bypass fired: " + tag
                                            + " -> " + retVal + " (" + desc + ")");
                                }
                                return retVal;
                            }
                        });
                log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag + " -> " + retVal
                        + " (" + desc + ", process=" + processName + ")");
                n++;
            } catch (Throwable t) {
                log(Log.ERROR, TAG, "fallback hook failed: " + tag + " - " + desc, t);
            }
        }
        return n;
    }

    /** 在 HnOUC 进程内让 Settings.Secure.getInt(..., key, ...) 对指定 key 恒返回 0。 */
    private boolean hookSettingsSecureInt(ClassLoader cl, final String key) {
        boolean ok = false;
        Class<?> secure;
        Class<?> cr;
        try {
            secure = cl.loadClass(SETTINGS_SECURE_CLS);
            cr = cl.loadClass(CONTENT_RESOLVER_CLS);
        } catch (Throwable t) {
            log(Log.WARN, TAG, "anchor class unavailable: " + SETTINGS_SECURE_CLS, t);
            return false;
        }
        try {
            Method m = secure.getDeclaredMethod("getInt", cr, String.class, int.class);
            hookSecureIntMethod(m, key, "getInt(ContentResolver,String,int)");
            ok = true;
        } catch (Throwable t) {
            log(Log.WARN, TAG, "fallback anchor missing: " + SETTINGS_SECURE_CLS
                    + ".getInt(ContentResolver,String,int)", t);
        }
        try {
            Method m = secure.getDeclaredMethod("getInt", cr, String.class);
            hookSecureIntMethod(m, key, "getInt(ContentResolver,String)");
            ok = true;
        } catch (Throwable ignored) {
        }
        return ok;
    }

    private void hookSecureIntMethod(Method m, final String key, String sig) {
        if (!Modifier.isStatic(m.getModifiers()) || m.getReturnType() != Integer.TYPE) {
            log(Log.WARN, TAG, "fallback anchor skipped: " + SETTINGS_SECURE_CLS + "." + sig
                    + " has unexpected signature");
            return;
        }
        final AtomicBoolean first = new AtomicBoolean(false);
        hook(m).setPriority(Integer.MAX_VALUE)
                .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                .intercept(new XposedInterface.Hooker() {
                    @Override
                    public Object intercept(XposedInterface.Chain chain) throws Throwable {
                        Object k = null;
                        try {
                            k = chain.getArg(1);
                        } catch (Throwable ignored) {
                        }
                        if (key.equals(k)) {
                            if (first.compareAndSet(false, true)) {
                                log(Log.INFO, TAG, "ota check bypass fired: " + SETTINGS_SECURE_CLS
                                        + ".getInt(" + key + ") -> 0 (anchor fallback)");
                            }
                            return Integer.valueOf(0);
                        }
                        return chain.proceed();
                    }
                });
        log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + SETTINGS_SECURE_CLS + "." + sig
                + " [" + key + "] -> 0 (anchor fallback, process=" + processName + ")");
    }

    /** 在 HnOUC 进程内让 SystemPropertiesEx.get(..., prop, ...) 对指定属性恒返回 "0"（ST_STATUS_VALID）。 */
    private boolean hookSystemPropertiesGet(ClassLoader cl, final String prop) {
        boolean ok = false;
        Class<?> cls;
        try {
            cls = cl.loadClass(SYSPROP_EX_CLS);
        } catch (Throwable t) {
            log(Log.WARN, TAG, "anchor class unavailable: " + SYSPROP_EX_CLS, t);
            return false;
        }
        try {
            Method m = cls.getDeclaredMethod("get", String.class);
            if (hookSysPropGetMethod(m, prop, "get(String)")) {
                ok = true;
            }
        } catch (Throwable t) {
            log(Log.WARN, TAG, "fallback anchor missing: " + SYSPROP_EX_CLS + ".get(String)", t);
        }
        try {
            Method m = cls.getDeclaredMethod("get", String.class, String.class);
            if (hookSysPropGetMethod(m, prop, "get(String,String)")) {
                ok = true;
            }
        } catch (Throwable ignored) {
        }
        return ok;
    }

    private boolean hookSysPropGetMethod(Method m, final String prop, String sig) {
        if (!Modifier.isStatic(m.getModifiers()) || m.getReturnType() != String.class) {
            log(Log.WARN, TAG, "fallback anchor skipped: " + SYSPROP_EX_CLS + "." + sig
                    + " has unexpected signature");
            return false;
        }
        final AtomicBoolean first = new AtomicBoolean(false);
        hook(m).setPriority(Integer.MAX_VALUE)
                .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                .intercept(new XposedInterface.Hooker() {
                    @Override
                    public Object intercept(XposedInterface.Chain chain) throws Throwable {
                        Object k = null;
                        try {
                            k = chain.getArg(0);
                        } catch (Throwable ignored) {
                        }
                        if (prop.equals(k)) {
                            if (first.compareAndSet(false, true)) {
                                log(Log.INFO, TAG, "ota check bypass fired: " + SYSPROP_EX_CLS
                                        + "." + sig + "(" + prop + ") -> \"0\" (anchor fallback)");
                            }
                            return "0";
                        }
                        return chain.proceed();
                    }
                });
        log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + SYSPROP_EX_CLS + "." + sig
                + " [" + prop + "] -> \"0\" (anchor fallback, process=" + processName + ")");
        return true;
    }

    private boolean hookConst(ClassLoader cl, String clsName, String method, Class<?>[] params,
                              final Object retVal, String desc) {
        return hookConst(cl, clsName, method, params, retVal, desc, true);
    }

    /** 可缺省目标：旧/新固件只存在其一，缺哪个只打 INFO，不当作失败。 */
    private boolean hookConstQuiet(ClassLoader cl, String clsName, String method, Class<?>[] params,
                                   final Object retVal, String desc) {
        return hookConst(cl, clsName, method, params, retVal, desc, false);
    }

    private boolean hookConst(ClassLoader cl, String clsName, String method, Class<?>[] params,
                              final Object retVal, String desc, boolean loudMiss) {
        final String tag = clsName + "." + method;
        try {
            Class<?> cls = cl.loadClass(clsName);
            Method m = cls.getDeclaredMethod(method, params);
            Class<?> rt = m.getReturnType();
            if (retVal instanceof Boolean) {
                if (rt != Boolean.TYPE) {
                    if (loudMiss) {
                        log(Log.ERROR, TAG, "hook skipped: " + tag + " return type is " + rt.getName()
                                + ", expected boolean - " + desc + " NOT bypassed");
                    } else {
                        log(Log.INFO, TAG, "hook target absent on this build: " + tag
                                + " (return type " + rt.getName() + ", " + desc + ")");
                    }
                    return false;
                }
            } else if (retVal instanceof String) {
                if (rt != String.class) {
                    if (loudMiss) {
                        log(Log.ERROR, TAG, "hook skipped: " + tag + " return type is " + rt.getName()
                                + ", expected String - " + desc + " NOT bypassed");
                    } else {
                        log(Log.INFO, TAG, "hook target absent on this build: " + tag
                                + " (return type " + rt.getName() + ", " + desc + ")");
                    }
                    return false;
                }
            }
            final AtomicBoolean first = new AtomicBoolean(false);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            if (first.compareAndSet(false, true)) {
                                log(Log.INFO, TAG, "ota check bypass fired: " + tag
                                        + " -> " + retVal + " (" + desc + ")");
                            }
                            return retVal;
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag
                    + " -> " + retVal + " (" + desc + ", process=" + processName + ")");
            return true;
        } catch (Throwable t) {
            if (loudMiss) {
                log(Log.ERROR, TAG, "hook failed: " + tag + " - " + desc + " NOT bypassed", t);
            } else {
                log(Log.INFO, TAG, "hook target absent on this build: " + tag + " (" + desc + ")");
            }
            return false;
        }
    }

    private void installParaRebootHook(ClassLoader cl) {
        if (tryInstallParaRebootHook(cl, OUC_PREF_CLS, OUC_PREF_METHOD)) {
            return;
        }
        log(Log.INFO, TAG, "para pref " + OUC_PREF_CLS + "." + OUC_PREF_METHOD
                + " absent, trying OS10 160 anchor " + OUC10_PREF_CLS + ".f");
        if (tryInstallParaRebootHook(cl, OUC10_PREF_CLS, "f")) {
            return;
        }
        log(Log.ERROR, TAG, "target class '" + OUC_PREF_CLS + "'/'" + OUC10_PREF_CLS
                + "' not found in " + OUC_PKG
                + " (HnOUC obfuscation drift?) - parameter auto-restart NOT suppressed");
    }

    private boolean tryInstallParaRebootHook(ClassLoader cl, final String clsName, final String methodName) {
        Method m;
        try {
            Class<?> cls = cl.loadClass(clsName);
            m = cls.getDeclaredMethod(methodName);
        } catch (Throwable t) {
            return false;
        }
        if (m.getReturnType() != Boolean.TYPE) {
            log(Log.WARN, TAG, "method " + clsName + "." + methodName
                    + "() is not boolean - parameter auto-restart NOT suppressed");
            return false;
        }
        hook(m).setPriority(Integer.MAX_VALUE)
                .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                .intercept(new XposedInterface.Hooker() {
                    @Override
                    public Object intercept(XposedInterface.Chain chain) throws Throwable {
                        if (firedOucProbe.compareAndSet(false, true)) {
                            log(Log.INFO, TAG, "para auto-restart suppression fired: "
                                    + OUC_PKG + "/" + clsName + "." + methodName
                                    + "() -> false (cold update falls back to RESTART notification)");
                        }
                        // Always false: ColdResult only posts a RESTART notification.
                        return Boolean.FALSE;
                    }
                });
        log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + clsName
                + "." + methodName + " -> false (cold param auto-restart disabled; process="
                + processName + ")");
        return true;
    }

    private void installOtaAutoRebootHooks(ClassLoader cl) {
        boolean ok = true;

        // 1) a5.f.a(Context) -> PowerManager.reboot("ota")：真正按下重启键的地方。
        try {
            Method m = cl.loadClass(OUC_POWER_CLS).getDeclaredMethod(OUC_POWER_METHOD, android.content.Context.class);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            if (Boolean.TRUE.equals(otaAutoFlow.get())) {
                                log(Log.INFO, TAG, "ota auto-restart suppressed: "
                                        + OUC_POWER_CLS + "." + OUC_POWER_METHOD
                                        + "(Context) skipped PowerManager.reboot(\"ota\")");
                                // 只跳过 reboot；调用方的状态清理已经跑完，手动重启路径不带护栏不受影响。
                                return null;
                            }
                            return chain.proceed();
                        }
                    });
        } catch (Throwable t) {
            ok = false;
            log(Log.ERROR, TAG, "hook failed: " + OUC_POWER_CLS + "." + OUC_POWER_METHOD
                    + "(Context) - ota auto-restart NOT suppressed", t);
        }

        // 2) kh.p.C(String)：自动来源 auto / nightupdate 写成的重启入口。
        try {
            Method m = cl.loadClass(OUC_REBOOT_CLS).getDeclaredMethod(OUC_REBOOT_C, String.class);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            String src = asString(chain.getArg(0));
                            boolean forced = Boolean.TRUE.equals(otaAutoFlow.get());
                            if (!forced && !isAutoSource(src)) {
                                return chain.proceed();
                            }
                            log(Log.INFO, TAG, "ota auto-restart guard: " + OUC_REBOOT_CLS + "."
                                    + OUC_REBOOT_C + "(\"" + src + "\") source="
                                    + (forced ? "completion-flow" : "auto-source"));
                            Boolean prev = otaAutoFlow.get();
                            otaAutoFlow.set(Boolean.TRUE);
                            try {
                                // 继续执行状态清理，仅在内部 a5.f.a 处跳过 reboot。
                                return chain.proceed();
                            } finally {
                                restoreFlow(prev);
                            }
                        }
                    });
        } catch (Throwable t) {
            ok = false;
            log(Log.ERROR, TAG, "hook failed: " + OUC_REBOOT_CLS + "." + OUC_REBOOT_C
                    + "(String) - ota auto-restart NOT suppressed", t);
        }

        // 3) kh.p.E(String)：z6.a.m() 强制升级分支自己误传 "manul"；护栏内整次拦截该调用，
        try {
            Method m = cl.loadClass(OUC_REBOOT_CLS).getDeclaredMethod(OUC_REBOOT_E, String.class);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            String src = asString(chain.getArg(0));
                            if ("manul".equals(src) && Boolean.TRUE.equals(otaAutoFlow.get())) {
                                log(Log.INFO, TAG, "ota auto-restart blocked: " + OUC_REBOOT_CLS + "."
                                        + OUC_REBOOT_E + "(\"manul\") called from auto completion flow");
                                return null;
                            }
                            // 125 的 w6.e 倒计时超时等路径会直接调 kh.p.E("auto")，与 C 一样纳入护栏
                            if (isAutoSource(src)) {
                                log(Log.INFO, TAG, "ota auto-restart guard: " + OUC_REBOOT_CLS + "."
                                        + OUC_REBOOT_E + "(\"" + src + "\") source=auto-source");
                                Boolean prev = otaAutoFlow.get();
                                otaAutoFlow.set(Boolean.TRUE);
                                try {
                                    return chain.proceed();
                                } finally {
                                    restoreFlow(prev);
                                }
                            }
                            return chain.proceed();
                        }
                    });
        } catch (Throwable t) {
            ok = false;
            log(Log.ERROR, TAG, "hook failed: " + OUC_REBOOT_CLS + "." + OUC_REBOOT_E
                    + "(String) - forced VAB completion auto-restart NOT suppressed", t);
        }

        // 4) z6.a.m()：ManualUpgradeManager#handleVabReboot，热安装完成后的 VAB 收尾。
        try {
            Method m = cl.loadClass(OUC_MANUAL_CLS).getDeclaredMethod(OUC_MANUAL_VAB_METHOD);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            Boolean prev = otaAutoFlow.get();
                            otaAutoFlow.set(Boolean.TRUE);
                            try {
                                // 倒计时弹窗照常弹；超时/强制分支的自动重启在护栏内被抑制。
                                return chain.proceed();
                            } finally {
                                restoreFlow(prev);
                            }
                        }
                    });
        } catch (Throwable t) {
            ok = false;
            log(Log.ERROR, TAG, "hook failed: " + OUC_MANUAL_CLS + "." + OUC_MANUAL_VAB_METHOD
                    + "() - VAB completion auto-restart NOT suppressed", t);
        }

        // 5) a7.a.a()：DirectReboot，热安装完成后的直接重启路径。
        try {
            Method m = cl.loadClass(OUC_DIRECT_CLS).getDeclaredMethod(OUC_DIRECT_METHOD);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            Boolean prev = otaAutoFlow.get();
                            otaAutoFlow.set(Boolean.TRUE);
                            try {
                                return chain.proceed();
                            } finally {
                                restoreFlow(prev);
                            }
                        }
                    });
        } catch (Throwable t) {
            ok = false;
            log(Log.ERROR, TAG, "hook failed: " + OUC_DIRECT_CLS + "." + OUC_DIRECT_METHOD
                    + "() - DirectReboot auto-restart NOT suppressed", t);
        }

        // 6) w6.e.B()：InstallUtils.handleAutoVabRebootCountDown()（窗口 com.hihonor.ouc/countdown_dialog）。
        //    125 的 66MB 系统重要补丁包（hotpatch/cold patch）装完后走这里弹 20 秒倒计时并自动重启
        //    （超时调 kh.p.E("auto")）。用户要求连这个重启提示都不要留，整段倒计时/自动重启直接跳过，
        //    需要重启时由用户从 root 管理器手动重启。旧固件若没有该方法只打 INFO。
        try {
            Method m = cl.loadClass(OUC_COUNTDOWN_CLS).getDeclaredMethod(OUC_COUNTDOWN_METHOD);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        private final AtomicBoolean first = new AtomicBoolean(false);
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            if (first.compareAndSet(false, true)) {
                                log(Log.INFO, TAG, "hotpatch auto-restart countdown suppressed: "
                                        + OUC_COUNTDOWN_CLS + "." + OUC_COUNTDOWN_METHOD
                                        + "() skipped (no countdown dialog / no auto reboot)");
                            }
                            return null;
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + OUC_COUNTDOWN_CLS + "."
                    + OUC_COUNTDOWN_METHOD + "() -> skipped (hotpatch auto-restart countdown off; process="
                    + processName + ")");
        } catch (Throwable t) {
            log(Log.INFO, TAG, "hook target absent on this build: " + OUC_COUNTDOWN_CLS + "."
                    + OUC_COUNTDOWN_METHOD + " (125 hotpatch auto-restart countdown)");
        }

        if (ok) {
            log(Log.INFO, TAG, "hook installed: OTA auto-restart guards ("
                    + OUC_REBOOT_CLS + ".C/E, " + OUC_MANUAL_CLS + ".m, "
                    + OUC_DIRECT_CLS + ".a, " + OUC_POWER_CLS + "." + OUC_POWER_METHOD
                    + ", " + OUC_COUNTDOWN_CLS + "." + OUC_COUNTDOWN_METHOD
                    + "; manual restart untouched; process=" + processName + ")");
        }
    }

    /** OS10 160 (10.0.0.160) HnOUC auto-restart guards: unobfuscated class names, different method names. */
    private void installOtaAutoRebootHooksOs10(ClassLoader cl) {
        boolean ok = true;
        // PowerHelper.a(Context) -> PowerManager.reboot("ota")
        ok &= hookPowerHelper(cl, OUC10_POWER_CLS, "a");
        // OucUtility.D(String) = kh.p.C(String); F(String) = kh.p.E(String)
        ok &= hookRebootC(cl, OUC10_REBOOT_CLS, "D");
        ok &= hookRebootE(cl, OUC10_REBOOT_CLS, "F");
        // ManualUpgradeManager.m() = handleVabReboot; DirectReboot.a() = a7.a.a()
        ok &= hookFlowWrap(cl, OUC10_MANUAL_CLS, "m");
        ok &= hookFlowWrap(cl, OUC10_DIRECT_CLS, "a");
        // InstallUtils.B() countdown dialog: skipped entirely, no dialog / no auto reboot
        hookCountdownSkip(cl, OUC10_COUNTDOWN_CLS, OUC_COUNTDOWN_METHOD, "OS10.160 hotpatch");
        if (ok) {
            log(Log.INFO, TAG, "hook installed: OTA auto-restart guards (OS10 160: "
                    + OUC10_POWER_CLS + ".a, " + OUC10_REBOOT_CLS + ".D/F, "
                    + OUC10_MANUAL_CLS + ".m, " + OUC10_DIRECT_CLS + ".a, "
                    + OUC10_COUNTDOWN_CLS + "." + OUC_COUNTDOWN_METHOD
                    + "; manual restart untouched; process=" + processName + ")");
        }
    }

    /** OS10 160 HnOUC OTA check bypass. */
    private void installOtaCheckHooksOs10(ClassLoader cl) {
        // q1 = r9.w1 equivalent (check/verify utils)
        hookConst(cl, OUC10_CHECK_CLS, "E2", new Class<?>[0], "upgrade",
                "OS10.160 getPackageTypeForChecking -> upgrade (incremental)");
        hookConst(cl, OUC10_CHECK_CLS, "r7", new Class<?>[]{Boolean.TYPE, Boolean.TYPE}, Boolean.TRUE,
                "OS10.160 readyToUpgradeIncrementPackage -> true");
        hookConst(cl, OUC10_CHECK_CLS, "d0", new Class<?>[0], Boolean.FALSE,
                "OS10.160 isVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_CHECK_CLS, "F8", new Class<?>[]{String.class}, Boolean.FALSE,
                "OS10.160 checkVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_CHECK_CLS, "c6", new Class<?>[0], Boolean.FALSE,
                "OS10.160 isRootedByUser -> false");
        hookConst(cl, OUC10_CHECK_CLS, "l5", new Class<?>[0], Boolean.FALSE,
                "OS10.160 isHwinitHashCheckFail -> false");
        hookConst(cl, OUC10_CHECK_CLS, "y4", new Class<?>[0], Boolean.FALSE,
                "OS10.160 isDataNeedToUpdate -> false");
        hookConst(cl, OUC10_CHECK_CLS, "y6", new Class<?>[0], Boolean.TRUE,
                "OS10.160 isVeritySuccess -> true");
        hookConst(cl, OUC10_CHECK_CLS, "z6", new Class<?>[0], Boolean.TRUE,
                "OS10.160 isVeritySupport -> true");
        hookConst(cl, OUC10_CHECK_CLS, "C8", new Class<?>[0], Boolean.FALSE,
                "OS10.160 combined verify failure -> false");
        // f0 = lb.j0 (HnUpdateService PhoneUtil duplicate)
        hookConst(cl, OUC10_PHONE_UTIL_CLS, "w", new Class<?>[]{String.class}, Boolean.FALSE,
                "OS10.160 PhoneUtil.checkVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_PHONE_UTIL_CLS, "p", new Class<?>[0], Boolean.FALSE,
                "OS10.160 PhoneUtil.isHwinitHashCheckFail -> false");
        hookConst(cl, OUC10_PHONE_UTIL_CLS, "m", new Class<?>[0], Boolean.FALSE,
                "OS10.160 PhoneUtil.isDataNeedToUpdate -> false");
        // PayCenterUtils and HnUpdateService duplicate
        hookConst(cl, OUC10_PAY_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "OS10.160 isRootedByUserForPay (HnOUC) -> false");
        hookConst(cl, OUC10_PAY_UPD_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "OS10.160 isRootedByUserForPay (HnUpdateService) -> false");
    }

    private boolean hookPowerHelper(ClassLoader cl, final String clsName, final String methodName) {
        final String tag = clsName + "." + methodName;
        try {
            Method m = cl.loadClass(clsName).getDeclaredMethod(methodName, android.content.Context.class);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            if (Boolean.TRUE.equals(otaAutoFlow.get())) {
                                log(Log.INFO, TAG, "ota auto-restart suppressed: " + tag
                                        + "(Context) skipped PowerManager.reboot(\"ota\")");
                                return null;
                            }
                            return chain.proceed();
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag
                    + "(Context) -> guarded (process=" + processName + ")");
            return true;
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "hook failed: " + tag
                    + "(Context) - ota auto-restart NOT suppressed", t);
            return false;
        }
    }

    private boolean hookRebootC(ClassLoader cl, final String clsName, final String methodName) {
        final String tag = clsName + "." + methodName;
        try {
            Method m = cl.loadClass(clsName).getDeclaredMethod(methodName, String.class);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            String src = asString(chain.getArg(0));
                            boolean forced = Boolean.TRUE.equals(otaAutoFlow.get());
                            if (!forced && !isAutoSource(src)) {
                                return chain.proceed();
                            }
                            log(Log.INFO, TAG, "ota auto-restart guard: " + tag + "(\"" + src
                                    + "\") source=" + (forced ? "completion-flow" : "auto-source"));
                            Boolean prev = otaAutoFlow.get();
                            otaAutoFlow.set(Boolean.TRUE);
                            try {
                                return chain.proceed();
                            } finally {
                                restoreFlow(prev);
                            }
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag
                    + "(String) -> guarded (process=" + processName + ")");
            return true;
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "hook failed: " + tag
                    + "(String) - ota auto-restart NOT suppressed", t);
            return false;
        }
    }

    private boolean hookRebootE(ClassLoader cl, final String clsName, final String methodName) {
        final String tag = clsName + "." + methodName;
        try {
            Method m = cl.loadClass(clsName).getDeclaredMethod(methodName, String.class);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            String src = asString(chain.getArg(0));
                            if ("manul".equals(src) && Boolean.TRUE.equals(otaAutoFlow.get())) {
                                log(Log.INFO, TAG, "ota auto-restart blocked: " + tag
                                        + "(\"manul\") called from auto completion flow");
                                return null;
                            }
                            if (isAutoSource(src)) {
                                log(Log.INFO, TAG, "ota auto-restart guard: " + tag + "(\"" + src
                                        + "\") source=auto-source");
                                Boolean prev = otaAutoFlow.get();
                                otaAutoFlow.set(Boolean.TRUE);
                                try {
                                    return chain.proceed();
                                } finally {
                                    restoreFlow(prev);
                                }
                            }
                            return chain.proceed();
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag
                    + "(String) -> guarded (process=" + processName + ")");
            return true;
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "hook failed: " + tag
                    + "(String) - forced VAB completion auto-restart NOT suppressed", t);
            return false;
        }
    }

    private boolean hookFlowWrap(ClassLoader cl, final String clsName, final String methodName) {
        final String tag = clsName + "." + methodName;
        try {
            Method m = cl.loadClass(clsName).getDeclaredMethod(methodName);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            Boolean prev = otaAutoFlow.get();
                            otaAutoFlow.set(Boolean.TRUE);
                            try {
                                return chain.proceed();
                            } finally {
                                restoreFlow(prev);
                            }
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag
                    + "() -> guarded flow (process=" + processName + ")");
            return true;
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "hook failed: " + tag
                    + "() - VAB/DirectReboot auto-restart NOT suppressed", t);
            return false;
        }
    }

    private void hookCountdownSkip(ClassLoader cl, final String clsName, final String methodName, String label) {
        final String tag = clsName + "." + methodName;
        try {
            Method m = cl.loadClass(clsName).getDeclaredMethod(methodName);
            hook(m).setPriority(Integer.MAX_VALUE)
                    .setExceptionMode(XposedInterface.ExceptionMode.PROTECTIVE)
                    .intercept(new XposedInterface.Hooker() {
                        private final AtomicBoolean first = new AtomicBoolean(false);
                        @Override
                        public Object intercept(XposedInterface.Chain chain) throws Throwable {
                            if (first.compareAndSet(false, true)) {
                                log(Log.INFO, TAG, "hotpatch auto-restart countdown suppressed: "
                                        + tag + "() skipped (no countdown dialog / no auto reboot)");
                            }
                            return null;
                        }
                    });
            log(Log.INFO, TAG, "hook installed: " + OUC_PKG + "/" + tag
                    + "() -> skipped (" + label + " auto-restart countdown off; process=" + processName + ")");
        } catch (Throwable t) {
            log(Log.INFO, TAG, "hook target absent on this build: " + tag
                    + " (" + label + " auto-restart countdown)");
        }
    }

    /** OS10 170 (10.0.0.170) HnOUC auto-restart guards. */
    private void installOtaAutoRebootHooksOs10_170(ClassLoader cl) {
        boolean ok = true;
        ok &= hookPowerHelper(cl, OUC10_POWER_CLS, "a");
        ok &= hookRebootC(cl, OUC10_170_REBOOT_CLS, "E");
        ok &= hookRebootE(cl, OUC10_170_REBOOT_CLS, "G");
        ok &= hookFlowWrap(cl, OUC10_MANUAL_CLS, "m");
        ok &= hookFlowWrap(cl, OUC10_DIRECT_CLS, "a");
        hookCountdownSkip(cl, OUC10_COUNTDOWN_CLS, OUC_COUNTDOWN_METHOD, "OS10.170 hotpatch");
        if (ok) {
            log(Log.INFO, TAG, "hook installed: OTA auto-restart guards (OS10 170: "
                    + OUC10_POWER_CLS + ".a, " + OUC10_170_REBOOT_CLS + ".E/G, "
                    + OUC10_MANUAL_CLS + ".m, " + OUC10_DIRECT_CLS + ".a, "
                    + OUC10_COUNTDOWN_CLS + "." + OUC_COUNTDOWN_METHOD
                    + "; manual restart untouched; process=" + processName + ")");
        }
    }

    /** OS10 170 HnOUC OTA check bypass. */
    private void installOtaCheckHooksOs10_170(ClassLoader cl) {
        hookConst(cl, OUC10_170_CHECK_CLS, "J2", new Class<?>[0], "upgrade",
                "OS10.170 getPackageTypeForChecking -> upgrade (incremental)");
        hookConst(cl, OUC10_170_CHECK_CLS, "D7", new Class<?>[]{Boolean.TYPE, Boolean.TYPE}, Boolean.TRUE,
                "OS10.170 readyToUpgradeIncrementPackage -> true");
        hookConst(cl, OUC10_170_CHECK_CLS, "j0", new Class<?>[0], Boolean.FALSE,
                "OS10.170 isVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_170_CHECK_CLS, "U8", new Class<?>[]{String.class}, Boolean.FALSE,
                "OS10.170 checkVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_170_CHECK_CLS, "i6", new Class<?>[0], Boolean.FALSE,
                "OS10.170 isRootedByUser -> false");
        hookConst(cl, OUC10_170_CHECK_CLS, "q5", new Class<?>[0], Boolean.FALSE,
                "OS10.170 isHwinitHashCheckFail -> false");
        hookConst(cl, OUC10_170_CHECK_CLS, "D4", new Class<?>[0], Boolean.FALSE,
                "OS10.170 isDataNeedToUpdate -> false");
        hookConst(cl, OUC10_170_CHECK_CLS, "E6", new Class<?>[0], Boolean.TRUE,
                "OS10.170 isVeritySuccess -> true");
        hookConst(cl, OUC10_170_CHECK_CLS, "F6", new Class<?>[0], Boolean.TRUE,
                "OS10.170 isVeritySupport -> true");
        hookConst(cl, OUC10_170_CHECK_CLS, "R8", new Class<?>[0], Boolean.FALSE,
                "OS10.170 combined verify failure -> false");
        hookConst(cl, OUC10_170_PHONE_UTIL_CLS, "w", new Class<?>[]{String.class}, Boolean.FALSE,
                "OS10.170 PhoneUtil.checkVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_170_PHONE_UTIL_CLS, "p", new Class<?>[0], Boolean.FALSE,
                "OS10.170 PhoneUtil.isHwinitHashCheckFail -> false");
        hookConst(cl, OUC10_170_PHONE_UTIL_CLS, "m", new Class<?>[0], Boolean.FALSE,
                "OS10.170 PhoneUtil.isDataNeedToUpdate -> false");
        hookConst(cl, OUC10_170_PAY_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "OS10.170 isRootedByUserForPay (HnOUC) -> false");
        hookConst(cl, OUC10_170_PAY_UPD_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "OS10.170 isRootedByUserForPay (HnUpdateService) -> false");
    }

    /** OS10 127 (10.0.0.127) HnOUC auto-restart guards. */
    private void installOtaAutoRebootHooksOs10_127(ClassLoader cl) {
        boolean ok = true;
        ok &= hookPowerHelper(cl, OUC10_POWER_CLS, "a");
        ok &= hookRebootE(cl, OUC10_127_REBOOT_CLS, "E");
        ok &= hookFlowWrap(cl, OUC10_MANUAL_CLS, "m");
        ok &= hookFlowWrap(cl, OUC10_DIRECT_CLS, "a");
        hookCountdownSkip(cl, OUC10_127_COUNTDOWN_CLS, "B", "OS10.127 hotpatch");
        if (ok) {
            log(Log.INFO, TAG, "hook installed: OTA auto-restart guards (OS10 127: "
                    + OUC10_POWER_CLS + ".a, " + OUC10_127_REBOOT_CLS + ".E, "
                    + OUC10_MANUAL_CLS + ".m, " + OUC10_DIRECT_CLS + ".a, "
                    + OUC10_127_COUNTDOWN_CLS + ".B"
                    + "; manual restart untouched; process=" + processName + ")");
        }
    }

    /** OS10 127 HnOUC OTA check bypass. */
    private void installOtaCheckHooksOs10_127(ClassLoader cl) {
        hookConst(cl, OUC10_127_CHECK_CLS, "A2", new Class<?>[0], "upgrade",
                "OS10.127 getPackageTypeForChecking -> upgrade (incremental)");
        hookConst(cl, OUC10_127_CHECK_CLS, "j7", new Class<?>[]{Boolean.TYPE, Boolean.TYPE}, Boolean.TRUE,
                "OS10.127 readyToUpgradeIncrementPackage -> true");
        hookConst(cl, OUC10_127_CHECK_CLS, "Z", new Class<?>[0], Boolean.FALSE,
                "OS10.127 isVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_127_CHECK_CLS, "v8", new Class<?>[]{String.class}, Boolean.FALSE,
                "OS10.127 checkVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_127_CHECK_CLS, "Z5", new Class<?>[0], Boolean.FALSE,
                "OS10.127 isRootedByUser -> false");
        hookConst(cl, OUC10_127_CHECK_CLS, "i5", new Class<?>[0], Boolean.FALSE,
                "OS10.127 isHwinitHashCheckFail -> false");
        hookConst(cl, OUC10_127_CHECK_CLS, "v4", new Class<?>[0], Boolean.FALSE,
                "OS10.127 isDataNeedToUpdate -> false");
        hookConst(cl, OUC10_127_CHECK_CLS, "t6", new Class<?>[0], Boolean.TRUE,
                "OS10.127 isVeritySuccess -> true");
        hookConst(cl, OUC10_127_CHECK_CLS, "u6", new Class<?>[0], Boolean.TRUE,
                "OS10.127 isVeritySupport -> true");
        hookConst(cl, OUC10_127_CHECK_CLS, "s8", new Class<?>[0], Boolean.FALSE,
                "OS10.127 combined verify failure -> false");
        hookConst(cl, OUC10_127_PHONE_UTIL_CLS, "w", new Class<?>[]{String.class}, Boolean.FALSE,
                "OS10.127 PhoneUtil.checkVerifyFailByOVMODE -> false");
        hookConst(cl, OUC10_127_PHONE_UTIL_CLS, "p", new Class<?>[0], Boolean.FALSE,
                "OS10.127 PhoneUtil.isHwinitHashCheckFail -> false");
        hookConst(cl, OUC10_127_PHONE_UTIL_CLS, "m", new Class<?>[0], Boolean.FALSE,
                "OS10.127 PhoneUtil.isDataNeedToUpdate -> false");
        hookConst(cl, OUC10_127_PAY_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "OS10.127 isRootedByUserForPay (HnOUC) -> false");
        hookConst(cl, OUC10_127_PAY_UPD_CLS, "c", new Class<?>[0], Boolean.FALSE,
                "OS10.127 isRootedByUserForPay (HnUpdateService) -> false");
    }

    private static boolean classExists(ClassLoader cl, String name) {
        try {
            cl.loadClass(name);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    private static boolean methodExists(ClassLoader cl, String clsName, String method, Class<?>... params) {
        try {
            cl.loadClass(clsName).getDeclaredMethod(method, params);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    private static boolean isAutoSource(String src) {
        return "auto".equals(src) || "nightupdate".equals(src);
    }

    private static String asString(Object o) {
        return o instanceof String ? (String) o : "";
    }

    private void restoreFlow(Boolean prev) {
        if (prev == null) {
            otaAutoFlow.remove();
        } else {
            otaAutoFlow.set(prev);
        }
    }
}
