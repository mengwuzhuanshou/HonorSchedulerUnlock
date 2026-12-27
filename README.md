# Honor Scheduler Unlock (MTK) — 荣耀调度解锁模块

> ⚠️ **AI 生成声明 / AI-generated**：本模块的逆向分析、代码与文档均由 AI 生成并在实机实测；
> 请自行评估风险后使用。

纯 root 脚本模块（KernelSU / Magisk 双兼容），不依赖 Xposed。核心功能：

- **充电电流对抗**：亮屏 / 熄屏全程对抗充电热限流，输入电流顶到协议上限，电池侧 ICHG 推到
  4A（BUCK 路径硬件上限），SCP / UFCS 直充满档；
- **CPU 频率治理**：app 启动/页面跳转（冷启动、热启动、页内 Activity 跳转、应用切换）满频，解锁动画期间满频，真实触摸期间事件驱动限频（默认 0.8G，抬手还原）；所有事件统一由事件窗口状态机（`perfstate.sh`，profile+TTL）调度，面板显示当前命中 profile；
- **FCM 推送保活**：国行 ROM 谷歌连通性探测换源，防 GMS 被断网 / 断推送；
- **VoLTE 解锁**：为缺 `ims` 接入点的运营商自动补行，国内外卡通用；
- **第三方桌面解锁**：不依赖 LSPosed/`lsp_fix` 就能把第三方桌面设为默认（开机前几秒掩住
  `ro.build.characteristics`，系统起来即还原，locale/区域身份不动）；
- **一键解锁**：已临时 root 的 LDY-AN00 在 WebUI「解锁/OTA」页一键把解锁版 `preloader` + `lk`
  写入对槽与活动槽（备份、读回校验、失败回滚、不自动重启）；
- **相机修复**：扫码场景禁用 QRFUSION 多帧融合；SmartAE 曝光目标可调；主摄 MTK ISP EE 锐化档位；
  前置美颜强度可调（人像与拍照页自拍均已覆盖）；超广角 0.7x 暗光长曝/ISO 增益可调；
- **外放暂停→恢复破音修复**（`spk_resume_fix`）：关闭被强制常驻的 Honor SWS/Xisten 外放音效
  （`ro.config.swsAlwaysActiveForSPK=false`），消除暂停再恢复时约 100–300 ms 的起音鼓包；
- **触控采样率常驻满血**（`touch_rate_fix`）：把 TSA 高采样游戏场景位 0x4 常驻置位，
  本机触摸扫描率由默认 120 Hz 提到项目上限 300 Hz（仅触摸期间生效，不触摸/息屏不增耗）。

模块 id 仍为 `honor_charge_unlock`（配置与数据路径沿用，更名不改 id 以兼容已有安装）。

## 适用范围（重要）

| | 充电解锁（电流对抗） | app 启动满频 / 滑动限频 |
|---|---|---|
| ✅ 实测可用 | 荣耀 Magic8 Pro Air（天玑 9500 / MT6379 充电 IC / MagicOS 10/11），全部开发与测试在此完成 | 同左 |
| 🟡 理论可适配（未实测） | 其它荣耀 MagicOS + 天玑(MTK) 机型：需存在 `/sys/class/hw_power/charger/direct_charger_*` 与 MT6379 系充电 IC | 其它 MTK perfserv 架构机型：需存在 `/proc/powerhal_cpu_ctrl/perfserv_freq` |
| ❌ 不适用 | 荣耀高通机型（充电栈不同）、非 MagicOS | 高通机型（无 MTK perfserv 栈）、无 root |

安装时若 `/sys/class/hw_power/charger/direct_charger_hsc` 不存在（`customize.sh` 会提示），
充电解锁在本机无效；CPU 部分取决于 `/proc/powerhal_cpu_ctrl/` 是否存在；FCM 解锁取决于
系统服务 `pgservice`（国行 MagicOS 均有，缺失时静默停用）。

## 充电（核心）

**亮屏限流原理**：厂商按屏幕状态/温度把输入电流上限投进内核 `power_vote` 注册表
（`<lane>:iin_limit`，投票人 `thermal,id:0`），聚合成 `M:ilim` 的 `eff = min(所有启用的投票)`，
内核再用 `eff` 给充电 IC 编程 AICR（`mt6379_charger_set_property, new aicr = …`）。
本模块用同一个 `thermal` 用户把 `dcp` lane 投到 `max_iin`：
`echo "thermal dcp 20000" > /sys/class/hw_power/interface/iin_limit`，`interface/iin_limit`
的 `dcp` 行读回就是这张票；系统会周期性写回场景值，守护进程以 0.3s 周期夺回（读回不同才写），
夺回次数计在 `fight`，面板与日志可见。

**电池侧 ICHG 默认 4 A（2026-11-05 实机生效，已并入电流对抗）**：`conf` 默认
`ichg_target=4000000`，`primary_chg/constant_charge_current` 读回 `4000000`，正好等于
`constant_charge_current_max=4A`——BUCK 路径的硬件天花板。实测（25% 电量、电池 3.97V）：
电池电流 2976→3969mA，`ibus:dcp` 1800→2527mA，输入功率 ≈15.7→22W，电池温度 34.9→37.1°C。
收益到这里封顶：PD 固定档契约是 9V×3A（27W），输入端拿不满，电池侧已撞 4A 上限；
再往上只有 SCP/UFCS 直充（电池 6~8A）。`pd_temp_guard=440` 仍在生效，≥44.0°C 自动释放；
旧 conf 里的 `ichg_target` 保持原值，想关掉这一半设 `ichg_unlock=0`。

**原装直充头输入电流对抗（`dc_iin_unlock`，v2.3.3）**：原装 SCP/UFCS 头走
`direct_charger_{sc,hsc}` 4:1 泵，buck 关闭，适配器电流跟随 sc/hsc 热存储
（`sc_di+0x143c → dc_thermal_get_max_charging_current → get_max_chg_cur(9) →
select_charging_param → regulation → adapter_set_output_current`）。厂商直接写
`charger/direct_charger_<dev>/iin_thermal`（没有 voter 注册，`vote_object` 为空），
last-writer-wins、无投票 latch——`interface/iin_limit` 的 dcp 票永远够不到这条路。
守护进程在这个节点对抗：写 `max_iin` 后读回落地值（`DCIIN_EXP`），只有 powergenie
把值压到落地值以下才重写（约每次厂商重写一次，不是每轮轮询）；厂商把值抬高
则采纳新值。内核把每次写钳到 `temp_para` 本档（sc 12000 / hsc 14500 @10–44°C，
≥44°C 起阶梯下降），所以天花板仍由厂商热阶梯持有——对抗夺回的是 powergenie 压到
天花板以下的部分，不是突破硬件天花板。OS10/OS11 结构一致（clamp +0x1b74、
store +0x143c、thermal_ctx=di+0x1408），通用。`dc_iin_devs=sc,hsc`，关掉设
`dc_iin_unlock=0`；释放时（`dciin_release`）写回接管前的原值。

**v2.3.2 的 `dc_volt` 已移除（从未生效）**：v2.3.2 曾声称用
`/sys/kernel/debug/power_debug/dc_hsc_write_pata_conf` 重写 `volt_para2`/`volt_para3`、
把直充段落电流表抬到 13200mA。反汇编证实内核 `dc_dbg_para_config_store` 的组名白名单
只收 `volt_para`/`volt_para1`（含 `_fac`），`volt_para2`/`volt_para3` 在 OS10/OS11
均被拒（rc=1），该功能从未生效；当时的「写入成功」是把入口日志 `ret=106`（strlen）
误读成 store 返回值。v2.3.3 删除旋钮与全部写入，设备残留配置项被忽略。第三方 PPS 头
36–37.6W 平台确由 `volt_para2` 的 4.4V 档 7800mA 行解释，但该表无法从用户态改写
（白名单不收），故无对应抓手。

**协议档位**（DTS 实测）：

| 路径 | product_max_pwr | 适配器最高电压 | 满档电流 |
|---|---|---|---|
| sc (SCP) | 66000 (66W) | 11V | 12000mA |
| hsc (UFCS) | 80000 (80W) | 21V | 14500mA |
| lvc | — | 5.5V | 4500mA |

档位是写满的：SCP 66W / UFCS 80W 双规格，UFCS 协商上报 80W。PD 3.1 物理通路在，
但 `enable_charger` 的协议位实测写不进，PD/PPS 是否置位取决于适配器；PPS 随 PD APDO 生效。
`ui_max_pwr=40W` 是 uevent/UI 字段：`ui_max_pwr`/`product_max_pwr` 只被
`dc_para_parse_dts_uevent` 解析、只被 `dc_pdt_init_uevent_cfg` 使用，没有任何限流路径
读它们（2026-11-06 反汇编闭合）。v2.3.0 的 36–37.6W 平台由 `volt_para2` 的 7800 mA 行
解释，不是 40000 档。

**温度墙三层**（安全阀，不要绕过）：

1. **系统场景限流**：屏幕状态 + 温度场景，守护进程对抗（见上）。
2. **内核 `temp_para` 阶梯**：`10–44°C→满档, 44–45°C→6000, 45–50°C→1700,
   ≥50°C→0`。电池 <44°C 时恒为满档；≥44°C 时从用户态无法绕过（需改 DTB）。
   模块采用显式大值策略（`max_iin=20000`），由内核按温度档钳位。
3. **充电小板物理温控**（NTC + IC 模拟保护）：独立于系统，模块不碰；
   MT6379 的 `constant_charge_current_max=4A` 等硬件限制保持原样。

**为什么不用 Zygisk**：荣耀充电控制链是单向的（系统 → sysfs → 内核固件），上游只写
不回读校验；这些 sysfs 节点就是所有充电策略的汇聚点，hook system_server 最终也只是
写节点。Zygisk 反而增加暴露面。模块是 `/data/adb/modules` 下的纯 sh 脚本 + root
`sh` 进程，不注入任何进程。真实存在的痕迹是充电电流统计 / 电池健康遥测（`power_log`、
`bms_event`、`bsoh`、NVM 记录），换任何实现都一样，属充大电流的物理后果。

> **绝不投递 vtskin-disable 类策略**：v1.4 曾持久化关闭 vtskin 皮肤温控，冷启动时
> `plat_vtskin_info is NULL` → mbrain 拿不到皮肤信息 → 开机链卡死 → 看门狗重启循环
> （pstore 已取证）。`thermal_conf_codec.py` 与解密配置仅留作研究。

## CPU 频率治理

`/proc/powerhal_cpu_ctrl/perfserv_freq` 写格式 `<slot 0-7> <min> <max>`，原子替换该簇
PM-QoS min/max 票对（slot 0-3→policy0、4-6→policy4、7→policy7），last-writer-wins、
无 TTL——续写方通吃。

- **统一事件窗口状态机（`perfstate.sh`，v2.7.0）**：launch/page/unlock 满频与滑动限频不再
  各自写节点并用文件互相让位，全部汇入一个状态文件（`$ST/perf_state`：`profile/kind/
  touch/epoch/boot`）与一把锁。每个 profile 声明 p0/p4/p7 的 min/max 与 `allow_scroll`：
  `base` = 3 簇 300000–2700000/3500000/4210000 且允许 scroll 层；`boost`（cold/page/unlock
  共用，区分 kind 与 TTL）= 三簇 min=max 且不允许 scroll 覆盖。触摸 DOWN 只是打上
  `touch=1` 层：当前 profile 允许 scroll 时把 p4 max 钳到 `scroll_cap`（base 上显示为
  `scroll`），不允许时保持 boost；UP 清层。事件结束（`Displayed`/解锁结束标记）或 TTL
  到期自动回落到当前层的有效状态（boost 结束若手指仍按下则落到 scroll，否则 base）；epoch
  防止旧续写释放新事件。守护启动时若发现同一 boot 上次还停在非 base/touch 状态会主动写回
  base 频率，避免面板切换/进程被杀后把满频钉死；`scroll_cap_ms` 是触摸层的安全 TTL（默认
  60000ms，仅 UP 丢失时兜底，正常抬手立即释放）。新增游戏/打字等事件只需在 `ps_spec`
  增加一行 profile 并调用 `ps_event`。WebUI 主页显示当前命中的 profile（`PERF_STATE`）。
- **launch_boost（v2.7.0：app 启动/页面跳转 满频）**：
  - 冷启动：ActivityManager `Start proc ... for [next-]top-activity` → 满频 `launch_boost_ms`
    （默认 2000，硬顶 5000），覆盖原有进程拉起场景；
  - 热启动 / 页内 Activity 跳转 / 应用切换：ActivityTaskManager `START u0 {` /
    `moveTaskToFront` / `Making visible and scheduling visibility` → 满频
    `page_boost_ms`（默认 800，硬顶 3000）。实测本机
    ActivityTaskManager 日志在 **system** 缓冲区，旧 watcher 只订 `-b main` 收不到
    `START u0`/`Displayed`；现在同时订阅 `main,system`；
  - 结束：`Displayed`（有则提前释放）或窗口超时；动作仍为 `perfserv_freq` 三簇 min=max
    钉满（p0 2.7G / p4 3.5G / p7 4.21G），10–30Hz 续写压过 perfserv 自身启动限频
    （原生 p4≤3.0G / p7≤3.5G）。epoch 防止旧续写误释放新 boost。
  - 说明：工程内“页内跳转”以 ActivityTaskManager `START u0` 为准（Activity 级页面切换）；
    同一 Activity 内的 Fragment/View 切换不会产生 START 事件，不在本开关覆盖范围。
- **unlock_boost（v2.7.0：解锁动画期间满频）**：内置 Hook（`com.android.systemui` 作用域）
  在 `KeyguardUpdateMonitor.dispatchKeyguardGoingAway(boolean)` 与
  `dispatchKeyguardDismissAnimationFinished()` 各打一行 `HSU_UNLOCK_GOING_AWAY` /
  `HSU_UNLOCK_DISMISS_FINISHED` 标记；守护 watcher 按标记开始三簇满频，收到结束标记或
  `unlock_boost_ms`（默认 800，硬顶 3000）超时后恢复。覆盖指纹/人脸/密码/滑动等所有触发
  keyguardGoingAway 的解锁路径；依赖内置 Hook APK 在 LSPosed 启用 `com.android.systemui`
  作用域（与指纹震动共用）。
- **scroll_cap**：阻塞读取 `/dev/input/event2` 的 `BTN_TOUCH DOWN/UP`。DOWN 时在状态机
  记录触摸层并把 policy4 max 钳到 `scroll_cap`，UP 时清层还原；boost profile 的
  `allow_scroll=0` 使其期间主动让位，boost 结束若仍在触摸则回落到 scroll 层。v2.4.5 起拦截 UniPerf 触摸期 4400/4402/4404/4098/4112/13121 及紧随 UP 的首个
  4404，v2.4.6 再过滤 PowerHAL 在触摸期对 CPU4 上限的 1.6GHz 周期回写。实测 30 次真实
  触摸中，非 launch-boost 样本 15/15 保持 0.8GHz，未出现 1.6GHz 覆盖。档位阶梯
  （淘宝连续滑动，0.9G→0.5G）jank 为 14.50% / **13.75%（0.8G，甜点）** / 15.91% /
  21.67% / 24.86%；0.7G 起单调劣化，故默认 0.8G。
  小簇钳制实测再 +5% 劣化，默认关闭。PowerHAL 注入过滤只拦截 `setCPUFreq` 中
  `cpu==4 && freq==1_600_000`（普通触摸 1.6GHz 回写）这一条；游戏路径其它 PowerHAL/游戏调度
  投票（含超大核与两个大核）写成别的频率，不经过该过滤，会直接覆盖节点值，因此游戏不受这条
  0.8G 滑动限频约束（此前结论未被推翻；点按/打字也维持现状，不做触摸分级）。
- **开销**：触摸侧只有原有 evdev 阻塞监听，无 5Hz 轮询、400ms hold timer 或 200ms
  续写；每次触摸正常路径两次文件 rename。PowerHAL 每次 `setCPUFreq` 多一次
  `faccessat`，不新增常驻监听。native 覆盖仅在本机原库 SHA256 匹配时挂载，固件不符自动跳过。

## 刷新率实测补充（2026-12-19，OS11 125，供参考）

- Honor 不是固定全局 120Hz：静止约 60Hz，触摸/滚动时切到 120Hz，松手静止后回 60Hz（桌面滑动同样 60→120→60）。
- QQ 消息列表、QQ 空间动态信息流滑动期间均为 120Hz、静止回 60Hz。
- B站首页推荐流、评论区滑动期间为 120Hz、静止回 60Hz；视频播放（1x、2x 倍速、横屏全屏）持续播放期间
  SurfaceFlinger 保持 60Hz，仅点按屏幕/控制条瞬间短暂升到 120Hz 随后回 60Hz（测试视频为 2D 60fps 内容，
  未验证 120fps 视频源）。
- Honor 原厂 `vendor.honor.ha` 在触摸/亮灭屏/锁屏事件后自身就会把 `lcd_self_adapt_min_fps` 写为 1 并下发
  `switch-self-adapt-1fps-dc-command`；因此本模块不重复做 LTPO 开关，静置 1Hz 交还原厂策略。

**OTA 合并保护（v2.4.1）**：检测到 Virtual A/B `snapuserd` 仍在合并时，本次开机
`post-fs-data/service` 全程跳过，避免中断系统槽写入；下次正常开机自动恢复，不延迟重试、
不改用户配置。该保护不替代 OTA 包签名或分区校验，只避免模块在合并窗口写入。

## FCM 推送保活（v1.9）

国行 ROM 的 system_server 内有 `PGGoogleServicePolicy` 周期 HTTP 探测
google.com/accounts.google.com 判定“谷歌连通性”；失败会：① 静默拒绝 GMS 的
partial wakelock（熄屏后推送长连接饿死）② PowerGenie 以 UID 防火墙断 GMS 网络
③ iAware 在 7 天宽限后撤掉 GMS 后台优待。模块用 root 以 uid 1000 调用系统自有接口
`pgservice.setPgConfig(6, urls)` 把探测 URL 换成国内可达地址（默认 baidu/qq），探测
恒成功 → 三层全部不触发；另调用 `notifyGoogleKeepAlive` 给 GMS 冻结豁免、维持
`google_service_status=1` 与 iAware 宽限标记。

每 30 分钟 2 次 binder 调用 + 1 次 setprop + 1 次 settings 读（一次性 fork，毫秒级）
+ 系统探测本体 1 次 HTTP GET；无常驻进程、无新增轮询。`fcm_unlock=0` 全停；探测 URL
只存内存，卸载/关闭后重启即恢复出厂。海外机器为无害 no-op（非 460 运营商且探测成功
过一次后系统短路判“连通”）。

**已知限制：MCS 会绕过 bypassable VPN**（GMS 设计行为）。GMS 26.32 的 MCS 网络选择器
若发现 active 网络是 bypassable VPN（`VpnTransportInfo.isBypassable()==true`），会主动
解包 VPN、改用底层 WiFi/Cell 直连 `mtalk.google.com:5228`，无 GMS 内部 flag 可关。

**VPN 监控指示器（`vpn_lock`，默认关，只观察）**：开启后只在面板显示判定与建议——
`未连VPN` / `✓ GMS走隧道` / `⚠ GMS未入隧道（单应用模式，切全局）` / `⚠ 可旁路（换
非可旁路 VPN）`。**从不写入任何 VPN 配置**：真机实测对 VPN App 自启的手动隧道调用
`setAlwaysOnPackage(lockdown)` 会先剥离底层路由杀死存活会话，随后 `startAlwaysOnVpn`
拉不起手动隧道并回滚。用户自行在系统设置里配「始终开启 + 阻止不走 VPN 的连接」是
有效替代，模块不碰。

**区域身份（`region_mode`，默认 `default`，重启生效）**：v2.2.1 把原来的
`region_bypass` 开/关换成三选，`post-fs-data`（zygote 之前）一次钉住两根区域杠杆：

| 选项 | 写入 | 用途 |
|---|---|---|
| `default` 默认 | 都不写 | 跟随当前固件的出厂身份，模块不碰区域 |
| `cn` 国行 | `msc.config.optb 156` + locale `zh/CN` | 把身份钉回国行：刷了海外包、或身份被别的方法改过之后拧回来 |
| `overseas` 海外 | `msc.config.optb 392` + locale `en/US` | 让国行管控链整条不布防（等同原「海外旁路」） |

为什么必须写在 `post-fs-data`、且改完要重启：这两根杠杆的消费者全部在进程启动时用
`static final` 读一次——`ro.product.locale.region` 被 15 个框架类这样读
（`HwUiccControllerReference.IS_CHINA_REGION`、`HwPhoneService.CHINA_RELEASE_VERSION`、
`HwFullNetworkConfigInner.IS_CHIAN_VERSION` 等），`msc.config.optb` 被
PGGoogleServicePolicy / PowerGenie / iAware 这样读。系统起来之后再改，对已经启动的
进程不起作用，所以面板只报「待重启」。

- `optb == 156` 是国行谷歌管控链的布防开关（连通性探测 → GMS uid 防火墙 → iAware
  七天宽限）。钉成海外后这三层都不会布防，FCM 解锁退化为纯保险。
- `locale.region == CN` 是 `isChinaVersion` 家族门的开关，其中一条与卡直接相关：
  `UiccController#broadcastSimStateChanged` → `HwUiccControllerReference#checkCardEid`
  只在 CN 下比较 eUICC 上报的 EID 与 oeminfo 里出厂记录的 EID（`liboeminfoInf_esim.so`
  读 oeminfo 项 134）。不一致就 `setSimPowerStateForSlot(slot, 0)` 给该卡掉电，并把
  `oem_eid_mismatch_power_down=true` 塞进 `SIM_STATE_CHANGED` 广播，卡管理 App 随即弹
  「当前使用的非法 eSIM 无法与设备匹配，已将该卡禁用」。也就是说选「海外」会让这段
  校验根本不执行；实体卡不受它影响（`isEuicc()` 先返回 false）。

副作用（选「海外」时）：本质是模拟海外卡用户，COTA 国行参数包停发、**OTA 可能收不到
国行推送**、通知铃声选不了「无声」等区域化行为一起变。国内日常使用建议留在 `default`
或 `cn`。

非持久：属性区每次开机由 init/cust 重建，改回 `default` 并重启即恢复出厂身份，卸载
不需要额外清理。与 `lsp_fix` 的关系：`lsp_fix` 也借 locale 掩码，但只在开机早期的
lspd 解析窗口内，`sys.boot_completed` 后 5 秒恢复，而恢复目标现在跟随 `region_mode`
（`overseas` → en/US，其余 → zh/CN），所以「国行 + lsp_fix」仍落回国行，「海外 +
lsp_fix」不会被拉回。旧 conf 里的 `region_bypass=1` 自动读作 `overseas`，`0`/缺省读作
`default`。

**LSPosed 系统作用域修复（`lsp_fix`，默认关，重启生效）**：荣耀魔改的 `PackageParser`
解析系统作用域模块时调用 `HnPackageUtils.notNeedCustomedPermission()` →
`ActivityManager.isSystemReady()`，在 lspd daemon 进程内必然 NPE，模块被静默跳过。
NPE 位于 CN locale 专属分支（`isChinaVersion()` 读 `ro.product.locale.*`）；本开关在
`post-fs-data`（zygote 之前、lspd 解析模块列表之前）把 locale 临时改为 `en/US`，
该分支被跳过，`sys.boot_completed` 后 5 秒恢复 `zh/CN`。需要 LSPosed v2.2.0+
（Zygisk Next）；非荣耀/非 CN locale 下开着也无害；上游若内置修复可关闭。

**第三方桌面解锁（`thirdparty_home`，默认关，重启生效）**：让 Niagara 这类第三方桌面
能被设成默认桌面，**不依赖 `lsp_fix`**（那只是它的副作用，不是它的目的）。国行 MagicOS
把默认桌面锁在荣耀桌面上，两道闸都在 system_server，且第二道以第一道为条件：

1. **特性位短路**：`PackageManagerService#hasSystemFeature("android.software.home_screen")`
   在查特性表**之前**先问 `HwPackageManagerServiceUtils#isUnsupportedFeatrue()`：
   `IS_CHINA && (ro.build.characteristics == "default" || "tablet")` 就直接回 `false`
   （logcat：`<feature> android.software.home_screen is disabled in china area`）。
   `IS_CHINA`（读 `ro.product.locale.region`）和 `CHARACTERISTICS` 都是 **static final**，
   在 system_server 首次加载该类时冻结。HOME 角色可用性、以及设置页过滤第三方桌面时
   那句 `hasSystemFeature` 都吃这一位。
2. **抗恶意软件桌面检查**：`HwAntiMalPlugin#getAntimalProtectionPolicy()` 把请求转给
   系统管家的引擎（`AntimalServicePlugin` → `ge`），引擎判定顺序是：区域身份 →
   `ro.product.antimal_protection` → `hasSystemFeature("android.software.home_screen")`
   ——**为真立刻 `protectresult=0` 放行**（日志 "Support home screen."），连云控白名单
   都不查。取不到引擎结果时 `LAUNCHER` 类型默认返回 1（禁止），所以第一道闸必须先打开。

于是只需要一根杠杆：`post-fs-data` 在 zygote 之前把 `ro.build.characteristics` 临时写成
`phone`，让 system_server 把 `home_screen` 冻结成「支持」；locale / 区域身份一律不动，
与 `lsp_fix`、`region_mode` 互不影响。

还原交给独立脚本 `tph_restore.sh`：`post-fs-data` 在掩码后立刻用 `setsid` 拉起（zygote 还没
起，这是唯一能赶在 system_server 建显示引擎之前的机会），`service.sh` 再拉一次兜底，
`.tph.done` 保证幂等。脚本以 0.1s 粒度用原生 `service check package` 等 PMS 发布（不启
JVM），随后发一次 `cmd package has-feature android.software.home_screen`——这一问既是掩码
生效的证明，也强制 `HwPackageManagerServiceUtils` 完成静态冻结（若此前没人触发过），
读完立刻还原。读到 `true` 说明放行已冻结、本次开机有效；读到 `false` 说明掩码没落上。
两种情况都写进面板状态。

- 为什么写 `phone` 而不是别的值：本 ROM 里该属性的消费者都把它当「手机」——多数是
  `"phone".equals(...) || "default".equals(...)`（`HwActivityManager`、
  `HwActivityTaskManager`、`ActivityRecord`、`CrossDeviceManager`、各 wm 的 `IS_PHONE`），
  其余是 `tablet` / `tv` / `mobiletv` / `watch` 判断，`phone` 一个都不匹配，行为与
  `default` 等价。
- 代价：`DataUtils.IS_PHONE` 是全仓唯一的严格 `"default".equals(...)`，它门控显示引擎的
  推荐胶囊接收器（护眼/视频增强/SDR+/自动亮度提醒）。还原点是 PMS 发布之后，通常早于
  `DisplayEngineService` 的构造（`startOtherServices` 的 `setupHwServices`），所以一般
  无感；但这场竞争没有硬保证——若还原晚于该类初始化，本次开机少掉这些推荐胶囊，
  重启（或关掉开关再重启）即恢复。面板状态会标出是 `feature=true` 还是 `false`。
- 实测边界：属性区每次开机由 init 重建，关掉开关重启即恢复出厂身份；卸载模块时
  `uninstall.sh` 也会还原。开关切换要重启才生效（冻结值已定），和 `region_mode` 同理。
- 与 `lsp_fix` 的区别：`lsp_fix` 改 locale，会连带 eSIM EID 校验、COTA、铃声等区域化
  行为；本选项只碰设备形态位，且只在开机前几秒存在，系统起来后属性即还原。

## VoLTE 解锁（`volte_fix`，默认开）

国行 ROM 的 telephony APN 库只给 CN 运营商配了 `type=ims` 行，很多海外运营商
（实测 au/KDDI 44054）一行都没有 → IMS PDN 不建立 → MMTEL 无法注册。在 VoLTE-only
网络（日本三大运营商已停 2G/3G）上等于没有电话/短信，且 CS 域永久 `NOT_REG_SEARCHING`
反复搜网、空耗基带。排查确认门不在代码层：设置开关、运营商配置、平台总闸三条件全过，
缺的是数据层一行 `type=ims`。

守护进程按在插 SIM 的 `operator numeric` 检查 `content://telephony/carriers`，缺失才
插入（`apn=ims`，IPV4V6）；仅在 numeric 集合变化（换卡）时复查；首次实际插入后自动
切一次飞行模式重建 DataProfile（开机阶段，用户无感）。不动已有行，CN 卡零操作；
卸载不删除已插入的行（幂等数据，无害）。

## 相机修复

- **扫码糊 / 对焦拉锯（`qr_fix`，默认开）**：该 ROM 对 QR/文档场景无专用对焦设定，
  AF 评分多峰导致拉锯；主摄 6 帧 RAW 管线又对码场景启用 QRFUSION 多帧融合
  （`facemaskconfig.xml` 算法槽 5），焦平面不一致时融合对齐失败 → 重影糊。模块用
  去掉 QRFUSION 条目的 `facemaskconfig.xml` 在 `post-fs-data` 阶段 bind mount 覆盖
  `/odm/etc/camera/airaw/facemaskconfig.xml`。代价：码场景暗光多帧降噪略降。
- **过曝 / 高光（`smartae_target`，默认 185）**：主摄 SmartAE 的 AE 亮度目标出厂 200，
  且六个 variant 同值；高光恢复 HLR 出厂即关 → 高对比场景直接溢出。模块从出厂原文
  重建目标文件（只改 `<Target>`，共 3 处）并 bind mount 覆盖
  `/odm/etc/camera/smartae/back/SmartAE.xml`。取值：**200=出厂，185=默认，
  170–195=合理区间**；低于 ~170 室内/暗光人脸发灰闷；0=关闭。只做后置主摄。
- **锐化档位（`sharpen_level`，默认 2）**：v2.0.0 那版改的是 HDR+ 的 `hdrp_mc.xml`
  细节回加，实机 A/B 证明无效（这条管线不读那些列），已退役并从旧安装自动卸载。
  真正的后置主摄锐化在 MTK ISP 的 EE 阶段：`libispfeature_mtkcam.v4l2.so` 的
  `Smooth_EE` 从 `ISP_param.db` 的 `isp_ee_Param` 取 H1/H2/H3_GN 与
  MASTER_GN_POS/NEG，按 ISO 块插值后打包给 EECNR；`ISP_info.db` 里拍照默认
  （Feature 73）、LPNR、MFNR、AIISP 全部指向同一个 EE NVRAM group，所以改一处
  覆盖所有后置拍照路径。模块按档位把 H1_GN 与 MASTER_GN_POS/NEG 按 ISO 块同比
  缩放（保留各块相对强弱，H1 封顶 31），出厂库 sha256 校验通过后以 4096B 页补丁
  写入 /data/adb 副本并 bind mount——此 ROM 没有 sqlite3，所以不做 SQL UPDATE。
  取值：**0=关（出厂），1=×1.25，2=×1.5（默认，已实拍标定），3=×2.0，4=×2.5**；
  档位越高噪点/颗粒越明显，3/4 档未实拍标定。固件库 sha256 不符时完全不动。
- 前置美颜降幅（`beauty_cut`，默认 30）：按白名单整数强度曲线缩放
  `/odm/etc/camera/hwbeauty/front/hwbeauty_params.xml` 与 `hwbeauty_params_lp.xml`，
  分别覆盖前置人像与拍照页自拍；只动磨皮/瘦脸/大眼等效果行。0=出厂，10–50=合理区间，
  封顶 90。
- **超广角 0.7x 暗光太暗（`uw_exp_ms` / `uw_iso_gain`，默认 910ms / 100%）**：
  这台 ROM 的相机 App 不给超广角挂多帧夜景——0.7x「夜景模式」实拍 EXIF 与普通拍照
  完全相同（200ms / ISO4000 / SceneCaptureType=42），主摄夜景则是 7×130ms（应用日志
  总曝光 0.91s）。所以只能单帧：曝光时间与 ISO 增益二选一或组合。模块从工厂文件
  重建两份 payload 并 bind mount：
  1. AE pline 311（`calxncy_m030_UW_SN`，17 个锚点）只把最暗锚点的 eMax 从 200ms
     抬到 `uw_exp_ms`；`uw_iso_gain` 缩放全部锚点的 isoMin/isoMax。
  2. `libmtkcam_metastore.so` 里 4 处 `mov w8,#5`（target fps）按档位改成 2
     （200–499ms）或 1（500ms+），因为 3A 的曝光上限是 `1e9/fps-46ms`
     （fps5=199.954ms）。
  取值：`uw_exp_ms` 0=关（出厂 200ms）/ 150–999ms，默认 910ms；`uw_iso_gain`
  100–250%，默认 100%。**优先不偏色就保持 ISO 100%**：实测 160% 时 AE 用 ISO6400
  换掉曝光（910→700ms），亮度只到 luma 33.5，且 R/G 2.71（主摄夜景参考 1.75–2.01）；
  910ms/ISO4000 单帧实拍 0.9100015s、luma 26.0、R/G 1.58。目标亮度参考主摄夜景
  luma 42.5–43.1，但单帧 + 不同视场不可能完全等价，这是物理上限。
  两个工厂输入的 sha256 固定（DB `8e271ec3…`、SO `8e593aff…`），固件不匹配则完全
  不改。`.so` 只在 `camerahalserver` 启动时映射，改动会重启 HAL，重开相机生效；
  不改分区、不动 dm-verity，0=卸载还原。
- 相机改动全部是 bind mount：不改分区、不动 dm-verity、不影响 AVB；关开关或卸载
  即 plain umount 还原，重开相机生效。紫边（CAC 横向色差）在加密 tuning 内，
  AP 侧无明文抓手，只能靠降锐化 + 压高光间接缓解。

## eSIM 修复（`esim_fix`，默认关；v2.4.0 合并原 `eid_guard`）

一个开关同时驱动两半：① EID 校验旁路（native splice，本节上半）；② 电子围栏去除
（内置 libxposed hook APK，见下方「电子围栏去除」）。升级时旧 `eid_guard=1` 会自动
迁移成 `esim_fix=1`。

### ① EID 校验旁路

反馈：卡 2 被禁用并弹 `com.hihonor.dsdscardmanager/.OemEidMismatchDialogActivity`
（「当前使用的非法 eSIM 无法与设备匹配，已将该卡禁用」）。链路是
`UiccController#broadcastSimStateChanged` → `HwUiccControllerReference#checkCardEid`
→ `setSimPowerStateForSlot(slot, 0)` + `SIM_STATE_CHANGED` 带
`oem_eid_mismatch_power_down` → 由 CardManager 起那个对话框。

`checkCardEid` 只在**两个 EID 都非空且不相等**时才禁用；所以让 oeminfo 侧的 EID
读数为空，整条路径就不触发。Java 只通过 native `getOeminfoEidInner(int)` 读这个
值，它就是 `/system/lib64/liboeminfoInf_esim.so` 里的静态函数
`NativeGetOeminfoEid`（0x1308；该符号不导出，由 `JNI_OnLoad` 注册，地址取自
`.gnu_debugdata` 里的 mini symtab）。模块自带 8 字节
`mov x0,#0` + `ret`，把 JNI 返回变成 NULL jstring，`TextUtils.isEmpty()` 读作空。

- **这一半不需要 LSPosed**：投递方式和相机旋钮一致——出厂 lib sha256
  （`02fa215f…`）校验通过才生成 /data/adb 副本、splice、按目标原生标签
  `system_lib_file` chcon，再 bind mount 覆盖 /system 原件。不改分区、不动
  dm-verity，关开关或卸载即 plain umount。
- **代价（这就是默认关的原因）**：`getOeminfoEid()` 还有第二个消费者
  `HwPhoneService.getEid()` → `HwEuiccControllerEx.sendEidAndActivationCodeToRil()`，
  它把机器 EID 连同激活码作为 RIL 1008 送给调制解调器。开启状态下 EID 为空，
  **给国内运营商的合法 eSIM 输激活码/扫码添加会失败**：先关闭本选项并重启，
  添加成功后再打开。实体 SIM（插卡）不走这条流程，不受影响。
- 生效时机：该 lib 到第一次 SIM 状态变化才被映射（本 ROM 开机时无人映射，实测），
  所以面板开关重载守护即生效；若本次开机已经弹过那个框，需要重启。
- 只挂 64 位 lib：这段校验跑在 `com.android.phone`（64 位）。
- `region_mode=海外` 是零补丁的替代路径（`IS_CHINA_REGION` 是 static final 的
  locale 门，第一道门就返回 false），代价是整个国行身份变海外。
- 固件升级后出厂 sha 不匹配 → 状态 `unsupported`，完全不动该 lib。

### ② 尝试去除电子围栏（效果待社区验证）

> 尝试修复：真机（LDY-AN00 / MagicOS 11）只验证了模块自身正常——开关 on/off 驱动
> EID 挂载与 hook APK 装卸往返干净、面板读数正确、无回归无崩溃。围栏是否真绕过、
> 纯切换「System busy」真因，均需有海外 eSIM 的社区用户反馈，未在此拍板。

反馈：「之前国内还有电子围栏，装 eSIM 需要模拟位置，能去除吗」。链路是 LPA
（`com.hihonor.esimservice`）下载/激活 profile 时调 `e.checkLocationAndOperator(String)`：
它先 `getCurrentArea()`——读注册 PLMN（`460` 开头判国内）+ 经 HiGeo binder
（`com.hihonor.lbs` `IHonorHiGeoService` tx85）拿 GPS 定位，再用 `InOutChinaUtil`
（Java，`china.geojson` 多边形）判境内外。对**海外 profile**（非国内运营商、
profileMcc≠460）：area==1（境外）才放行返回 0，area==0（境内）返回 1 拦截
（`onDownloadSubscription` 见 ≠0 即回 290 拒绝）。所以人在国内装海外 eSIM 会被拦，
社区靠模拟位置把 area 骗成 1。

- 修法：模块内置一个 libxposed hook APK（`esimhook/esimfix.apk`，包名
  `com.tamer.esimfix`，作用域 `com.hihonor.esimservice` + `com.hihonor.ouc` +
  `com.android.systemui`；后两者给「参数更新去自动重启」与「指纹解锁成功短震动」用），把
  `e.checkLocationAndOperator` 直接短路成 `0`，整条 GPS/HiGeo/PLMN 判定都不再跑。
  这是 Java 系统应用内的逻辑，纯 root 的 bind mount 够不着、重签又被禁，所以只能
  走 hook。`esim_fix` / `para_reboot_fix` / `ota_check_fix` / `fingerprint_vibrate`
  任一为 1 时守护进程开机后 `pm install`，全关时 `pm uninstall`，卸载模块也会一并卸掉它。
- **一次性手动步骤**：在 LSPosed 管理器里把「系统修复 Hook (HonorSchedulerUnlock)」
  模块**启用一次**（作用域已预置 `com.hihonor.esimservice`、`com.hihonor.ouc` 与
  `com.android.systemui`，
  `staticScope=true`）。启用后重启对应应用进程或重启手机，hook 才注入。面板状态
  行会提示这一步。
- 类名 `e` / 方法名 `checkLocationAndOperator` 按此固件构建钉死；固件升级混淆漂移
  时 hook 会记一条 ERROR 日志（`obfuscation drift`）并放行原逻辑，不会崩。
- **关于「切换不了 / System busy」**：纯切换（profile 详情页的 Enable 开关）走
  `EuiccManager.switchToSubscription` → `EuiccController` → `EuiccCardController`
  → `EuiccPort.switchToProfile`（纯 ES10），**五层都没有位置/区域门**；
  `onSwitchToSubscriptionWithPort` 只有 OTA 门 `q()`，无 area 判定。
  「System busy. Try again later.」是 `ProfileDetailsFragment.onSubscriptionError`
  对**任何 result≠276** 的通用兜底文案（276 才显示 PPR1 专用文案），真因只在
  logcat 的 `onSubscriptionError result=` 码里。因此反馈里的「切换」大概率指
  下载/激活流程（受围栏门控，本开关已修）；若确为纯 Enable 切换失败，需抓
  `result=` 码再定位，目前未拍板。

## 参数更新与 OTA 完成去自动重启（`para_reboot_fix`，默认开；v2.4.7）

反馈：MagicOS「参数版本」冷更新完成后弹「参数新版本已更新完成，将在 20 秒后自动
重启设备生效」（剩 13 秒出现在界面），倒计时到 0 直接自动重启。只点「稍后」治标，
下次冷更新仍会来。

反编译设备版 HnOUC（`com.hihonor.ouc` 18.0.4.115）确认链路：冷更新成功后
`l8.b.g(List)`（ColdResult）写 prop 并检查 `r8.a.b().e()`；该 getter 读 SharedPreferences
`com.hihonor.ouc_preferences.xml` 的布尔键 `PARA_IS_FROM_DIALOG_UPDATE`（粘性 true，
多处手动弹窗/列表/通知动作会 `T(true)` 写入）。为 true 时走 `a8.f.a(DialogType.COUNTDOWN).i(ctx)`
→ `a8.e` 倒数对话框（`f161c=20`，每秒减一，<=0 调 `a5.f.a(ctx)`）→ `PowerHelper`
异步 `PowerManager.reboot("ota")`；为 false 时只发 `NotifyType.RESTART` 通知，由用户
自己点重启。

- **修法 ① 参数冷更新**：同一个内置 libxposed hook APK 加挂 `com.hihonor.ouc`
  作用域，在 `MainHook` 里 hook `r8.a.e()` 的布尔返回值恒为 `false`（只改该键的
  读取），冷更新只发 `RESTART` 通知，不弹 20 秒倒数对话框。
- **修法 ② OTA/VAB 完成自动重启**：同一 APK 再加一组线程局部护栏（`otaAutoFlow`）：
  1. `a5.f.a(Context)`（PowerHelper，唯一 `PowerManager.reboot("ota")` 落点）：护栏
     为 true 时跳过 reboot，其余情况原样执行；
  2. `kh.p.C(String)`：来源为 `auto`（VAB 倒计时超时等）或 `nightupdate`（夜间升级）
     时置护栏后继续执行其清理逻辑，只让内部 `a5.f.a` 的 reboot 被跳过；
  3. `kh.p.E(String)`：仅在护栏内整次拦截其误传的 `"manul"`（`z6.a.m()` 强制升级
     分支；因 `E` 在融合更新开启时会转异步 `k3.y`，护栏内直接拦截最稳，且手动点击
     的 `"manul"` 不在护栏内不受影响）；
  4. `z6.a.m()`（ManualUpgradeManager#handleVabReboot，热安装完成后的 VAB 收尾）与
     `a7.a.a()`（DirectReboot，直装完成后的重启路径）：置护栏包裹整段调用，保留状态
     更新/清理，只跳过最后的重启（`m()` 锁定分支的 `E("manul")` 由第 3 条直接拦截）；
  5. 手动重启按钮、通知栏「立即重启」、回滚、YOYO 指令、`a8.n` 回滚回调等不处于护栏
     内，`kh.p.C("manul")`/`kh.p.E("manul")` 与 `a5.f.a` 全部放行；恢复模式重启
     `a5.f.c(Context)`（进 recovery 安装）未动；COTA 的 `g7.k.C` 与手动「重启安装」
     共用同一函数、`g7.j` 20 秒自动安装对话框点击/超时也走同一路径，无法可靠区分，
     保守未碰。参数更新倒计时弹窗因 ① 已不再出现。 125 的 66MB 系统重要补丁包（hotpatch/cold patch）安装完成后调用 `w6.e.B()`（InstallUtils 的 `countdown_dialog` 20 秒倒计时，超时调 `kh.p.E("auto")`），v1.5.0 起直接跳过 `w6.e.B()`，不弹倒计时也不自动重启（需要重启时由用户从 root 管理器手动重启），`kh.p.E` 的 auto 来源也一并纳入护栏。
  `para_reboot_fix=1`（默认）时守护进程开机后 `pm install -r` 该 APK，面板可随时改回 0；
  一次性在 LSPosed 管理器把「系统修复 Hook (HonorSchedulerUnlock)」启用一次并重启
  HnOUC 进程生效（作用域已预置 `com.hihonor.esimservice` + `com.hihonor.ouc` +
  `com.android.systemui`）。
- **设计边界**：类名/方法名（`r8.a` / `kh.p` / `z6.a` / `a7.a` / `a5.f`）按此固件
  混淆名钉死，固件漂移时每个 hook 独立打 ERROR 日志并放行原逻辑，不会崩也不会互相
  阻断。COTA 流程与 recovery 重启刻意保留原样，以免误伤用户主动「重启安装」。
- 实测：LSPosed verbose 日志可见 `com.hihonor.ouc` 与 `com.hihonor.characterupdateservice`
  两个进程均 `hook installed: com.hihonor.ouc/r8.a.e -> false` 及
  `hook installed: OTA auto-restart guards (kh.p.C/E, z6.a.m, a7.a.a, a5.f.a; manual restart untouched)`；
  已把设备上残留的 `PARA_IS_FROM_DIALOG_UPDATE=true` 重置为 `false` 作兜底。
  真实参数冷更新/OTA 完成时是否无自动重启、以及手动重启按钮是否正常，需真机复验。

## 指纹解锁成功短震动（`fingerprint_vibrate`，默认开；v2.4.7）

需求来自同作者的 HonorMarketTamer（「指纹解锁成功时短震动」）。先核对设备当前
MagicOS 11（11.0.0.117）的 SystemUI 反编译与资源：系统原生**没有**指纹解锁成功震动，
只有「指纹识别失败时振动」——`KeyguardUpdateMonitor` 在 `onAuthenticationFailed` /
`onAuthenticationError` 路径调 `HwAbsVibrateEx.getVibrator().setFingerUnlockFailHwVibrator()`，
受 secure 设置 `fingerprint_failure_vibrating_reminder_db`（默认 1）控制；成功路径
`onFingerprintAuthenticated(int,int)`、`HwFingerprintUnlockController`、
`FingerprintUnlockController`、`KeyguardViewMediator`、`BiometricUnlockController`
均无震动调用；Settings/SystemUI 资源中也没有对应的成功震动开关或文案（Settings 里
只有「指纹识别失败时振动」「熄屏下，指纹解锁失败时振动」）。

- 修法：复用内置 libxposed hook APK（`esimhook/esimfix.apk`，v1.8.0），不再新装第二个
  LSPosed 模块。`MainHook` 新增 `com.android.systemui` 作用域分支，hook
  `com.android.keyguard.KeyguardUpdateMonitor#onFingerprintAuthenticated(int,int)`：
  先 `chain.proceed()` 放行系统解锁流程，返回后取自实例 `mContext`，反射
  `getSystemService("vibrator_manager")` → `getDefaultVibrator()` →
  `VibrationEffect.createOneShot(20, -1)` → `vibrate(effect)`；失败则兜底旧
  `vibrator` 服务 `vibrate(long[]{0,20}, int[]{-1})`。全程 `try/catch` 静默降级，
  震动失败只打 WARN 日志，不影响解锁（与 HonorMarketTamer 的 `FingerprintVibration`
  同一锚点与逻辑；`KeyguardUpdateMonitor` 是成功回调入口，失败/错误走另外的回调）。
- 开关：`fingerprint_vibrate=1`（默认开）。面板切换写入 conf 后由守护进程同步到
  `persist.sys.hsu_fp_vibrate`（0/1）；hook 每次解锁时读取该属性决定是否震动，所以
  面板开关无需重启 SystemUI 或手机即可生效。`uninstall.sh` 会删除该属性。
- hook APK 安装条件扩为 `esim_fix` / `para_reboot_fix` / `ota_check_fix` /
  `fingerprint_vibrate` 任一为 1；四个都关时 `pm uninstall`。APK 的 `scope.list`
  现包含 `com.hihonor.esimservice` / `com.hihonor.ouc` / `com.android.systemui`。
- **一次性手动步骤**：在 LSPosed 管理器启用「系统修复 Hook (HonorSchedulerUnlock)」
  并确认作用域勾选 `com.android.systemui`（`staticScope=true` 已预置；若模块此前已启用，
  APK 升级后 LSPosed 未自动补上新作用域时需手动勾选一次），然后重启 SystemUI 进程或
  重启手机。真实指纹解锁震动需在设备上由用户用手指实测确认。

## 外放暂停→恢复破音修复（`spk_resume_fix`，默认开；v2.5.2）

现象（酷安反馈，LDY-AN00 外放）：播放中暂停、再恢复播放的瞬间，起音出现约 300 ms 的鼓包/破音，
帖子实测四频复合音 6 次暂停恢复的起音峰值约为稳态 3.5–3.7 倍（+10~11 dB），首次播放峰值比只有
1.04；一加 13T 对照 5 次为 1.04–1.15 倍。

**v2.5.0/2.5.1 的结论已证伪**：最初从本地镜像静态推断是 MTK BesLoudness
`PlaybackDRC_AudioParam.xml` 的 `DRC_Gn`（Music +12 dB / Ring +24 dB、0x20 慢 attack 325 ms），
并在 v2.5.1 修正挂载路径覆盖 `/odm/etc/audio/audio_param_tfa986x/` 等全部 7 个位置。但干净实机
A/B（同一 1 kHz 恒幅 WAV、MiXplorer 官方版、PC MOTU 麦克风固定位置、每次切状态都重启音频 HAL）
证明：

- 音频 HAL 进程映射里没有 `libaudioloudc.so` / `libaudiocompensationfilter*.so` /
  `libbessound_hd_mtk_vendor.so`；`AudioParamOptions_vext.xml` 中 `MTK_BESLOUDNESS_SUPPORT="no"`，
  `persist.vendor.audiohal.besloudness_state=0`，HAL 日志显示走 SmartPA 路径并 `bypass aurisys`。
  即使临时把选项改 `yes`、属性设 1 重启 HAL，BesLoudness 库也不会加载。`DRC_Gn` 在本机是死参数，
  置零与出厂录制包络完全一致。相关文件和挂载逻辑已在 v2.5.2 删除。
- 真正可复现的差异（出厂参数）：MiXplorer 真正首次播放包络平直（峰值约 1.04×）；暂停→恢复后
  前 100–150 ms 出现明显鼓包，1 kHz 满幅音在音量 4/10/16 下峰值约 1.5–2.3× 稳态（+3~7 dB），
  MT Manager 同样复现；Honor 音乐因暂停即销毁 AudioTrack 表现为慢淡入。
- **根因：Honor SWS/Xisten 外放后处理被 `ro.config.swsAlwaysActiveForSPK=true` 强制常驻。**
  在隔离掉其它媒体会话、只保留 MiXplorer 的对照中：
  - `ro.config.swsAlwaysActiveForSPK=false`（`msc.config.sws` 保持 `true`）后，音量 4 下恢复起音
    峰值比从 1.62× 降到 **1.03–1.05×**，与首次播放一致；音量 10 下从 2.3× 降到约 1.45×
    （与首次播放的普通起音边沿一致，不再有 SWS 特有的慢鼓包）；稳态输出约回升 4 dB。
  - 仅把 `msc.config.sws=false` 也会去掉鼓包，但会关掉所有输出的 SWS；改 `ro.config.swsAlwaysActiveForSPK`
    只针对外放，耳机/蓝牙等其它输出保留 SWS。
- **修法**：`audiofix/apply.sh` 用 KernelSU `resetprop -n` 设置
  `ro.config.swsAlwaysActiveForSPK=false`（开）/ `true`（关/卸载），不写分区、不动 dm-verity。
  - 开机：`post-fs-data.sh` 在 audioserver 启动前以 boot 模式设置，冷启动即生效；
  - 面板切换：`service.sh` runtime 模式检测属性值变化后自动 `kill -9` 音频 HAL 与 audioserver，
    init 会立刻拉起新进程读取新属性，无需重启手机；属性未变时不做任何重启；
  - 面板主页开关「外放暂停→恢复破音修复」。
- **代价/效果**：关闭 SWS 外放常驻后，外放音效（EQ/立体声扩展等）与音量曲线恢复到未强制 SWS
  的路径，同音量档稳态响度约高 4 dB；其它输出不受影响。原帖的 3.5–3.7×/+10–11 dB 在本机同条件
  下只测到 1.6–2.3×（与音量、内容有关），但“首次播放平直、恢复鼓起”这一特征及 SWS 开关的因果
  已由实机对照确认。

## 触控采样率常驻满血（`touch_rate_fix`，默认开；v2.6.0）

起因：社区反馈“华为系只有开游戏模式+高性能模式才有满血触控采样、平时不跟手”。在 LDY-AN00
（MagicOS 11.0.0.125 / Android 17）上实测与静态确认：

- **默认与上限**：TSA 运行时参数里默认扫描率 `prm+0x12ae = 120 Hz`，该机型的扫描率表为
  `120 / 180 / 240 / 300 Hz`（`TSA` 内存中 4 项，最高 300 Hz；`/vendor/firmware` 里的
  `360hz` 文件本机型未启用）。高采样游戏场景位（`scenario & 0x4`）触发
  `TSA_ScenarioProcess` 走高采样分支，把运行时扫描率设为 `prm+0x12b0 = 300 Hz`。
- **原厂不会自动拉高**：实机把游戏 `com.shenlan.m.reverse1999` 拉到前台（Game Assistant 已识别
  游戏），`THP_GetScenarios` 仍为 `0x1`，运行时扫描率仍 120 Hz；Game Assistant 的「触控采样率」
  由 `ITouchservice` V2 支持位控制，本机 `checkGameTpEnableV2` 返回 `0x0d`（支持触控增强/滑动
  灵敏度/边缘响应，**不含采样率位 0x2、陀螺仪两位**）。原厂只通过 `SetTouchExpandFeature` 发了
  `set_touch_expand_feature+16+0`（touch expand feature 16），属于普通触控增强，不改扫描率。
- **模块做法**：`touchfix/thpctl`（经 `libthpinterface.so::thp_runCommand` 调 aptouch_daemon）
  发送 `THP_EnableScenario` / `THP_DisableScenario` 置/清场景位 0x4；不启用 `THP_SetAppFeature`
  （那会置 app feature 并屏蔽打字/DAE 等场景位），不改任何分区。实机验证：
  - 置位后 `THP_GetScenarios` = `OK#5`，TSA ctx `scenario=0x5`、`appfeat=0`，运行时扫描率
    `120 → 300`；清位后回到 `OK#1` / `0x1` / `120`。无需重启，aptouch 守护无需重启。
  - 打字场景位（bit1）与其它 DAE 场景位保留；若 DAE/系统重写场景掩码，守护主循环会补位
    （充电时约每 3 s、电池约每 10 s 一次，已置位时 `thpctl ensure` 只做一次只读查询、不写状态）。
  - **耗电**：该位只改变触摸激活帧的扫描率；不触摸/息屏时触控 IC 仍走原有 idle/doze。实机
    `power_time` 计数器对比（同一次守护会话内强制 300 Hz vs 120 Hz，各静置 10 s）：
    `Active` 增量均为 0、`Idle` 增量一致（均约 9.1 s 计数/10 s），说明常驻高采样不改变空闲
    耗电；代价仅落在手指触摸期间（触控 IC 扫描/SPI/中断按 120→300 Hz 上升，具体 mW 需手指
    持续按压+外部电流表才能标定，本机未做该破坏性实测）。
- **开关**：面板主页「触控采样率常驻满血」。关闭即清 0x4 回 120 Hz；卸载脚本也会自动清位。
  实现位于 `touchfix/apply.sh` + `touchfix/thpctl`（源码 `touchfix/thpctl.c`）；注意可执行文件
  需从 `/data/local/tmp/.hsu_thpctl` 运行（Android linker 对 `/data/adb/modules` 下的可执行
  文件使用不含 `/vendor/lib64` 的受限命名空间，dlopen 会失败）。

## 一键解锁（`unlock/apply.sh`，WebUI「解锁/OTA」页）

面向已取得临时 root（GhostKey / GhostLock 等）的荣耀 Magic8 Pro Air（LDY-AN00 / `HNLDY-M` /
`mt6993`）的全版本一键双槽解锁（MagicOS 10/11 通用，出厂版本至今均可用；已实测
`11.0.0.110` / `11.0.0.117`）：**不开 misc 切槽、不进 fastboot**，在 Android 正常开机状态下
把解锁版 `preloader` + `lk` 一次性写入对槽与活动槽。不按系统版本白名单拦截，预检以机型/设备/
平台、misc 现场、分区几何与镜像 sha256 为准。

- **写入顺序**：对槽 `lk` → 对槽 `preloader` → 活动槽 `lk` → 活动槽 `preloader`；
  每步 `dd conv=fsync` 后整分区读回比对大小与 sha256。
- **备份与回滚**：写前把要改的分区备份到 `/data/local/tmp/honor_unlock_kit/backup/<分区>.<sha前12位>.img`
  （同 sha 的既有备份会复用并再次校验）；任一步读回校验失败，按活动槽 preloader →
  活动槽 lk → 对槽 preloader → 对槽 lk 的顺序从备份回滚并读回校验，然后标失败。
- **预检**：root、机型/设备/平台/构建白名单、`sys.boot_completed=1`、电池 ≥30%、
  临时目录可用 ≥128 MiB；读 misc 前 64K 校验 BCB 命令为空、`slot_suffix` 与活动槽一致、
  槽位元数据 magic/版本/CRC32 正确、活动槽 `prio>0 & tries>0 & successful=1`、对槽
  `prio` 严格低于活动槽（存在待生效切槽/OTA 时拒绝）；CRC32 用两个 16 位半字计算
  （v2.7.1：mksh 算术是 32 位有符号，`>>` 为算术右移，原 32 位循环在 CRC 最高位为 1 时
  算错，会把正常 misc 误判为 CRC 不正确）；校验四个分区容量；
  解压并 sha256 校验模块内置 `unlock/lk_unlocked.img.gz`（16 MiB，`44221ecc…`）与
  `unlock/preloader_unlocked.img.gz`（8,056,832 B，`4c93eb3c…`）。
- **写保护（安全修正版）**：仅对本次需要写的分区处理——先记录进入前原始 `getro`/sysfs `ro`，
  再 `blockdev --setrw` 并读回；`preloader_raw_*` 若被 dm-linear `-ro` 包住，严格校验单条
  linear 表（start=0、len=15736、offset=648、底层非 loop/dm）、dm 名白名单后 `dmctl replace`
  临时重建为可写并复查 `blockdev --getro==0` 与 sysfs `ro==0`。**已删除 v2.7.2 的裸 LUN 直写
  后备**：`dmctl replace` 失败或重建后仍只读立即在 `prepare_rw` 零写入中止，绝不绕过 dm
  只读层直写物理 LUN。所有被我们解除过只读的分区都会登记标记，在最终读回校验后、回滚后、
  `EXIT` trap 以及 `HUP/INT/TERM` 信号中断路径统一执行 `blockdev --setro` 恢复只读并复查
  `getro=1` + sysfs `ro=1`（恢复失败在状态消息和 stderr 显式告警）；写入前 `write_one` 再次
  拦截只读或 loop 目标，回滚 `restore_one` 同样保护节点。
- **与 OTA 静态源哈希保护（`ota_native_fix`）的冲突**：布防后 by-name `lk*` /
  `preloader_raw*` 被指向只读 loop（真实节点为 `.hsu-real`）。本工具若检测到虚拟化：
  物理四分区已全是解锁镜像则直接报 `already` 不写入；否则拒绝并提示先在主页关闭
  「OTA 静态源哈希保护」开关（关闭会恢复真实 by-name 链接），再执行一键解锁。
- **不自动重启**：全部写完后只提示用户确认电量充足后自行重启；下次开机应出现荣耀解锁黄字。
  重启前请勿断电、拔线。若解锁任务中途掉电/重启，`service.sh` 开机时会把残留的
  `running` 状态清为 `failed/interrupted`。
- **后端与状态**：WebUI 点击按钮 → `webui_ctl.sh unlock start` → `unlock/apply.sh start`
  后台 worker 执行并把 `state/step/msg/ts` 原子写入 `/data/adb/honor_charge_unlock/unlock/status`，
  前端每秒轮询状态直至完成/失败（避免 KSU `ksu.exec` 12 秒桥接超时）；并发任务用
  `unlock/lock` 互斥，重复点击返回 `ERR busy`。

## 安装

- KernelSU：管理器刷入 zip，或 `ksud module install honor_charge_unlock-<version>.zip`
- Magisk：管理器刷入 zip
- 重启后生效（`service.sh` 在开机完成后自启守护进程）

## OTA 增量包校验去除、preloader 只读屏障守护与静态源哈希保护（`ota_check_fix` / `ota_wp_fix` / `ota_native_fix`，默认开；v2.4.7）

`ota_check_fix` 复用内置 libxposed hook APK（作用域 `com.hihonor.ouc`），先按 HnOUC 18.0.4.115（117）反编译锚点：

- `r9.w1#x2()` 固定返回 `"upgrade"`（增量包类型），`b7(ZZ)` 固定 `true`；
- `h0()` / `q8(String)` / `K5()` / `X4()` / `n4()` 固定 `false`，`e6()` / `f6()` 固定 `true`（OVMODE verify_fail、root hotapermit、hwinit hash、data cust、verity 判定全部放行）；
- `r9.g3#c()` 固定 `false`（PayCenter/trustspace root 判定），`lb.j0#w(String)/o()/l()` 固定 `false`（HnUpdateService 侧副本）；
- `DependCheckInfo` 的 VerifySuccess 字段由上述方法派生，随之全部为通过；每个方法独立 hook，固件漂移会在 LSPosed 日志里单独打 ERROR，不会互相阻断。

**125 适配（`11DLDLD125C00E125`，v1.8.0 / code 11，APK sha256 `0a60fdca…`）**：从设备拉取实际 125 自带 `HnOUC.apk`（18.0.4.126）用 jadx CLI 反编译核对，并与 125 的 LSPosed 实测日志对照：

- 混淆重排：`r9.g3` 在 125 变成 `ParseUtils`（与 PayCenter 无关）；PayCenter/trustspace root 判定 `isRootedByUserForPay` 的 `public static boolean c()` 搬到了 `r9.i3.c()`（HnOUC，被 `DependCheckInfo` 与 `r9.w1` 调用）和 `lb.i0.c()`（HnUpdateService 副本，被 `gk.f0` 调用），两者实现与 117 的 `r9.g3.c` 相同（`Settings.Secure.getInt(...,"is_trustspace_enabled",0)==1` + `SystemPropertiesEx.get("persist.sys.root.status")` 非空且 != `"0"` + trustspace 安装）；
- `lb.j0.w(String)` 在 125 改名为 `lb.j0.x(String)`，逻辑不变（`h0.i(str)` 后匹配 `^verify_fail`）；同类的 `o()`/`l()` 名字与签名未变；
- `r8.a.e`、OTA auto-restart guards、`r9.w1` 的 9 个方法、SystemUI `KeyguardUpdateMonitor#onFingerprintAuthenticated(int,int)` 在 125 日志里均已成功安装；`HnESIMService.apk`（13.0.0.128）中仍为默认包类 `e#checkLocationAndOperator(String)`；
- 实现：保留 117 的 `r9.g3.c` / `lb.j0.w` 精确 hook，同时新增 125 精确目标 `r9.i3.c`、`lb.i0.c`、`lb.j0.x`（旧/新固件只存在其一时打 INFO `hook target absent on this build`，不报 ERROR）；两者都缺失时再走同签名扫描与平台 API 锚点兜底（`Settings.Secure.getInt` 对 `is_trustspace_enabled` 返回 0、`SystemPropertiesEx.get` 对 `persist.sys.root.status` 返回 `"0"`），日志打 `hook recovered`；`lb.j0` 无 `boolean(String)` 时打 `hook degraded` 并由已 hook 的 `r9.w1.q8` 覆盖；
- 此前已核对 125 上相机 UW/EE 的 `ISP_param.db` / `ParameterDB_ae.db` / 相关 `.so` SHA256 与 UWA AE、metastore fps、eID 入口、SmartAE 目标偏移均未变化，沿用原参数无需改表；
- **真机动态验证（2026-12-19 18:01，Zygisk Next 1.5.0 + LSPosed 2.2.3）**：重装 Zygisk Next 后 `System server: connected`，esimfix 1.4.1 在 SystemUI 与 HnOUC 均成功注入；`r8.a.e`、auto-restart guards、`r9.w1` 9 项、`r9.i3.c`/`lb.i0.c`/`lb.j0.x`、`lb.j0.o/l`、SystemUI 指纹 hook 全部 `hook installed`（`r9.g3.c`/`lb.j0.w` 仅 INFO absent），并已出现 `ota check bypass fired: r9.w1.x2/q8/X4/n4` 与 `r9.i3.c -> false`；开机稳定无死机（WorkSettingPro/honor_charge_unlock/tricky_store/zygisk-sui 仍禁用）。

**多版本固件漂移适配（D:\magic8proair 的 `10.0.0.160` / `11.0.0.110`，兼容既有 117/125；v1.6.0 / code 9）**：从两个官方固件包提取真实文件核对并逐项补齐：

- **HnOUC 10.0.0.160（23.3 MB 旧版，类名未混淆）**：新增完整 OS10 160 锚点组（`MainHook` 按 `r9.w1` 是否存在自动切换）：参数冷更新 `com.hihonor.android.hnouc.para.utils.a#f()`；重启护栏 `adapter.f#a(Context)`、`com.hihonor.hnouc.vab.util.o#D/F(String)`、`install.manager.a#m()`、`install.reboot.a#a()`、`install.e#B()` 倒计时跳过；校验旁路 `util.q1#E2`→`"upgrade"`、`#r7`→true、`#d0/#F8/#c6/#l5/#y4/#C8`→false、`#y6/#z6`→true，`basemodule.utils.f0#w/p/m`→false、`util.d3#c`/`basemodule.utils.d0#c`→false；SystemUI 指纹 hook 锚点同签名（`onFingerprintAuthenticated(int,int)`）；`HnESIMService` 1.91 MB 旧实现的位置门在默认包 `a#e(String)`，`installEsimHook` 在 `e#checkLocationAndOperator(String)` 不存在时自动回退到该锚点。全部方法名/签名已对 OS10 160 反汇编 smali 逐一核对。
- **HnOUC 11.0.0.110（27.6 MB）**：与 117/125 同为混淆族，现有 13 项校验锚点、`r8.a.e`、重启护栏、`w6.e.B`、`r9.g3.c` + `lb.i0.c`、`lb.j0.w/o/l` 全部存在且签名一致，无需新增分支；`HnESIMService` 仍是 `e#checkLocationAndOperator(String)`。
- **相机/原生库**：`ISP_param.db` 在 160/110/117/125 均为 `15a18414…`（EE 补丁不变）；`SmartAE.xml`/`hwbeauty*`/`facemaskconfig.xml` 在 160 与 110 逐字节一致；`ParameterDB_ae.db` 160=`8e271ec3…`、110/117/125=`8e2b793d…`（两个 pin 与 UWA 偏移均已存在且数值一致）；`libmtkcam_metastore.so` 160=`55696e2c…` 与 OS11 `8e593aff…` 的四个 fps `mov w8,#5` 偏移相同，已在 `service.sh` 新增 `UWA_SO_SHA10` 接受；`liboeminfoInf_esim.so` 160=`02fa215f…`/偏移 0x1308 与 OS11 `2a20d357…`/偏移 0x4308 两个 pin 均已在 `eidfix/apply.sh`，补丁产物 sha 逐一验证通过。
- **UniPerf / PowerHAL**：官方固件里存在 3 套 stock 哈希：`libmtk_wrapper.so` 117/125=`71f76a93…`→补丁 `599043be…`（`libmtk_wrapper.so`）、110=`a56390a6…`→补丁 `59f21c2b…`（`libmtk_wrapper.110.so`）、160=`4825c971…`→补丁 `12c801d3…`（`libmtk_wrapper.160.so`）；`libpowerhal.so` 117/125=`914bd1a9…`→补丁 `52bb670b…`（`libpowerhal.so`）、110=`d58b1730…`→补丁 `438d7040…`（`libpowerhal.110.so`）、160=`37122914…`→补丁 `1712012a…`（`libpowerhal.160.so`）。`post-fs-data.sh` 改为按 `/vendor` 目标 stock sha256 选择对应补丁文件绑定，未识别哈希保持 off；`tools/pack.py` 已纳入六个二进制。
- **再补 OS10 `10.0.0.170`（D:\magic8proair\字库备份_1786069602648 的 super.img）**：从 super 的逻辑分区读取确认这是 `10.0.0.170`：`/version/etc/meta.prop` 的 `ro.comp.hl.product_cust_version=LDY-AN00-CUST 10.0.0.170(C00)`、`/etc/component_version.txt=Version-LDY-AN00-000000 10.0(W.26061101)`、system build date 2026-07-08。它与 160/110 都不同：`HnOUC.apk` 23,777,164 B sha `86b388cc…`（另一套未混淆类名：`util.y1` 的 `J2/D7/j0/U8/i6/q5/D4/E6/F6/R8`、`basemodule.utils.k0` 的 `w/p/m`、`util.k3.c`/`basemodule.utils.i0.c`、`vab.util.q` 的 `E/G`、`adapter.f.a`、`install.manager.a.m`、`install.reboot.a.a`、`install.e.B`、`para.utils.a.f`；`MainHook` 用 `util.q1` 的 E2+F8 与 `util.y1` 的 J2+U8 区分 160/170 两套空壳同名类）；`HnESIMService.apk` 与 160 相同（1,912,718 B sha `1388b4b7…`，仍走 `a#e(String)` 回退）；SystemUI 58,568,916 B sha `12fbe0df…`，KUM 锚点同签名；`libpowerhal.so` 是第四套 stock `fcf898ac…`→补丁 `d6ef00b2…`（`libpowerhal.170.so`，site/偏移同 160）；`libmtk_wrapper.so`=`a56390a6…`（复用 110 补丁）、metastore=`8e593aff…`、eID=`02fa215f…`、`ISP_param.db`/`ParameterDB_ae.db`/XML 与 160 相同。APK 升至 **1.7.0/code 10**（sha256 `d18e1aa97fc51296529c1dc45684c629d72a86b137a99eb879bc617763300b4b`）。
- **再补 OS10 `10.0.0.127`（官方全量包 v741870）**：从远端全量包 manifest 定位并用 Range 懒读取仅抓取目标文件（下载约 126 MiB 而非整分区）：`HnOUC.apk` 23,104,075 B sha `4d1f67a1…`，另一套未混淆类名：`util.p1` 的 `A2`(→`upgrade`)/`j7(ZZ)`(→true)/`Z`/`v8(String)`/`Z5`/`i5`/`v4`/`t6`/`u6`/`s8`，`basemodule.utils.a0` 的 `w(String)/p/m`，`util.c3.c` 与 `basemodule.utils.y.c`（isRootedByUserForPay），`vab.util.o.E(String)`、`install.manager.a.m()`、`install.reboot.a.a()`、`install.d.B()`、`adapter.f.a(Context)`、`para.utils.a.f()`；`MainHook` 增加 `A2`+`v8(String)` 分族识别，APK 升至 **1.8.0/code 11**（sha256 `0a60fddcaaeac6a0e8b8bf0c8eef36749f9f2dc76560e63b1ce6d0955f852043`）。`HnESIMService.apk` 1,912,210 B sha `fc2c3a50…` 仍走默认包 `a.e(String)`；SystemUI 55,036,846 B sha `3931656b…` 的 `KeyguardUpdateMonitor.onFingerprintAuthenticated(int,int)` 同签名。相机/原生：`liboeminfoInf_esim.so`=`02fa215f…` 复用既有 pin；`libmtk_wrapper.so` 新 stock `c986ebff…`→补丁 `libmtk_wrapper.127.so`（sha `74d15f3b…`）；`libpowerhal.so` 新 stock `12b3b089…`（从远端 127 vendor 镜像挂载提取确认）→补丁 `libpowerhal.127.so`（sha `0540a71d…`）；`libmtkcam_metastore.so` 新 stock `de57cf1c…` 四个 fps 立即数在 1334312/1335404/1336880/1337256（比 160 的 4 个点位统一 -1344）；`ParameterDB_ae.db` 新 stock `b24b113a…` 的 pline 311 区域与既有完全一致（新增 pin）；`ISP_param.db` 新 stock `d83c252b…`（1574 行 EE 表）生成整套 `ee_patch/127_lv{1..4}.{bin,txt,sha}`；`hwbeauty_params_lp.xml` 新增 127 原版 `camfix/hwbeauty_front_lp_orig.127.xml`（`44fa679f…`）按目标 sha 切换；`SmartAE.xml`/`facemaskconfig.xml`/`hwbeauty_params.xml` 与 160 相同。
- **保解锁 / 分版本出厂 lk 种子**：解锁 lk 镜像本身是通杀的（`44221ecc…`，字库备份里的 `lk_a/b` 也是这个解锁镜像），但 update_engine 校验源哈希时比对的是**当前系统版本的出厂 lk**，不能用解锁 lk 当源，也不能按大版本假定通用。实测同一 OS11 内 110 与 117 的出厂 lk 已不同：110 固件 `lk.img` 7,978,480 B sha `d1e09f00…`（补零 16 MiB 后 `3b8acb35…`），117 出厂 lk 补零后 `e88fdbc4…`（其前 7,979,008 B 的 sha `58e26bd2…` 与 11-24 110→117 全量包 manifest 的 lk `new_hash` 完全一致），两者相差 201,087 字节；11-24 110→117 真机 OTA 也是用 `3b8acb35…` 作源、切槽后 reconcile 收下 `e88fdbc4…`。OS10 160 固件 `lk.img` 补零为 `cd074f70…`。因此已从固件包生成 `otafix/stock-lk.110.img.gz`（补零 sha `3b8acb35…`）与 `otafix/stock-lk.160.img.gz`（补零 sha `cd074f70…`）。官方远端全量包补齐了两个新版本：从 v741870 的 lk payload（`new_hash c377f29d…`）生成 `otafix/stock-lk.127.img.gz`（补零 sha `02990b97…`），从 v851383 的 lk payload（`new_hash 7d5ea18a…`）生成 `otafix/stock-lk.170.img.gz`（补零 sha `6ccdeb05…`，170 也实测与 160 不同）。`otafix/ota_guard.sh` 按 `ro.build.display.id` 选择：`10.0.0.127`→127、`10.0.0.160`→160、`10.0.0.170`→170、`11.0.0.110`→110，117/125 走默认 `stock-lk.img.gz` 的 `e88fdbc4…`；`tools/pack.py` 已打包全部 gz。
- **未真机验证项**：OS10 127 / 160 / 170 与 OS11 110 的 HnOUC/eSIM hook、110/127/160/170 的补丁 `.so`、127 的相机补丁/EE 页补丁均为离线基于官方固件/远端全量包静态生成与校验（117 输入生成器输出与已上线旧二进制 sha 一致），尚未在对应固件设备上实跑。

`ota_wp_fix` 由 `otafix/apply.sh` 实现（安全修正版：守护 preloader 只读屏障，不再拆 `-ro`）：

- **绝不执行 `dmctl replace` 或 `dmctl` 去 `-ro`**，绝不把任何只读 preloader 改成可写；这是防止外部误写命令（如转义错误的重定向）写穿物理 preloader 的最后一道内核级屏障；
- 无论开关为 1 还是 0（`service.sh` 无条件调用），都会对活动槽 `preloader_raw` 的非 loop dm 节点检查 `getro` 与 sysfs `ro`：若处于只读则确认 `ro`；若被旧版模块拆掉写保护（`getro=0`）则用 `blockdev --setro` **恢复只读**并读回核验；
- 非活动槽 preloader 保持厂商默认状态（厂商默认活动槽 preloader `getro=1`、非活动槽 `getro=0`），不强加改动；`lk_a/b` 只读状态仅检测记录；
- `ota_native_fix` 布防的 loop 或带 `.hsu-real` 的虚拟化 `by-name` 链接一律跳过，绝不对 loop 执行 `setrw`/`setro`；
- 不写任何分区数据、幂等；守护每次启动（开机/面板切换）执行并写状态 `$ST/otawp`。卸载模块时 `uninstall.sh` 同样把活动槽非 loop dm preloader 恢复为只读。

`ota_native_fix` 由 `otafix/ota_guard.sh` 实现（原生 update_engine 源哈希缺口）：

- 背景：HnOUC 把属性 `mscw.hnouc.update_engine.up` 置 `true` 即启动原生 `update_engine`（`/system/etc/init/update_engine.rc`），它会对 OTA 清单里的源分区逐个做哈希校验，而当前槽与目标槽的 `lk` / `preloader_raw` 都已被解锁，实测会报 `Source hash from RAW device mismatched` / `kVabDownloadBlockHashMismatch (5009)`，增量无法安装。不能全局旁路该哈希——那会让 update_engine 用解锁镜像当源生成坏镜像；
- 布防（一次性、无后台监听）：`service.sh` 在每次开机 / 开关切换时调用 `ota_guard.sh start`，脚本同步校验并装好链接后即退出——没有 logcat、FIFO、monitor 或轮询进程，运行时零额外耗电。HnOUC 置属性会立即启动 `update_engine`，所以开机预先布防是唯一无竞态的时机，布防后原地静置等 OTA 即可。当前槽 by-name `lk` / `preloader_raw` 先备份成 `.hsu-real`，再链接到捆绑出厂镜像 `otafix/stock-lk.img.gz`（解压到 `$ST/ota/stock-lk.img`，sha256 `e88fdbc4…`，16 MiB）的只读 loop；目标槽 `lk` / `preloader_raw` 链接到 scratch loop 文件 `stock-lk.next.img` / `preloader-target.img`；
- 校验：布防前检查型号/root/槽位、出厂种子哈希、块几何、当前槽和目标槽 `lk`=解锁哈希 `44221ecc…`、`preloader`=解锁哈希 `4c93eb3c…`、loop 与链接的 SELinux 标签（逐一读回）、无 `.hsu-real` 残留；任一不符则不布防并写 `$ST/otanative`；同一 boot 内再次 `start` 只做只读校验，不改链接；
- 硬性前提与保证：对槽的物理解锁 `lk` / `preloader_raw` 必须在切换前就留在对槽里——一旦切到锁定镜像，设备回锁后没有 root，任何“切完再补救”都不可能。这个保证在布防时就把对槽 by-name 链接指向 scratch loop 完成，整个安装期间物理对槽不会被写；失败时 guard 保持 armed 不 disarm（HnOUC 自动重试仍写 scratch），脚本中没有任何写回物理分区或切槽后恢复解锁的流程；若解锁镜像未保住，下次开机 `preflight` 只会报失败并保持关闭，不做也不尝试修复；
- 下次开机收尾（事件驱动，无需 watcher）：`start` 发现 `state` 里的 `BOOTID` 与当前 boot 不同就做 reconcile——若活动槽已切到原目标槽且 scratch `lk` 是有效的新出厂镜像（16 MiB、非全零、非解锁哈希），把它提交为新的 `stock-lk.img` + 种子哈希；否则丢弃 scratch。随后按新槽位重新布防。物理两槽始终保持解锁镜像；
- 同 boot 停用/卸载：`stop` 在 engine 未运行时恢复 by-name 链接（按 loop backing 校验后才 chcon/detach）；若 scratch `lk` 已是有效新出厂镜像，会存成 `stock-lk.pending.img` + 目标槽标记，下次开机仅当活动槽确实切到该目标槽才提交为种子，否则丢弃；
- 日志 `$ST/ota/log`；不写任何分区数据；状态 `$ST/otanative`（armed/disarmed/失败原因）。
## 配置 `/data/adb/honor_charge_unlock/conf`

```ini
screen_on_unlock=1        # 亮屏时解除限流（核心功能）
unlock_when_screen_off=1  # 熄屏也强制解锁（默认开；会绕过真实温控，介意设 0）
poll_interval=0.3         # 轮询秒数；档位被系统写回后在一个周期内重新争取（读回不同才写）
temp_guard=0              # 电池温度 ≥ 该值（0.1°C）时暂停解锁并交还档位；0=关闭保护
max_iin=20000             # 每条 lane 投的 mA；内核按各 lane 自己的上限钳位，头的能力再兜底
iface_lanes="dcp"         # 在 interface/iin_limit 上重新投票的 lane；实测只有 dcp 接受抬档
dc_iin_unlock=1           # 原装 SCP/UFCS 直充头在 direct_charger_<dev>/iin_thermal 对抗 powergenie；0=关
dc_iin_devs=sc,hsc        # 对抗的直充设备（逗号分隔）；钳位仍由内核 temp_para 热阶梯兜底
protocol_poke=1           # 开机/插电时尝试写 pd/hvc/hsc 使能节点（本机实测为只读视图）
launch_boost=1            # app 启动/页面跳转 满频（冷启动 + 热启动/页内跳转/应用切换）
launch_boost_ms=2000      # 冷启动满频保持上限（硬顶 5000）
page_boost_ms=800         # 热启动/页内跳转/应用切换满频窗口（硬顶 3000）
unlock_boost=1            # 解锁动画期间满频（SystemUI Hook 标记驱动，依赖 LSPosed com.android.systemui）
unlock_boost_ms=800       # 解锁动画满频兜底超时（硬顶 3000，动画结束标记可提前释放）
scroll_cap=800000         # 滑动时大簇上限 kHz（800000=0.8G，0=关）
scroll_cap_ms=60000       # 触摸层安全 TTL（ms，UP 丢失时兜底；正常抬手立即释放）
disable_preload=1         # 禁用预加载
fcm_unlock=1              # FCM 推送保活（探测换源+冻结豁免+宽限保持）
fcm_interval=1800         # FCM 重申间隔（秒）
fcm_probe_urls=http://www.baidu.com,http://www.qq.com  # 需国内可达且返回 200
fcm_keepalive=1           # GMS 冻结豁免（notifyGoogleKeepAlive）
fcm_grace_keeper=1        # iAware 宽限标记保持
fcm_gms_on=1              # google_service_status 保持为 1
region_mode=default       # 区域身份：default=不改写 / cn=钉 156+zh-CN / overseas=钉 392+en-US（副作用见正文）
vpn_lock=0                # GMS推送·VPN监控指示器（只观察，不写 VPN 配置）
lsp_fix=0                 # LSPosed 系统作用域修复（需 v2.2.0+，重启生效）
thirdparty_home=0         # 第三方桌面解锁（不依赖 lsp_fix，重启生效；副作用见正文）
volte_fix=1               # 为在插 SIM 补 type=ims 接入点（国内外卡通用）
volte_radio_cycle=1       # 首次插入 ims 行后切一次飞行模式重建数据配置
qr_fix=1                  # 扫码场景禁用主摄 QRFUSION 6 帧融合
esim_fix=0                # eSIM 修复合并开关（① EID 校验旁路 + ② 电子围栏去除；开=合法 eSIM 激活码添加会失败需先关并重启，② 需在 LSPosed 启用一次）
ota_check_fix=1           # OTA 增量包校验去除（HnOUC 13 处系统状态/增量判定旁路，需内置 hook APK 在 LSPosed 启用一次）
fingerprint_vibrate=1     # 指纹解锁成功短震 20ms（原生只有失败震动；随内置 hook APK，作用域 com.android.systemui；面板开关即时生效）
ota_wp_fix=1              # preloader 只读屏障守护（保持/恢复活动槽 preloader 的 dm 只读，绝不拆 -ro；关闭开关也会兜底恢复只读）
ota_native_fix=1          # OTA 静态源哈希保护（update_engine 看到出厂 lk/preloader，不碰已解锁物理分区；一次性布防无常驻监听）
para_reboot_fix=1         # 参数冷更新 + OTA/VAB 完成去自动重启（r8.a.e()->false；自动重启护栏 kh.p.C/E、z6.a.m、a7.a.a；手动/COTA/recovery 保留；需内置 hook APK 在 LSPosed 启用一次）
smartae_target=185        # 主摄 SmartAE 目标（出厂 200，推荐 170-195，0=关）
sharpen_level=2           # 主摄 EE 锐化档位（0=关/出厂，1=×1.25，2=×1.5，3=×2.0，4=×2.5）
beauty_cut=30             # 前置磨皮/美型降幅%（出厂 0，推荐 10-50；人像与拍照页自拍均覆盖）
uw_exp_ms=910             # 超广 0.7x 暗光曝光上限 ms（出厂 200，0=关，150-999）
uw_iso_gain=100           # 超广 AE 表 ISO 增益%（出厂 100，100-250；≥150 实测偏红）
spk_resume_fix=1          # 外放暂停→恢复破音修复（关闭 SWS 外放常驻：ro.config.swsAlwaysActiveForSPK=false，面板切换自动重启音频服务，无需重启）
touch_rate_fix=1          # 触控采样率常驻满血（TSA 场景位 0x4：默认 120Hz→上限 300Hz，仅触摸期间生效，不触摸不增耗；面板切换无需重启）
verbose=0                 # 1=写日志 /data/adb/honor_charge_unlock/log
```

改完配置重启或手动重启守护进程生效。

## 手动操作

```sh
su -c 'sh /data/adb/modules/honor_charge_unlock/action.sh'          # 状态驾驶舱
su -c 'sh /data/adb/modules/honor_charge_unlock/action.sh diag'     # 全量诊断+仲裁日志
su -c 'sh /data/adb/modules/honor_charge_unlock/action.sh pause'    # 暂停
su -c 'sh /data/adb/modules/honor_charge_unlock/action.sh resume'   # 恢复
su -c 'sh /data/adb/modules/honor_charge_unlock/action.sh proto'    # 主动重跑 SCP/FCP/PD 三协议探测
```

每次插头 8 秒后会自动把协议仲裁日志（adapter_type / support_mode / 仲裁 dmesg）
追加到日志文件；插上 PD/UFCS 头再 `action.sh diag` 可看该头被仲裁到哪个协议。

## WebUI 仪表盘

KernelSU 管理器 → 模块详情 → **WebUI**：

- 实时充电（状态/功率/电流/电压/温度/电量，canvas 曲线）、协议实况、各协议
  `iin_limit`、MT6379 参数、适配器协商结果、电池健康与循环次数；
- 输入侧限流卡（v2.3.0）：IC 的 AICR/ICC 现值与目标、`lock_icc_and_aicr_en`、
  目标 AICR 命中哪一档（`dcp`/`sc`/`hsc`）、`interface/vbus` 各通道调压读数
  （全 0 = 这次没走 PPS/直充调压）；同项在 `action.sh diag` 里也有，另附
  `tcpc/caps_info` 的 PD PDO/PPS APDO 列表与内核选中的下标；
- `action.sh proto` 主动重跑一次 SCP/FCP/PD 三协议探测并打印仲裁原文（读 `adaptor_test`
  会让内核当场重跑 1–2 秒，充电中会有扰动）。
- 底栏四页（主页 / 相机 / 解锁·OTA / 版本）：主页放亮屏对抗 / 熄屏也对抗 / 启动拉满 / 禁用预加载 /
  FCM 保活 / VPN 监控 / 区域身份三选（默认·国行·海外）/ LSPosed 系统作用域修复 /
  第三方桌面解锁 / VoLTE 解锁 / eSIM EID 旁路 / 指纹解锁成功短震动 /
  外放暂停→恢复破音修复 + 滑动限频档位；
  相机页放扫码修复 / 主摄测光 Target / 主摄锐化档位 / 前置美颜降幅 / 超广角长曝与 ISO 增益；
  解锁/OTA 页放一键双槽解锁（页内二次确认 + 进度/结果轮询，不自动重启）与
  参数更新/OTA 去自动重启、OTA 增量包校验去除、OTA 槽位写保护去除、OTA 静态源哈希保护
  四个开关。
  版本页（v2.7.1）单独展示 OTA 适配版本：MagicOS 10（10.0.0.127 / 160 / 170）与
  MagicOS 11（11.0.0.110 / 117 / 125），不再占用所有页面共用的顶栏。
  选项说明只在本文，面板里只留控件与数值区间。
- 面板轮询分两档：每 3 秒 `quick`（全部充电节点 + conf 回显 + 相机生效值，由一个
  awk 进程一次读完，实测 0.25 秒），每 ~15 秒 `full`（再叠加信号、VPN/FCM、eSIM
  这些只在开机/换卡/换头时才变的 binder 读数）。`full` 只在主页在屏幕上时才跑，
  相机页永远 `quick`；面板切到后台时一律不采集，回到前台先补一次 `quick`；旋钮
  输入框拿到焦点期间暂停采集，点「应用」后强制刷一次回显，所以输入和应用的响应
  不被采集占住。
- 只读信号卡：显示每张卡的运营商/制式/频段/RSRP/SNR/5G 实测值；**关闭面板零开销**
  （无常驻、无轮询、无通知）。荣耀状态栏信号格按自家 `levelHw` 绘制且不提供 dBm，
  故不做状态栏改动。

## 风险与限制

- `iin_thermal` 同时是真实过热限流通道。出厂配置 `temp_guard=0`（温度软闸关闭）
  且 `unlock_when_screen_off=1`（熄屏也对抗），软件层剩下的钳位是内核 `temp_para`
  阶梯。需要保守策略时把 `temp_guard` 设为 450（45.0°C），并考虑
  `unlock_when_screen_off=0`；硬件 JEITA / 充电 IC 保护仍然有效（未动）。
- 上面那句「内核会替我们钳位」只对模块真正写的两个口成立：`interface/iin_limit`
  的 lane 上限与 `direct_charger_*/iin_thermal`（写超了打 `val is too large` 再钳回
  本档）。`interface/iin_thermal` 的槽位写法**实测不钳位**（31.9°C 下
  `thermal dcp 0#20000` 原样进投票表），所以这是一条能绕过温度阶梯的口，
  本模块刻意不碰它——将来若要碰，必须自带温度软闸，不能指望内核兜底。
- 卸载模块后系统会在下一次屏幕/温控事件自动恢复原限值。
- MCS 绕过 bypassable VPN 是 GMS 行为，模块无法修；只能换非可旁路/全局 VPN。
- `region_mode=overseas` 的副作用不止文中列出的几项（区域化行为是一个面，不是一条
  清单）；只想动谷歌管控链、不想改区域身份的用户请留在 `default` + `fcm_unlock`。
- `esim_fix=1` 的 EID 旁路半让本机 eSIM EID 读数变空，**国内运营商合法 eSIM 的激活码/扫码添加
  会失败**（那条流程要把 EID 送 modem），添加前请关闭并重启；实体插卡不受影响。
- `thirdparty_home=1` 依赖系统管家（`com.hihonor.systemmanager`）的抗恶意软件引擎在
  设默认桌面那一刻能作答——它按 home_screen 特性位放行，但引擎无响应时 `LAUNCHER`
  类型默认判「禁止」，表现是设置里点第三方桌面没反应（logcat：
  `NOT ALLOWED TO add preferred activity`）。开机后立刻去设偶发失败时，过一两分钟
  等系统管家常驻进程起来再试即可；面板状态只反映特性位有没有放行，不反映引擎是否答得上。
- 第三方桌面接管后，系统仍用荣耀桌面自己的 quickstep 画最近任务（`mRecentsComponent`
  永远是 `com.hihonor.android.launcher/...RecentsActivity`），所以上滑手势/堆叠样式
  等最近任务特性与「默认桌面是谁」无关；这是 ROM 结构，不是本模块能改的。
  补丁基准是出厂 lib 的 sha256，固件不符自动停用（状态 `unsupported`）。
- PD/PPS：第三方 PD/PPS 头复采（v2.3.0，53%→83% 连续 15 分钟 1Hz）。**上一版写的
  「只跑出 20W 级」作废**——那是把 `interface/vbus` 第一行（dcp 槽 5V）当成整条读数的
  读数错误。实际线端峰值 **38.4W**（18.5V×2.075A @53%/33.7°C），53–57% 区间稳定
  **36–37.6W**（113 帧），电池侧 4.37V×7.5A≈32.5W，与 DTB `dc_volt_ratio=4` 的 4:1 泵吻合
  （ibus×4≈ibat）。调压读数落在 `vbus:hsc` 行（18.2–18.9V），但 `hsc` 只是内核的计量
  槽位，不能据此断定这次跑的协议就是 UFCS/HSC（协议位读数见下）。上一版记的
  `adapter_prot_arbitration prot = SCP, chg_type = dcp` 标签本身没错（dmesg 里仍在，但
  最近一条早于这次插头 94 分钟，属历史值），错的是由它推「所以只有 20W」——同一个
  SCP 标签下这次跑到 18.9V×2.0A。同理「`iin_limit`
  被压到 4A」也是误读：`iin_limit:hsc` 恒为 14500，
  4000 那个数来自 `adapter/max_cur`（头自己声明的上限）与 `*_resist_para` 的 500–800mΩ
  线缆档（本机 `full_path_resistance=186`，落在 0–350 档 ⇒ 14500，线缆没有限住）。
  平台之后两级下降都踩在温度上：43.8°C 时 37.6→26.8W、44.8°C 时 26→18.2W。方向与
  `temp_para`（10–44→14500 / 44–45→6000 / 45–50→1700）一致，**但台阶幅度（−29%、−31%）
  不等于阶梯比（−59%、−72%）**，所以 temp_para 只是上限钳位，工作点还叠加
  `volt_para3`（35–45°C 表：4.30V→10.0A / 4.40V→7.8A / 4.55V→5.7A）与头的能力。
  这一次温度与 SoC 同向单调上升，**两者分不开**，仍需 30–50% 低电复采才能定谁压的。
  用户态写口逐个证否（1200 帧 / 20 分钟连续采集）：`input_current_limit` 1.4→3.0A、
  `target_aicr_uA` 1→3A 各自写入并读回，ibus 全程 1.94–1.99A 不动；末段 `icl` 被内核
  自己降到 825mA，而 ibus 仍是 980mA —— 写入口与生效通道不是一条。`enable_charger`
  的 `pd`/`hvc` 位 1200 帧恒为 0，实测仍写不进；v2.2.0 时代 `do_unlock()` 写的 `iin_thermal`
  被钳回 sc=12000/hsc=14500，是当时实际电流（1.0–2.0A）的 6–14 倍，**根本没绑定**。
  **上面这段的「用户态没有能抬高工作点的写口」已于 2026-11-02 作废**，原因是当时所有
  针对 `interface/*` 的写入都用裸数字，被内核解析器整条拒绝
  （`[E/power_if] unable to parse input:20000`）——即那些实验从未进入投票寄存器，
  「写了没反应」并不等于「这条通道不可写」。语法按节点分三种，`interface/` 那两个**都不接受裸数字**：
  `iin_limit`/`ichg_limit` 收 `<user> <lane> <mA>`（`thermal dcp 20000`），
  `iin_thermal`/`iin_thermal_all` 还必须带槽位 `<user> <lane> <idx>#<mA>`
  （`thermal dcp 0#20000`，`_all` 一条写多 lane）；只有第三条家族
  `charger/direct_charger{,_sc,_hsc}/iin_thermal` 收裸数字，且写超了打
  `val is too large … tuned as default` 再钳回本档。少写 `0#` 时内核**收下但整条丢弃**：
  返回码 0、没有 `parsed index` 日志、槽值不动——也就是说把 `iin_limit` 那套语法照搬到
  `iin_thermal` 同样无效（改 `do_unlock` 时最容易再踩一次）；v2.2.0 在该家族上发的裸数字
  则是当场被 `unable to parse` 拒绝。两种失败都没有任何回读，看起来都叫「写了没反应」，
  而这正是社区看到的「PPS 头完全没有对抗」。厂商自己的 `/vendor/bin/bms_thermal`
  就是这么写的，它的档位表**有两份明文副本**：`/odm/etc/power/bms_thermal.json`（3,205 B，
  sensor `ap_ntc`，10 个温度档：23–29 … 43–46、48–99°C，46–48 是空档）与
  `/vendor/etc/power/bms_thermal.json`（2,244 B，sensor `system_h`，
  只有 5 档且全从 37°C 起）—— 两份内容不同。键名直接把 lane 说明白了：
  `wcurrent_5v`→`dcp 0#`（有线 5V）、`wcurrent_9v`→`dcp 1#`（有线 9V）、
  `wlcurrent_5v`→`dcp 2#`、`wlcurrent_9v`→`dcp 3#`（这两是**无线** 5V/9V，不是更高的有线电压档）、
  `direct_charger`→`lvc `、`direct_charger_sc`/`_duo_sc`→`sc 0#`/`1#`、`_hsc`/`_duo_hsc`→`hsc 0#`/`1#`、
  `wlcurrent_sc`→`wl_sc 0#`。**tag→槽位号的权威表不在这两份 JSON 里，而是硬编码在厂商 APK 里**
  （`/system/app/HAware/HAware.apk`，包名 `com.hihonor.powergenie`，映射在 `com.hihonor.thermal.core`
  那个策略类里逐条 `put`，jadx 反出的方法名是 `t0()`）：
  除了上面这些，还多出 `wlcurrent_nofan_9v/5v`→`dcp 4#`/`5#`、`wlcurrent_hsc`/`_duo_hsc`→`wl_hsc 0#`/`1#`、
  `wlcurrent_nofan_sc`/`_duo_sc`→`wl_nofan_sc 0#`/`1#`、`wcurrent_aux_5v/9v`→`dcp_aux 0#`/`1#`、
  `bsp_current{,_sc,_buck}`→`dcp_sc 0#`/`1#`/`2#`、`wlcurrent_ctrl`→`wl `，
  写值时拼成 `"thermal " + 槽位 + "<idx>#<mA>"` —— 内核日志里那些超出两份 JSON 槽位的槽（`dcp 4#`/`5#`）
  就是这么来的。`/odm` 那份 31–33°C 档给 PPS 这类头的正是 5V 2000mA / 9V 1600mA
  （≈10–14W），与社区「PPS 只有 20W」的量级吻合。逐 lane 实测（满电、DCP 头）：
  `thermal dcp 2000/3000/4000` 使 `charge_data/iin_rt_current` 与 `interface/iin_limit`
  的 dcp 行同步跟随，`primary_chg/input_current_limit` 1000000→2000000；而 lvc/sc/hsc
  写 20000 一律被钳回 4500/12000/14500 —— **只有 dcp 这条 lane 肯被抬高**，所以
  `iface_lanes` 默认只投 dcp。`/vendor/bin/bms_thermal` 本身是 `disabled oneshot`（开机 `late-fs`
  投一次，之后仅由 `sys.bms_limit_mode=hota|normal` 翻转拉起），`pgrep -x bms_thermal` 现在是空的；
  真正持续重投的是 **`com.hihonor.iaware`（uid system）进程里的 `thermal-core-th` 线程**——kmsg 那侧的
  `caller=T4909` 就是它（`/proc/4909/cmdline` = `com.hihonor.iaware`、cgroup `pid_3677`）。
  **但那段代码不是 iAware 自己的**：线程名字符串 `thermal-core-thread` 全机只出现在
  `HAware.apk`（`com.hihonor.powergenie`）里，而 `/proc/3677/maps` 同时映着 `HAware.apk` 和它的
  `oat/arm/HAware.vdex` ⇒ powergenie 被 iAware **同进程加载**，所以 `pidof com.hihonor.powergenie` 恒空；
  `HnIAware.apk` 的 dex 里 `iin_thermal`/`wl_hsc`/`ap_ntc` 一个都没有。这也解释了为什么 23:24:20 那批
  槽位与数值（`dcp 2#1500`/`3#1400`/`wl_sc 2500`/`wl_hsc 1200`）对不上上面任何一份 JSON：
  **powergenie 读的表是它自己 APK 里的 `assets/thermal_config.xml`，而那份是 AES-CBC 密文**
  （解密入口是框架的 `android.rms.iaware.IAwareDecrypt`，密钥还要过一个 native 库才能算出来）。
  三个可以放明文覆盖件的路径 —— `/odm/etc/thermal/thermal_para_cfg.xml`、
  `/data/cota/para/thermal_config/thermal_config_cloud.xml`、`xml/thermal_config_cust.xml` ——
  **本机都不存在**。所以对社区有用的结论不变：**厂商下一票的具体数值本模块读不到、也不去猜**，
  只在它压过我们时按已知的 lane 语法重投自己的票。
  两张表里 `delay`/`schedule_time` 都写着 10，但拔头后那 9 min 只出现**一次**全表刷新
  （23:24:20 一批 15 行、同一时间戳）⇒ 不是 10 s 无脑重投，更像档位变化时才刷。
  要点只有一个：`thermal` 那一路**不需要插拔事件也会重投**，对本机不能按"事件式"设计（见下面第 3 条）；
  而 `iin_limit` 的 lane 那一路确实只在插拔/模式翻转时动。
  do_unlock 仍按「读回不等于 max_iin 才写」：实测 kmsg 从 ~20 行/秒
  降到 ~1 行/秒，而把 lane 手工压回 1000 后 daemon 在 2 秒内重新夺回。
  **投票进表 ≠ 生效**（2026-11-02 满电、拔头、31.9°C 单写实验，一次写一次采样）：
  带槽位的写法不受 `temp_para` 钳位——`thermal dcp 0#20000` 直接落进投票表，而
  `charge_data/chargelog` 第 3 列（`iin_th`）逐帧跟着走 2300→6000→20000；user 换成
  `default` 同样进表（`default dcp 0#9000` → 镜像 9000）。这条镜像是唯一的观测点：
  `interface/iin_thermal` 读回是空串、`iin_thermal_all` 是 `--w--w----` 只写节点，
  之前记的「节点本身 `cat` 返 EIO」不成立，是根本没有 show 回调/读权限。
  但每次写入内核都会打出仲裁结果：

  ```
  [I/power_if]  parsed index: 0, value: 20000
  [I/power_vote] M:ilim voter:na:thermal,id:2,en:on,val:20000,eff:na:runtest,id:5,val:1000->1000
  mt6379_charger_set_property, psp:38, val = 1000000
  ```

  即机器名 `ilim` 下 `thermal` 只是 id:2 的投票者，被选中的 `eff` 是 id:5 的 `runtest`
  （1000mA），充电 IC 按 `eff` 写（`psp:38` = 1.0A），我们的 20000 一票对线端电流
  零影响。这套仲裁在真·PPS 会话里已经定全（v2.3.0 实装后 2026-11-02 22:39 插头，17%、32.3°C）：
  每个 lane 有自己的机器 `<lane>:iin_limit`，**它的结果作为 `runtest,id:5` 这一票灌进聚合机
  `ilim`**，`ilim` 取 min 选出 `eff` 才写 IC——所以拔头那次看到的 `eff:runtest=1000` 不是哪个
  测试节点，而是 `dcp` lane 当时的输出。守护进程写入的那一帧：

  ```
  [I/power_if]   sysfs_set=iin_limit user=thermal type=dcp value=20000
  [I/power_vote] dcp:iin_limit voter:na:thermal,id:0,en:on,val:20000,eff:na:thermal,id:0,val:20000->20000
  [I/power_vote] M:ilim voter:na:runtest,id:5,en:on,val:20000,eff:na:default,id:3,val:1000->1400
  ```

  lane 机器里我们那票就是 `eff`，聚合机因此从 1000 抬到 `default,id:3` 的 1400。因果不是推的——
  IC 那侧的日志带 caller pid：
  `caller=T12418 … mt6379_charger_set_property, new aicr = 1400000, old aicr = 1000000`
  （12418 就是守护进程），47 s 后 `caller=T4909 … new aicr = 1200000, old aicr = 1400000`
  （T4909 = iAware 进程里跑的 powergenie 线程 `thermal-core-th`）。整场的 `new aicr` 轨迹只有 0 → 1000000（插头落定）→
  1400000（我们）→ 1200000（厂商）。同一帧的 sysfs 侧：`primary_chg/input_current_limit`
  1000000→1400000、`charge_data/iin_rt_current` 1000→20000，
  电池侧 `cur` 6527→9623mA、`vbus` 17428→18550mV 并稳住约 2 min（17% 电量）——
  **投票链路通了：「PPS 头完全没有对抗」到此推翻，语法写对就抬得动上限**（这条上限的含义见下面那段）。
  但只维持 47 s：厂商 powergenie 的 `thermal-core-th` 线程（T4909，跑在 iAware 进程里）按自己的温度阶梯**直接重投
  聚合票** `thermal,id:2`——13:41:55 val=2000、13:42:30 val=1400（`eff` 翻回 thermal）、
  13:43:10 val=1200 → IC `psp:38` = 1200000；1 Hz 镜像同帧跟出 `iin_th`
  2300→2000→1400→1200、`input_current_limit` 1400000→1200000，电池 `cur` 随后 9.6A→5.7A，
  这期间 `chargelog` 的 `temp` 列 323→487（32.3→48.7°C，正是抬流换来的热），阶梯自己往下压。
  尾巴（到 23:02）还把 `default,id:3` 也钉住了：它后来自己投到 **2000**
  （`M:ilim voter:na:default,id:3,en:on,val:2000,eff:na:thermal,id:2,val:1200->1200`），
  而 `eff` 一直是厂商那票 1200。⇒ **唯一还压着输入上限的就是厂商 `thermal,id:2` 聚合票**，
  `default` 与我们的 lane 票都已不是短板；要动它只能写 `interface/iin_thermal` 的带槽位口，
  而那口就是厂商温度阶梯本体（本节开头那条安全边界：实测不钳位，模块刻意不碰）。
  **但别把这场读成"多充了 40% 的电"**：抬起来的是编程进 IC 的上限，不是量到的线端电流，
  两个时刻的功率还互不自洽——22:41:30 电池侧 4.255V×9.589A≈40.8W，而同帧上限只有
  1.4A@18.6V≈26W（超出上限，说明那一刻上限并未咬住）；23:02:48 电池侧 4.342V×5.211A≈22.6W，
  与 1.2A@18.3V≈22W 对得上。整场 16%→65% 用了 21 min（平均约 32W 进电池），
  线端既没有 `ibus` 读数，`iadapt` 也读 0，所以**"抬上限有没有变成更多输入功率"这场没定**，
  要定得靠外接 USB 电流表，或等厂商那票让位。
  这场被内核接受的写一共 **2 次**（`fight` 只数第 1 次）：23:14:17 `STOP_SINK, plug out` →
  **3 s 后 `do_release` 把快照写回**，整条链干净可查：
  `caller=T12418 … sysfs_set=iin_limit user=thermal type=dcp value=1000` →
  `dcp:iin_limit … eff:na:thermal,id:0,val:1000->1000` →
  `M:ilim voter:na:runtest,id:5,en:on,val:1000,eff:na:runtest,id:5,val:1200->1000` →
  `new aicr = 1000000, old aicr = 1200000`。
  ⇒ **v2.3.0 新加的"快照交还"路径在真 PPS 头上验证通过**（当年那条"写 0 交还＝只解一半"的坑没再犯），
  同时也第三次坐实 min 模型：厂商那票还挂在 1200，`eff` 立刻换回我们的 1000。
  冷却侧顺带一格（归档尾巴里 23:24:20，拔头 10 min、无头）：NTC 44.8→36.9°C，1 Hz 镜像那列
  （`chargelog` 第 3 列）先从 1200 回到 1400，powergenie 的
  `thermal-core-th` 一次刷完整张 `iin_thermal` 表（`dcp 0#2000/1#2000/2#1500/3#1400`、
  `sc`/`hsc` 各 5000、`wl_sc 2500`、`wl_hsc 1200`）并把聚合票抬回 **2000**，而 `eff` 仍是
  `runtest,id:5,val:1000->1000` ⇒ 交还之后**压着输入上限的换成我们自己的快照**（此前是厂商的 1200）。
  那段一条 `new aicr` 都没有 —— 头已拔，IC 没重编程，所以这一格只证到票面，不证明工作点。
  顺带一句别过度解读：那批槽值并不能被上面两份 JSON 里任何一份完整解释（按 36.9°C 取 `/odm` 第 5 行，
  `dcp 0#`=2000 与四个 sc/hsc=5000 对得上，`dcp 1#` 该是 1600 却是 2000，`2#1500`/`3#1400`/`wl_sc 2500`
  两份都没有；厂商还投过 `dcp 4#`/`5#` 而两份表都只到 `3#`）—— 原因是 powergenie 用的是自己 APK 里
  那张密的 `thermal_config.xml`（见上面"三族写口"那条），**两份明文 JSON 是给 `bms_thermal` 那个
  开机跑一次就退的二进制用的**，不是持续投票者读的表。⇒ 表**在哪**已经闭合，**里面的数值**读不到
  （要拆 native 钥），所以本模块不猜"下一票是多少"，只按当前 `eff` 做事后判断。
  同一份流式件里把 `ilim` 的**投票者名册**凑齐了（插头那 1 s 全暴露）：
  `pd,id:0`（PD 源使能时投 2000）、`usb,id:1`（START_SINK 时投 0，`eff` 直接跟到 0，
  `new aicr = 0, old aicr = 1000000`）、
  `thermal,id:2`（厂商温度阶梯）、`default,id:3`、`wireless,id:4`（拔无线时 `en:off,val:-1`）、
  `runtest,id:5`（= lane 机器输出）。**禁用/无值的票打 `en:off,val:-1` 且不参与 min**，
  整场 `thermal,id:2` 出现过 2300/2200/2000/1400/1200 五档、`default,id:3` 出现过 500/1400/2000。
  另有一台并行机器 `M:ichg`（电池侧电流，`default,id:1` 投 500
  → `psp:29` = 500000），与本线的 `ilim` 各写各的寄存器。**以后判 AICR 一律 grep
  `new aicr = `**，它比 `psp:38` 直读且自带 old→new 与 caller，比数 sysfs 轮询可靠。
  `runtest` 那组节点顺带核掉：`interface/rt_test_result` 与 `rt_test_time` 读回都是
  `lvc 0 sc 0 mainsc 0 auxsc 0 hsc 0`、`rtb_success` 是 `--w`（root 也读不了），会话里也全 0，
  与上面那条 lane→聚合的灌入路径无关。同批未碰过的节点还有 `thermal_disable`（root 可读写、读为空）、
  `enable_ibat_limit`（读为空）、`power_limit`（`wl_sc 1000000000`），以及
  `/proc/scp_hw_voter`、`/proc/vcp_hw_voter` 两个投票转储入口。
  投票机制本体在 `power_common_mtk`（符号 `g_power_vote_list`、`power_vote_set`、
  `power_vote_object_para_show`，`/proc/kallsyms` 可读但地址一律被抹成 0），而文件系统里
  找不到这个 .ko（`/vendor/lib/modules` 只有 18 个不相干模块，`/vendor_dlkm`、`/odm`
  全搜为空）⇒ 静态定论只能走本地固件镜像，不能靠设备侧反汇编。
  还有一条会改变策略的观测：厂商**不需要插拔事件**就重投 `thermal` 的聚合票——满电拔头静置期间
  `iin_th` 自己从 2300 变成 2000，真会话里 47 s 内连投 2000→1400→1200。所以「对手只在插拔/模式
  翻转时事件式重投」这句只对 `iin_limit` 的 lane 行成立（本会话整场只写进 1 次、`dcp` 行一直是
  我们投的 20000），对 `iin_thermal` 那一路是**常开**。槽位空间也比先前记的大：厂商投过
  `dcp 2#1000`、`dcp 4#500`、`dcp 5#700`，还有 `wl_nofan_sc 0#500`、`wl_sc 0#2500/1#2500`、
  `wl_hsc 1#1200` 这些 lane。冷却那次厂商一次就把 dcp 四个槽刷成 0#2000/1#2000/2#1500/3#1400：
  电流随槽号下降，与上面那份 JSON「槽 = 电压档（5V/9V/12V/15V…）、同一行同时给全」的读法一致，
  所以这条映射不动，但 dcp 的槽远不止 0#/1#。两路票**互不干涉**：lane 行 20000 与
  `iin_th` 1200 同时成立，观测点各一个。`target_aicr_uA` 全程 1000000 不动是因为它不是执行值，
  跟住 `eff` 的是 `primary_chg/input_current_limit`（它是**编程进 IC 的上限**；面板那格「命中档位」
  拿 `target_aicr_uA` 与 `iin_limit` 做算术匹配，读的是不跟 `eff` 的那个值）。协商侧顺带一条：`update_pps_protocol_watt`
  把 `max_watt_in_mw` 打成 `68250000`（厂商单位 bug，应为 68250 mW），而头本身给到
  PPS 5.5–21V/3.25A，`adapter_protocol_get_arbitration_result` 却每 10 s 把结果报成
  `prot = SCP, chg_type = dcp`。
  读数分两档，别再混：**上限**看 `primary_chg/input_current_limit`（= `eff` 选出来写进 IC 的那一路，
  本会话 1000000→1400000→1200000 逐步跟）；**实际工作点**这台机器上没有直接读数——
  `chargelog` 的 `ibus` 列在 17V 直充阶段是 0，只剩只读的 `direct_charger_hsc/iadapt`
  （与 ibus 同步，早前那场 15 min 采集里 1350→950）和电池侧 `cur`/`vbus` 两个代理量。
  ⇒ 协议协商侧的天花板（`adapter/max_volt=21000`、`init_adapter_vset=17800`）本就到位
  （`ui_max_pwr=40000` 只是 uevent/UI 字段，见上）；输入电流这一道也已确认「写对语法的 lane 票能把 IC 的输入上限
  抬一档」（真 PPS 会话 1.0→1.4A，电池侧 `cur` 同帧 6.5→9.6A），抬不满是因为聚合机 `ilim` 的 min
  后面还压着厂商按温度连投的 `thermal` 聚合票（本场 47 s 内 2000→1400→1200，`default,id:3`
  后来自己抬到 2000 之后短板就只剩它）；再往外才是充电器 IC
  自己的 AICR/ICC 环路。`interface/ichg_*` 仍**不要**盲写：裸读为空、
  语法虽与 `iin_*` 同（`sysfs_set=ichg_limit user=thermal type=dcp value=0`）但它是
  电池侧电流，且无可观测回读点。
- 温度阶梯其实有**三层表**：①`charger/direct_charger*/iin_thermal` 那一路钳位来自 DTB（`temp_para` /
  `volt_para3`，改它要重编引导镜像）；②带槽位那一路的**开机/模式翻转初值**来自用户态两份明文
  `bms_thermal.json`（见上面"三族写口"那条，读它的是 `disabled oneshot` 的 `/vendor/bin/bms_thermal`）；
  ③**会话中持续重投**的那一路读的是 powergenie 自己 APK 里的 `assets/thermal_config.xml`（AES-CBC 密文，
  本机没有明文覆盖件）。三层的**执行者都不是内核自动钳位**，而是 powergenie 的 `thermal-core-th`
  线程（跑在 `com.hihonor.iaware` 进程里）按表重投 `thermal` 聚合票（实测 47 s 内 2000→1400→1200）。
  所以用户态写同一个槽能盖过它——`interface/iin_thermal` 实测不受 `temp_para` 钳位，
  这等于直接拆过热保护，模块刻意不写；`temp_guard` 是本模块唯一的软件兜底，出厂为 0。
- `uw_exp_ms` / `uw_iso_gain` 改的是相机 3A 的 AE pline 与 metastore 的 target fps。
  v2.0.6 的 `uw_gain` 曾因盲改 AE 表触发 P1Node TimeBomb；本版只改最暗锚点 eMax 与
  iso 列，并用工厂 sha256 锁定输入，910ms / ×1.6 实拍未复现崩溃。但 AE 表属 HAL 内部
  数据结构，固件升级后 sha 不匹配会自动停用；若出现相机 HAL 崩溃，先把 `uw_exp_ms=0`
  再重开相机。
- `spk_resume_fix` 关闭的是 Honor SWS/Xisten 外放常驻处理（`ro.config.swsAlwaysActiveForSPK=false`），
  同音量档外放稳态响度约升高 4 dB，外放 EQ/立体声扩展等 SWS 效果不再作用于外放；耳机/蓝牙等其它
  输出仍保留 SWS。原帖的 3.5–3.7×/+10–11 dB 在本机同条件（MiXplorer + 1 kHz 满幅）只测到
  1.6–2.3×，但首次播放平直、暂停恢复鼓起以及关闭 SWS 后恢复至 1.04× 的因果已实机确认；
  原帖四频复合音 3.5× 的绝对值未在本机复现。
- 仅 MTK / MagicOS 架构；高通机型不适用。

## 更新检测

`module.prop` 带 `updateJson`（jsdelivr CDN 的 `update.json`），KernelSU 管理器周期
比对 `versionCode` 并提示更新。发新版：bump `version`/`versionCode` → 打包 zip 到
`dist/` 并更新 `update.json`（version/versionCode/zipUrl/changelog）→ commit + push
（jsdelivr 与 raw 线路自动生效），可选建 GitHub Release 附带 zip。

## tools/

`start_hcu.sh` 分离启动/重启守护；`restart_hcu.sh` 部署+冷启动验证；
`diag_fg.sh` / `cleanup_fg.sh` / `check_fg.sh` / `restart_fg.sh` 进程树运维；
`ladder_tb.sh` 淘宝滑动阶梯复测；`legacy_freqgov/` 独立版原型存档（已合并）。

## License

MIT。详见 LICENSE。
