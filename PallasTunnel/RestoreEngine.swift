import Foundation
import PallasCore
#if canImport(UIKit)
import UIKit
#endif

/// 四步写入清单 + 恢复会话：与电脑版 supervise_files / channel_files / revert_files 一字不差。
/// 传输层走隧道里的 com.apple.mobilebackup2（等价电脑版 WINidevicebackup2.exe restore --system --skip-apps）。
///
/// 红线（电脑版真机结论，原样继承）：
///   - ① 和 ③ 绝不能同批写入（受管初始化会静默冲掉通道值）
///   - ① 之后必须重启回连，再做 ②③
///   - ②③ 先后随意
struct RestoreEngine {

    typealias File = BackupBuilder.File
    typealias Log = (String, Bool) -> Void

    /// 由 TunnelProbe.start 经隧道填入
    static var udid: String?
    static var lockdown: [String: String]?

    // MARK: - ① 开启监管（不写延迟、不写通道）

    static func superviseFiles(org: String = "Pallas") -> [File] {
        [
            // v0.3.20：直接写设备认的那份完整云端配置（2.4KB，含监管证书与 84 项 SkipSetup）。
            // 电脑端实测：自己另造精简 dict 会被系统丢掉，必须用这份。
            // v0.3.21：不再写 purplebuddy——BackupAgent2 在恢复结束时会自己把它的
            // SetupState/RestoreState 改成 RestoredFromiTunesBackup，我们写进去的会被覆盖；
            // 而覆盖客户的偏好文件正是"恢复完权限/设置被打回默认"的来源，所以干脆不碰它。
            // v0.3.27：两处都写。系统真正读取的是用户域里的这一份
            // （HomeDomain/Library/ConfigurationProfiles/CloudConfigurationDetails.plist），
            // 只写系统共享容器时文件落地了但设备根本不读，状态一直是 IsSupervised=false。
            File(domain: "HomeDomain",
                 path: "Library/ConfigurationProfiles/CloudConfigurationDetails.plist",
                 data: Data(base64Encoded: PallasConstants.superviseCloudConfigB64) ?? Data()),
            File(domain: "SysSharedContainerDomain-systemgroup.com.apple.configurationprofiles",
                 path: "Library/ConfigurationProfiles/CloudConfigurationDetails.plist",
                 data: Data(base64Encoded: PallasConstants.superviseCloudConfigB64) ?? Data()),
            // v0.3.24：把"设置向导已完成"重新写回去。只写这几个键，不碰客户其它偏好。
            // 为什么必须有它：恢复结束时机（开机落盘那一刻）系统会记一笔"本机来自备份恢复"，
            // 这个状态没有落定成 SetupDone，就每次开机都重走一遍引导。
            // 0.3.20 之后一直没写，所以向导反复出现；正常工具都会收这个尾。
            File(domain: "HomeDomain",
                 path: "Library/Preferences/com.apple.purplebuddy.plist",
                 data: BackupBuilder.px([
                    "SetupDone": true,
                    "BuddyDone": true,
                    "SetupState": "SetupDone",
                 ])),
        ]
    }

    // MARK: - ③ 通道 + 种子（仅 iOS < 14.5 必须）

    static func channelFiles(audience: String) -> [File] {
        [
            File(domain: "ManagedPreferencesDomain", path: "mobile/com.apple.MobileAsset.plist",
                 data: BackupBuilder.px(["MobileAssetAssetAudience": audience])),
            File(domain: "ManagedPreferencesDomain", path: "mobile/com.apple.seeding.plist",
                 data: BackupBuilder.px(["SeedProgram": "DeveloperSeed"])),
            File(domain: "ManagedPreferencesDomain", path: "mobile/.GlobalPreferences.plist",
                 data: BackupBuilder.px(["SeedGroup": "PublicBeta"])),
        ]
    }

    // MARK: - ④ 抹除监管（保留跳设置向导的两个标记，其余写空）

    static func revertFiles() -> [File] {
        [
            File(domain: "ConfigProfileDomain",
                 path: "Library/ConfigurationProfiles/CloudConfigurationDetails.plist",
                 data: BackupBuilder.px([
                    "IsSupervised": false,
                    "OrganizationName": "",
                    "CloudConfigurationUIComplete": true,
                    "SkipSetup": PallasConstants.skipSetup,
                 ])),
            File(domain: "HomeDomain", path: "Library/Preferences/com.apple.purplebuddy.plist",
                 data: BackupBuilder.px([
                    "SetupDone": true, "SetupFinishedAllSteps": true, "UserChoseLanguage": true,
                 ])),
            File(domain: "ManagedPreferencesDomain", path: "mobile/com.apple.applicationaccess.plist",
                 data: BackupBuilder.px([:])),
            File(domain: "ManagedPreferencesDomain", path: "mobile/com.apple.MobileAsset.plist",
                 data: BackupBuilder.px([:])),
            File(domain: "ManagedPreferencesDomain", path: "mobile/com.apple.seeding.plist",
                 data: BackupBuilder.px([:])),
            File(domain: "ManagedPreferencesDomain", path: "mobile/.GlobalPreferences.plist",
                 data: BackupBuilder.px([:])),
        ]
    }

    // MARK: - 恢复会话

    /// 构造部分备份 → 经隧道恢复进设备。label 用于日志。
    static func run(_ files: [File], label: String, log: @escaping Log) {
        // v0.3.7：恢复会话会阻塞几十秒（TLS 握手、端口被拒后换端口重试），
        // 原来是在按钮回调里同步跑 → 主线程卡死、界面无响应（真机 00:27 现象）。
        // 全部挪到后台队列，日志统一回主线程。
        // v0.3.19：v0.3.18 的诊断之所以在日志里一行都没有，是因为这里只把消息塞进界面列表、
        // 从没写进 pallas.log（stdout 已重定向到 Documents/pallas.log）。这里统一 print。
        let lg: Log = { msg, err in
            print("[Pallas] \(err ? "ERR" : "OK") \(msg)")
            DispatchQueue.main.async { log(msg, err) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // v0.3.28：恢复期间必须让本进程在后台活着。设备一进入恢复流程会接管屏幕，
            // 我们被切到后台几秒就被冻结，socket 停摆，设备等不到响应就把会话中止
            // （真机 syslog：卡在 Waiting for notification from SpringBoard 之后 9 秒断）
            var bgTask: UIBackgroundTaskIdentifier = .invalid
            #if canImport(UIKit)
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "pallas-restore") {
                // 到期回调：不做处理，交给系统回收
            }
            DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
            defer {
                DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
                if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
            }
            #endif
            do {
                let dir = try BackupBuilder.build(files: files, lockdown: lockdownInfo(), udid: udid)
                lg("备份目录已构造：\(files.count) 个文件 → \(dir.lastPathComponent)", false)
                for f in files {
                    lg("· \(f.domain) | \(f.path) | \(f.data.count) 字节", false)
                }
                // v0.3.18 诊断：清单行数为 0 时设备不会来要任何数据文件（症状＝重启了但没监管）
                let rows = BackupBuilder.manifestRowCount(dir.appendingPathComponent("Manifest.db"))
                let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                lg("备份目录自查：\(items.count) 个文件，Manifest.db 行数 \(rows)", rows <= 0 && !files.isEmpty)
                // v0.3.22：逐行看 file 列到底写进去多少字节（0 字节 = 设备一行都不会认）
                for line in BackupBuilder.manifestRowDebug(dir.appendingPathComponent("Manifest.db")) {
                    lg("清单行 \(line)", false)
                }
                // v0.3.23：文件行的归档结构（设备解析不了就把整张清单当空的）
                for line in BackupBuilder.manifestBlobCheck(dir.appendingPathComponent("Manifest.db")) {
                    lg("归档自查 \(line)", false)
                }
                // 阶段一（不请求重启）：此时系统不会进入"恢复模式"，不会杀 App，
                // 设备会把 3 个文件全部收下并存进 /private/var/.backup.i 暂存区。
                restoreSession(dir: dir, label: label, reboot: false, log: lg)
                try? FileManager.default.removeItem(at: dir)

                // 阶段二（请求重启、清单为空）：设备进入恢复模式会杀掉本 App，但那时
                // 它已经没有任何文件要向我们索取，于是自己走完收尾：把暂存区换成正式文件、
                // 然后按 RestoreShouldReboot 重启。这一段不需要我们活着。
                lg("预置完成，开始第二阶段：让设备自己提交暂存区", false)
                let commitDir = try BackupBuilder.build(files: [], lockdown: lockdownInfo(), udid: udid)
                lg("空清单目录：\(commitDir.lastPathComponent)", false)
                restoreSession(dir: commitDir, label: "提交", reboot: true, log: lg)
                try? FileManager.default.removeItem(at: commitDir)
            } catch {
                lg("构造备份失败：\(error.localizedDescription)", true)
            }
        }
    }

    /// 设备信息（Manifest.plist 的 Lockdown 字典）：优先用经隧道取回的真值。
    /// v0.3.22：只留三个键。以前把隧道取回的完整 lockdown（含 PasswordProtected/UsingPasscode/EscrowBag）
    /// 原样塞进去，设备会判成"加密备份"与 IsEncrypted=false 冲突，于是读完 Manifest.db 一个文件都不来要。
    /// 电脑端对照实验里能通的样例，Lockdown 都只有这三项。
    private static func lockdownInfo() -> [String: String] {
        var out: [String: String] = [
            "ProductType": DeviceInfo.productType,
            "ProductVersion": DeviceInfo.osVersion,
        ]
        if let ld = lockdown {
            for k in ["ProductType", "ProductVersion", "BuildVersion"] {
                if let v = ld[k], !v.isEmpty { out[k] = v }
            }
        }
        return out
    }

    /// mobilebackup2 恢复对话（等价 idevicebackup2 restore --system --skip-apps）。
    /// v0.3.29：reboot 由调用方给——阶段一必须不请求重启（否则 App 会被杀），
    /// 阶段二故意请求重启（设备自己收尾、把暂存区落盘）。
    private static func restoreSession(dir: URL, label: String, reboot: Bool, log: @escaping Log) {
        guard let udid = udid else {
            log("UDID 未取到：先点「① 起 muxer」", true)
            return
        }
        // v0.2.9：写入同样要读配对记录开 TLS
        guard TunnelProbe.shared.hasPairing else {
            log("配对文件缺失（重装会清空 Documents）：先导回 pallas.mobiledevicepairing 再跑", true)
            return
        }
        if TunnelProbe.chosenPeer == "10.7.0.1" && !TunnelProbe.shared.tunnelUp() {
            log("未检测到隧道：先连 LocalDevVPN，再跑 ①/②", true)
            return
        }
        setenv("PALLAS_PEER_IP", TunnelProbe.chosenPeer, 1)
        // v0.3.11：服务端口（AFC/backup2）与 lockdown 的监听地址不同。
        // 电脑侧实测：插 USB 走 usbmuxd 通；同一 Wi-Fi 下直连本机 Wi-Fi 地址也能通
        // （pymobiledevice3 的 mobdev2 路径返回 DLMessageVersionExchange），
        // 而 127.0.0.1 会被设备当场 RST、隧道地址 10.7.0.1 是空壳。
        // 所以这里把本机 Wi-Fi IPv4 交给 C 侧，③ 优先连它。
        let wifiIP = TunnelProbe.localIPv4s().first { ip in
            ip.hasPrefix("192.168.") || ip.hasPrefix("10.") && !ip.hasPrefix("10.7.") || ip.hasPrefix("172.")
        } ?? ""
        setenv("PALLAS_SVC_IP", wifiIP, 1)
        log("服务端口将走：\(wifiIP.isEmpty ? "(未取到本机 IPv4，回退 127.0.0.1)" : wifiIP)", false)
        // v0.3.29：阶段一 reboot=false（不惊动系统、不杀 App）；阶段二 reboot=true（设备自收尾）
        let rc = PallasBridge.restore(dir: dir, udid: udid, reboot: reboot) { msg, err in
            // v0.3.19：③ 的 C 日志以前同样只进界面，日志文件里查不到，这里补 print
            print("[Pallas] \(err ? "ERR" : "OK") \(msg)")
            DispatchQueue.main.async { log(msg, err) }
        }
        if rc != 0 {
            log("\(label) 恢复会话返回码 \(rc)", true)
        } else if reboot {
            log("\(label) 已交给设备：它会自己完成收尾并自动重启", false)
        } else {
            log("\(label) 完成：文件已进设备暂存区", false)
        }
    }
}
