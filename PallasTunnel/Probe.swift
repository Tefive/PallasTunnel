import Foundation
import Darwin

#if canImport(Minimuxer)
import Minimuxer
#endif
#if canImport(PallasCore)
import PallasCore
#endif

/// 隧道层（定稿实现·外置隧道模式）：
/// 隧道由 App Store 版 LocalDevVPN 提供（系统级 utun，与原本内置扩展同原理）。
/// Pallas 本体不含 VPN 扩展、不需要 packet-tunnel entitlement → 任意证书可签（含全能签免费企业证）。
/// ① minimuxer core.start → 假 usbmuxd(127.0.0.1:27015) + USBMUXD_SOCKET_ADDRESS 环境变量，
///    同进程的 PallasCore（libimobiledevice C）自动走隧道。
final class TunnelProbe {

    static let shared = TunnelProbe()

    static let ifaceAddr = "10.7.1.1"   // LocalDevVPN 默认隧道接口地址
    static let peerAddr = "10.7.0.1"

    /// 配对文件存放位置（SideStore 生态的 .mobiledevicepairing）
    var pairingPath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("pallas.mobiledevicepairing").path
    }

    var hasPairing: Bool {
        FileManager.default.fileExists(atPath: pairingPath)
    }

    /// 免选择器兜底：App 的 Documents 目录在「文件」App 里可见
    /// （On My iPhone → Pallas Tunnel）。把配对文件拖进去即自动认领。
    func scanDocuments() -> Bool {
        if hasPairing { return true }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let found = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension == "mobiledevicepairing" && $0.path != pairingPath })
        if let found = found {
            try? importPairing(from: found)
        }
        return hasPairing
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

    private func mainLog(_ log: @escaping (String, Bool) -> Void) -> (String, Bool) -> Void {
        { msg, err in DispatchQueue.main.async { log(msg, err) } }
    }

    // MARK: - 外置隧道检测（LocalDevVPN 是否已连接）

    /// 纯 getifaddrs 看 utun 接口地址，不发起网络连接、不触发本地网络权限弹窗。
    func tunnelUp() -> Bool {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return false }
        defer { freeifaddrs(ifap) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            if (Int32(p.pointee.ifa_flags) & IFF_UP) != 0,
               let addr = p.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
                   String(cString: host) == Self.ifaceAddr {
                    return true
                }
            }
            cur = p.pointee.ifa_next
        }
        return false
    }

    // MARK: - ① 起 minimuxer

    func start(log: @escaping (String, Bool) -> Void) {
        let lg = mainLog(log)
        #if canImport(Minimuxer)
        guard hasPairing else {
            lg("尚未导入配对文件（先用安卓配对助手或电脑版导出工具）", true)
            return
        }
        Task {
            do {
                let content = try String(contentsOfFile: pairingPath, encoding: .utf8)
                let m = Minimuxer.shared
                m.set(MinimuxerParams(backend: .libimobiledevice))
                await m.core.bindConnectionConfig(ConnectionConfigBinding(
                    setTunnelIfaceIp: { _ in },
                    setTunnelPeerIp: { _ in },
                    setTunnelPeerSubnetMask: { _ in },
                    setTunnelPeerReachable: { _ in },
                    setTunnelIfaceSubnetMask: { _ in },
                    getRemoteServerIp: { "" },
                    setRemoteReachable: { _ in },
                    getOverrideTunnelPeerIp: { "10.7.0.1" },
                    setOverrideTunnelPeerReachable: { _ in },
                    getConnectionMode: { .localVPN }
                ))
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
                try await m.core.start(pairingFile: content, mountPath: docs)
                lg("minimuxer 已启动（假 usbmuxd 就位，C 库自动走隧道）", false)

                let udid = try await m.core.fetchUDID()
                RestoreEngine.udid = udid
                lg("设备 UDID：\(udid)", false)

                var ld: [String: String] = [:]
                for key in ["ProductType", "ProductVersion", "HardwareModel", "BuildVersion",
                            "DeviceName", "SerialNumber", "UniqueDeviceID", "UniqueChipID"] {
                    if let v = try? await m.gateway.getLockdownValue(key: key) { ld[key] = v }
                }
                RestoreEngine.lockdown = ld
                lg("Lockdown 信息 \(ld.count) 项已取（Manifest 用）", false)
                lg("注意：minimuxer 要求 Wi-Fi 接口在线（设置里 Wi-Fi 开着即可）", false)
            } catch {
                lg("minimuxer 启动失败：\(error)", true)
            }
        }
        #else
        lg("minimuxer 模块未链接（检查 SPM 依赖解析）", true)
        #endif
    }

    // MARK: - ② 探测备份服务

    func probeBackupService(log: @escaping (String, Bool) -> Void) {
        let lg = mainLog(log)
        #if canImport(PallasCore)
        guard let udid = RestoreEngine.udid else {
            lg("先点「启动隧道」拿到 UDID", true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            if PallasBridge.probe(udid: udid, log: lg) {
                lg("探测通过：可以执行写入", false)
            }
        }
        #else
        lg("PallasCore 模块未链接", true)
        #endif
    }

    // MARK: - ③ 写入（界面四步按钮走 RestoreEngine，这里保留单步入口）

    func writeSupervised(log: @escaping (String, Bool) -> Void) {
        RestoreEngine.run(RestoreEngine.superviseFiles(), label: "① 开启监管", log: log)
    }
}