import Foundation
import Darwin
import UIKit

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
        { msg, err in
            print("[Pallas] \(err ? "ERR" : "OK") \(msg)")
            DispatchQueue.main.async { log(msg, err) }
        }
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

    // MARK: - 工具

    static func pairingUDID() -> String? {
        guard let data = FileManager.default.contents(atPath: TunnelProbe.shared.pairingPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist["UDID"] as? String
    }

    static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }

    /// 假 usbmuxd(127.0.0.1:27015) 是否在听。握手前的就位检查，
    /// 避开 libimobiledevice 握手失败路径的 free 野指针缺陷。
    static func muxerPortUp() -> Bool { portUp("127.0.0.1") }

    /// 隧道对端(10.7.0.1:27015) TCP 是否可达（走 LocalDevVPN 回环）。
    static func peerPortUp() -> Bool { portUp("10.7.0.1") }

    static func portUp(_ ip: String) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(27015).bigEndian
        addr.sin_addr.s_addr = inet_addr(ip)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    // MARK: - ① 起 minimuxer

    /// v0.1.6：libimobiledevice/libusbmuxd 的调试等级只能调函数开（环境变量无效），
    /// 用 dlsym 直取符号，避免依赖头文件暴露。开启后 C 库详细日志走 stderr → pallas.log。
    static func enableCLibDebug() -> String {
        var done: [String] = []
        for name in ["idevice_set_debug_level", "usbmuxd_set_debug_level"] {
            if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) {
                let fn = unsafeBitCast(sym, to: (@convention(c) (Int32) -> Void).self)
                fn(1)
                done.append(name)
            }
        }
        return done.isEmpty ? "未找到符号（调试未开启）" : done.joined(separator: ", ")
    }

    /// v0.1.6：纯 BSD socket 直连 10.7.0.1:62078 发 lockdown QueryType，
    /// 不经过 libimobiledevice/假 usbmuxd，验证回环隧道能否承载真实 lockdown 数据交换。
    static func lockdownQueryType() -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket 失败" }
        defer { close(fd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(62078).bigEndian
        addr.sin_addr.s_addr = inet_addr("10.7.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return "connect 失败 errno=\(errno)" }
        let plist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>"
        let body = Array(plist.utf8)
        var lenBE = UInt32(body.count).bigEndian
        let hdr = withUnsafeBytes(of: &lenBE) { Array($0) }
        guard send(fd, hdr, 4, 0) == 4, send(fd, body, body.count, 0) == body.count else {
            return "send 失败 errno=\(errno)"
        }
        var rh = [UInt8](repeating: 0, count: 4)
        guard recv(fd, &rh, 4, MSG_WAITALL) == 4 else { return "recv 头失败 errno=\(errno)" }
        let n = Int(UInt32(rh[0]) << 24 | UInt32(rh[1]) << 16 | UInt32(rh[2]) << 8 | UInt32(rh[3]))
        guard n > 0, n < 65536 else { return "响应长度异常 \(n)" }
        var rb = [UInt8](repeating: 0, count: n)
        guard recv(fd, &rb, n, MSG_WAITALL) == n else { return "recv 体失败 errno=\(errno)" }
        let text = String(decoding: rb, as: UTF8.self)
        if let r = text.range(of: "<string>"), let e = text.range(of: "</string>", range: r.upperBound..<text.endIndex) {
            return "应答 \(text[r.upperBound..<e.lowerBound])（隧道数据交换正常）"
        }
        return "应答原文前 120 字：\(String(text.prefix(120)))"
    }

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
                // v0.1.4：开 C 库调试输出（stderr 已重定向进 pallas.log），
                // 握手失败的具体错误码会在崩溃前落盘，供下一轮精确修复
                setenv("IDEVICE_DEBUG", "1", 1)
                setenv("USBMUXD_DEBUG", "1", 1)
                // v0.1.6：环境变量对这两个库无效，必须调函数开关（dlsym 直取符号）
                lg("C 库调试开关：\(Self.enableCLibDebug())", false)
                lg("lockdown QueryType 直探：\(Self.lockdownQueryType())", false)
                lg("预检：tunnel=\(tunnelUp()) muxerPort=\(Self.muxerPortUp()) peer27015=\(Self.peerPortUp())", false)
                try await m.core.start(pairingFile: content, mountPath: docs)
                lg("minimuxer 已启动（假 usbmuxd 就位，C 库自动走隧道）", false)

                // UDID 直接读配对文件，不再走 lockdown 握手：
                // libimobiledevice 二进制在握手失败路径有 free 野指针缺陷（6 份真机崩溃日志实锤），
                // core.start 刚返回时隧道未稳，立即握手必踩 → 启动阶段零握手。
                guard let udid = Self.pairingUDID() else {
                    lg("配对文件缺 UDID 键：请用补过 UDID 的导出文件重新导入", true)
                    return
                }
                RestoreEngine.udid = udid
                lg("设备 UDID（配对文件）：\(udid)", false)
                RestoreEngine.lockdown = [
                    "ProductType": DeviceInfo.productType,
                    "ProductVersion": DeviceInfo.osVersion,
                    "HardwareModel": DeviceInfo.hardwareModel,
                    "BuildVersion": Self.sysctlString("kern.osversion"),
                    "DeviceName": UIDevice.current.name,
                    "UniqueDeviceID": udid,
                ]
                lg("Manifest 设备信息已用本机值＋配对 UDID 组装（零握手）", false)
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
            lg("先点「① 起 muxer」", true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // 等假 usbmuxd 就位再握手（最多 10 秒），避开失败路径缺陷
            var waited = 0
            while !Self.muxerPortUp() && waited < 10 {
                Thread.sleep(forTimeInterval: 1); waited += 1
            }
            guard Self.muxerPortUp() else {
                lg("muxer 端口未就位：重连 LocalDevVPN 后重点 ①", true)
                return
            }
            Thread.sleep(forTimeInterval: 1)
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