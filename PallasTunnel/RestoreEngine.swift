import Foundation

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

    // MARK: - ① 开启监管（不写延迟、不写通道）

    static func superviseFiles(org: String = "Pallas") -> [File] {
        [
            File(domain: "ConfigProfileDomain",
                 path: "Library/ConfigurationProfiles/CloudConfigurationDetails.plist",
                 data: BackupBuilder.px([
                    "IsSupervised": true,
                    "OrganizationName": org,
                    "CloudConfigurationUIComplete": true,
                    "SkipSetup": PallasConstants.skipSetup,
                 ])),
            File(domain: "ManagedPreferencesDomain",
                 path: "mobile/com.apple.purplebuddy.plist",
                 data: BackupBuilder.px([
                    "SetupDone": true, "SetupFinishedAllSteps": true, "UserChoseLanguage": true,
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
            File(domain: "ManagedPreferencesDomain", path: "mobile/com.apple.purplebuddy.plist",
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
        do {
            let dir = try BackupBuilder.build(files: files, lockdown: lockdownInfo())
            log("备份目录已构造：\(files.count) 个文件 → \(dir.lastPathComponent)", false)
            for f in files {
                log("· \(f.domain) | \(f.path) | \(f.data.count) 字节", false)
            }
            restoreSession(dir: dir, label: label, log: log)
            try? FileManager.default.removeItem(at: dir)
        } catch {
            log("构造备份失败：\(error.localizedDescription)", true)
        }
    }

    /// 设备信息（Manifest.plist 的 Lockdown 字典）。
    /// 本机 sysctl 能拿到的先填；序列号/UDID 等需经隧道 lockdown GetValue（TODO 对齐后补全）。
    private static func lockdownInfo() -> [String: String] {
        var d: [String: String] = [
            "ProductType": DeviceInfo.productType,
            "ProductVersion": DeviceInfo.osVersion,
            "HardwareModel": DeviceInfo.hardwareModel,
        ]
        // TODO(API): 经 minimuxer gateway 的 lockdown GetValue 补
        // BuildVersion / DeviceName / SerialNumber / UniqueDeviceID / UniqueChipID
        return d
    }

    /// mobilebackup2 恢复对话（等价 idevicebackup2 restore --system --skip-apps）。
    ///
    /// 实现路线（按优先级）：
    /// A. minimuxer 的 DeviceGateway 内嵌 libimobiledevice（C），其中就有 mobilebackup2.c——
    ///    若包已暴露该接口，直接调；
    /// B. 未暴露则在 DeviceGateway 加薄封装（开源可改），把 idevicebackup2.c 的 do_restore
    ///    流程编进来，连接绑定到隧道提供的 lockdown 服务端口。
    /// 对话要点：DLMessageVersionExchange(300) → DeviceReady → Restore 请求 →
    ///    设备索要 Manifest/Info/Status/数据文件 → 逐件上传 → RestoreResult。
    private static func restoreSession(dir: URL, label: String, log: @escaping Log) {
        #if canImport(Minimuxer)
        // TODO(API): 以 DeviceGateway 实际暴露的接口为准（首轮编译后对齐）
        log("TODO: \(label) 恢复会话待接 mobilebackup2 接口（备份目录已就绪）", true)
        #else
        log("minimuxer 模块未链接", true)
        #endif
    }
}
