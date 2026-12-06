import Foundation
import NetworkExtension

#if canImport(Minimuxer)
import Minimuxer
#endif
#if canImport(PallasCore)
import PallasCore
#endif

/// 隧道层（定稿实现）：
/// ⓪ 内置 VPN = 本工程 TunnelProv 扩展（源/目的对调回环，LocalDevVPN 同原理），
///    按需连接：首次系统授权后，含重启在内系统自动拉起。
/// ① minimuxer core.start → 假 usbmuxd(127.0.0.1:27015) + USBMUXD_SOCKET_ADDRESS 环境变量，
///    同进程的 PallasCore（libimobiledevice C）自动走隧道。
final class TunnelProbe {

    static let shared = TunnelProbe()

    static let ifaceIP = "10.7.1.1/32"
    static let peerIP = "10.7.0.1/32"
    static let providerBundleID = "com.pallas.tunnel.tunnelprov"
    static let ifaceKey = "TunnelIfaceIP"
    static let peerKey = "TunnelPeerIP"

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

    // MARK: - ⓪ 内置 VPN（按需连接）

    func startBuiltinVPN(log: @escaping (String, Bool) -> Void) {
        let lg = mainLog(log)
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error = error {
                lg("读取 VPN 配置失败：\(error.localizedDescription)", true)
                return
            }
            let m = managers?.first ?? NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.providerBundleID
            proto.serverAddress = "10.7.0.1"
            proto.providerConfiguration = [
                Self.ifaceKey: Self.ifaceIP,
                Self.peerKey: Self.peerIP,
            ]
            m.protocolConfiguration = proto
            m.localizedDescription = "Pallas Tunnel"
            m.isEnabled = true
            // 按需连接：首次授权后系统自动拉起（含重启后），客户无感
            m.isOnDemandEnabled = true
            m.onDemandRules = [NEOnDemandRuleConnect()]
            m.saveToPreferences { err in
                if let err = err {
                    lg("保存 VPN 配置失败：\(err.localizedDescription)（证书需带 packet-tunnel 能力）", true)
                    return
                }
                NETunnelProviderManager.loadAllFromPreferences { ms, _ in
                    let mm = ms?.first ?? m
                    do {
                        try mm.connection.startVPNTunnel()
                        lg("隧道启动中…首次会弹系统 VPN 授权，点「允许」", false)
                    } catch {
                        lg("startVPNTunnel：\(error.localizedDescription)", true)
                    }
                }
            }
        }
    }

    /// 关闭隧道：停 VPN + 关按需连接，把 VPN 名额还给客户。
    func stopTunnel(log: @escaping (String, Bool) -> Void) {
        let lg = mainLog(log)
        NETunnelProviderManager.loadAllFromPreferences { managers, _ in
            guard let managers = managers, !managers.isEmpty else {
                lg("没有已保存的 VPN 配置", false)
                return
            }
            for m in managers {
                m.connection.stopVPNTunnel()
                m.isOnDemandEnabled = false
                m.saveToPreferences { _ in }
            }
            lg("隧道已关闭，按需连接已解除（VPN 名额已归还）", false)
        }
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