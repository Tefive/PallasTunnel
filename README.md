# Pallas Tunnel（手机版 · 隧道版）

一句话：**把电脑版塞进手机。** 本机回环隧道冒充 USB 线，然后原封不动跑电脑版那套
备份恢复（同域、同文件、同红线），不越狱、不巨魔、普通签名（全能签）即可。

配套：安卓端 PallasPairDroid 提取配对文件，全程零电脑。

## 已确认的事实

- 电脑版四功能（含 18.7.8 抹除监管）走 USB 全部成功 → 苹果备份服务接受写监管域 ✓
- SideStore 隧道机制官方支持 iOS 14+ / 18.0+，VPN 只连设备自身，无外部服务器
- minimuxer 已重写为 Swift 包，自带 libimobiledevice 桥接 + EMProxy（WireGuard 回环，预编译）

## 工程内容（四步业务已写全）

| 文件 | 来源 | 状态 |
|---|---|---|
| BackupBuilder.swift | 电脑版 build_partial_backup 逐字节移植（mbdb/sha1/Manifest） | 完整 |
| PallasConstants.swift | 电脑版常量 AST 提取（keybag 模板 + SkipSetup 42 项） | 完整 |
| RestoreEngine.swift | 电脑版 supervise/channel/revert 三套清单 + 红线 | 清单完整，会话待接口 |
| ProfileMaker.swift | 巨魔版照搬（载荷与电脑版一字不差） | 完整（安装检测改 MCInstall 待接） |
| ProfileServer.swift | 巨魔版照搬（本地 HTTP + 跳 Safari） | 完整 |
| Catalog/GDMF/DeviceInfo.swift | 巨魔版照搬（清单/探测/本机信息） | 完整 |
| ContentView.swift | 四步全流程 UI + 红线拦截（①后未重启不放行③） | 完整 |
| Probe.swift | 隧道探测（⓪VPN ①muxer ②备份服务） | TODO 待接口对齐 |

## 唯一待接的口子

mobilebackup2 恢复会话（RestoreEngine.restoreSession）：minimuxer 的 DeviceGateway
内嵌 libimobiledevice（C），其中就有 mobilebackup2.c。若包已暴露直接调；未暴露则加薄封装，
把 idevicebackup2.c 的 do_restore 流程编进来。备份目录构造已就绪，接上即通。

## 红线（电脑版真机结论，UI 已强制）

- ①③ 绝不同批；① 后必须重启回连；②③ 先后随意
- ④ 保留 SkipSetup + SetupDone（否则重启弹设置向导）

## ⚠️ 许可证

minimuxer 为 AGPL-3.0：集成它的 App 分发需开源。验证通过后二选一：
1. 手机版开源（电脑版闭源不受影响）
2. 干净路线：WireGuardKit(MIT) + libimobiledevice(LGPL) + 自写胶水，绕开 AGPL

## 测试流程

1. 安卓机装 PallasPairDroid，数据线连 iPhone 提取配对文件，微信/QQ 发过来
2. 本 IPA 全能签安装（证书需支持 NetworkExtension/VPN），导入配对文件
3. ⓪启动内置 VPN → ①起 muxer → ②探测备份服务（绿了 = 链路通）
4. 选目标版本 → ①开监管 → 重启 → ②描述文件 →（<14.5 才③）→ OTA → ④抹监管

## 编译

推 GitHub → Actions 自动出 `PallasTunnel-ipa`（未签名包，全能签重签）。
失败时 Artifacts 里有 build-log，下载发回即可。
