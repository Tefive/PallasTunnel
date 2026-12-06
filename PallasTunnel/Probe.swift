import Foundation

// =============================================================================
// 隧道探测层（MVP 第一阶段）
//
// 目标只有一个：证明「本机回环隧道 → lockdown → com.apple.mobilebackup2」这条链
// 在真机上通。通了之后，电脑版那套部分备份恢复命令原样搬进来就是完整产品。
//
// ⚠️ 集成说明：minimuxer 是 Swift 包（SideStore/minimuxer, develop 分支），
// 公开 API 以仓库 Sources/MinimuxerApi.swift 为准。下面标 TODO 的调用名
// 以首次 CI 编译报错为准修正——这是脚手架，不是一次成型的代码。
// =============================================================================

#if canImport(Minimuxer)
import Minimuxer
#endif

final class TunnelProbe {

    static let shared = TunnelProbe()

    /// 配对文件存放位置（SideStore 生态的 .mobiledevicepairing）
    var pairingPath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("pallas.mobiledevicepairing").path
    }

    var hasPairing: Bool {
        FileManager.default.fileExists(atPath: pairingPath)
    }

    /// 从「文件」App 导入配对文件
    func importPairing(from src: URL) throws {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        let dst = URL(fileURLWithPath: pairingPath)
        if FileManager.default.fileExists(atPath: dst.path) {
            try FileManager.default.removeItem(at: dst)
        }
        try FileManager.default.copyItem(at: src, to: dst)
    }

    /// 第零步：起内置 VPN（EMProxy，minimuxer 自带的预编译 WireGuard 回环服务器）
    /// 不依赖 LocalDevVPN。需要签名的 App ID 具备 NetworkExtension（packet-tunnel）能力：
    /// 巨魔签随便给；全能签/企业证书需卖家确认开了该能力，否则此步失败。
    ///
    /// 【定稿】配置为按需连接（NEOnDemandRuleConnect + isOnDemandEnabled=true）：
    /// 首次点一下完成系统 VPN 授权，此后（含重启后）系统自动拉起隧道扩展，
    /// 客户无感。⓪按钮仅首次授权时需要。
    func startBuiltinVPN(log: @escaping (String, Bool) -> Void) {
        #if canImport(Minimuxer)
        // TODO(API): 以 MinimuxerApi.swift 为准。README 组合根给出 .emproxy 入口，
        // 预期形态：启动 EMProxy 回环服务器 + 安装/启动 packet tunnel 配置。
        // TODO(集成): NETunnelProviderManager 设 isOnDemandEnabled=true +
        //             onDemandRules=[NEOnDemandRuleConnect()]，实现重启后自动就位。
        log("TODO: EMProxy 内置 VPN 启动（待接口对齐，按需连接模式）", true)
        #else
        log("minimuxer 模块未链接（检查 SPM 依赖解析）", true)
        #endif
    }

    /// 关闭隧道：停 VPN + 关按需连接，把 VPN 名额还给客户（加速器/真 VPN 要用）。
    /// ④ 抹除监管完成后自动调用；界面也有手动按钮。删 App 时 iOS 会连配置一起清掉。
    func stopTunnel(log: @escaping (String, Bool) -> Void) {
        #if canImport(Minimuxer)
        // TODO(API): NETunnelProviderManager stopVPNTunnel +
        //            isOnDemandEnabled=false 保存配置；minimuxer .network 挂接解除
        log("TODO: 隧道已请求关闭（待接口对齐）", false)
        #else
        log("minimuxer 模块未链接", true)
        #endif
    }

    /// 第一步：起 minimuxer（.localVPN 模式，自动发现 utun 对端）
    /// 前置条件：第零步的内置 VPN 已连接
    func start(log: @escaping (String, Bool) -> Void) {
        #if canImport(Minimuxer)
        // TODO(API): 以 MinimuxerApi.swift 为准。README 给出的组合根：
        //   Minimuxer.shared(backend:) → .network（路径监控/端点挂接）
        //   .emproxy（WireGuard 回环服务器）  .gateway（libimobiledevice 桥）
        // 预期调用形态（待编译确认）：
        //   let m = Minimuxer.shared(backend: .libimobiledevice)
        //   try await m.network.attachLocalVPN()
        log("minimuxer 模块已链接，开始挂接本机回环端点…", false)
        log("TODO: 挂接调用待与 MinimuxerApi.swift 对齐（首次编译后修正）", true)
        #else
        log("minimuxer 模块未链接（检查 SPM 依赖解析）", true)
        #endif
    }

    /// 第二步：探测备份服务能不能开
    /// 等价于电脑版日志里那行 Started "com.apple.mobilebackup2"
    func probeBackupService(log: @escaping (String, Bool) -> Void) {
        #if canImport(Minimuxer)
        // TODO(API): 走 DeviceGateway 的 libimobiledevice 后端：
        //   idevice_new → lockdownd_client_new_with_handshake
        //   → lockdownd_start_service("com.apple.mobilebackup2")
        // 若包内未暴露该 C 接口，则在 DeviceGateway 里加一个薄封装（开源可改）。
        log("TODO: lockdown 握手 + 启动 mobilebackup2（待接口对齐）", true)
        #else
        log("minimuxer 模块未链接", true)
        #endif
    }

    /// 第三步（验证通过后启用）：把 IsSupervised=YES 当部分备份恢复进设备
    /// 协议对话与电脑版 idevicebackup2 完全一致，文件内容复用 Supervise.swift 的构造
    func writeSupervised(log: @escaping (String, Bool) -> Void) {
        log("TODO: 部分备份恢复（第二阶段，先过探测）", true)
    }
}
