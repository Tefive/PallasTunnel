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

    static func pairingUDID() -> String? { pairingValue("UDID") }

    static func pairingValue(_ key: String) -> String? {
        guard let data = FileManager.default.contents(atPath: TunnelProbe.shared.pairingPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist[key] as? String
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

    /// v0.1.7：自架回声监听（0.0.0.0:62079）＋ BSD socket 经 10.7.0.1:62079 往返 ping/pong。
    /// 区分"回环隧道传不了数据"与"lockdownd 自己 reset TCP 客户端"。
    static func loopbackEchoTest() -> String {
        let lfd = socket(AF_INET, SOCK_STREAM, 0)
        guard lfd >= 0 else { return "listener socket 失败" }
        defer { close(lfd) }
        var on: Int32 = 1
        setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var la = sockaddr_in()
        la.sin_family = sa_family_t(AF_INET)
        la.sin_port = UInt16(62079).bigEndian
        la.sin_addr.s_addr = INADDR_ANY.bigEndian
        let brc = withUnsafePointer(to: &la) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard brc == 0, listen(lfd, 1) == 0 else { return "bind/listen 失败 errno=\(errno)" }
        let cfd = socket(AF_INET, SOCK_STREAM, 0)
        guard cfd >= 0 else { return "client socket 失败" }
        defer { close(cfd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var ca = sockaddr_in()
        ca.sin_family = sa_family_t(AF_INET)
        ca.sin_port = UInt16(62079).bigEndian
        ca.sin_addr.s_addr = inet_addr("10.7.0.1")
        let crc = withUnsafePointer(to: &ca) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(cfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard crc == 0 else { return "connect 失败 errno=\(errno)" }
        let afd = accept(lfd, nil, nil)
        guard afd >= 0 else { return "accept 失败 errno=\(errno)" }
        defer { close(afd) }
        setsockopt(afd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var ping = Array("ping".utf8)
        guard send(cfd, &ping, 4, 0) == 4 else { return "client send 失败 errno=\(errno)" }
        var buf = [UInt8](repeating: 0, count: 4)
        guard recv(afd, &buf, 4, MSG_WAITALL) == 4 else { return "server recv 失败 errno=\(errno)（隧道去程断）" }
        var pong = Array("pong".utf8)
        guard send(afd, &pong, 4, 0) == 4 else { return "server send 失败 errno=\(errno)" }
        guard recv(cfd, &buf, 4, MSG_WAITALL) == 4 else { return "client recv 失败 errno=\(errno)（隧道回程断）" }
        return String(decoding: buf, as: UTF8.self) == "pong" ? "ping/pong 往返正常（隧道能传数据）" : "应答内容不对"
    }

    /// v0.1.7：连 62078 后不发任何数据，静等 1 秒看对端是否主动 reset/close。
    static func lockdownIdleProbe() -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket 失败" }
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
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
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, 0)
        if n == 0 { return "对端空闲即关闭（EOF）" }
        if n < 0 { return errno == 54 ? "空闲即被 RST（errno 54）" : "静默无数据（errno=\(errno)，超时属正常）" }
        return "收到意外数据 \(b)"
    }

    /// v0.1.6：纯 BSD socket 发 lockdown QueryType，不经过 libimobiledevice/假 usbmuxd。
    /// v0.2.0：ip 参数化——同时探隧道对端与设备本机回环，决定握手走哪个地址。
    static func lockdownQueryType(ip: String = "10.7.0.1") -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket 失败" }
        defer { close(fd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(62078).bigEndian
        addr.sin_addr.s_addr = inet_addr(ip)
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
            return "应答 \(text[r.upperBound..<e.lowerBound])（握手可用）"
        }
        return "应答原文前 120 字：\(String(text.prefix(120)))"
    }

    /// v0.3.4：本机所有 IPv4（不含回环）。
    /// 用途：设备自己连自己——服务端口（afc/mobilebackup2）在 Wi-Fi 地址上是真监听的。
    static func localIPv4s() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return out }
        defer { freeifaddrs(ifap) }
        var cur = ifap
        while let p = cur {
            let ifa = p.pointee
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("127.") && !out.contains(ip) { out.append(ip) }
                }
            }
            cur = ifa.ifa_next
        }
        return out
    }

    /// v0.3.4：全流程统一用这个地址（lockdown + 服务端口）。
    static var chosenPeer = "10.7.0.1"

    /// v0.3.4：依次直探 62078，第一个应答的地址胜出。
    /// 真机 23:12 的教训：隧道（LocalDevVPN）能连 62078，但 StartService 拿到的
    /// afc/mobilebackup2 端口在隧道上连不上（MuxError -3）；同一台设备自己的
    /// Wi-Fi 地址上这些端口是真实监听的（电脑侧 LAN 直连实测可通）。
    static func choosePeer(log: @escaping (String, Bool) -> Void) -> String {
        var cands = localIPv4s()
        cands.append("10.7.0.1")
        for ip in cands {
            let r = lockdownQueryType(ip: ip)
            log("lockdown 直探 \(ip): \(r)", false)
            if r.contains("握手可用") { chosenPeer = ip; return ip }
        }
        chosenPeer = "10.7.0.1"
        return chosenPeer
    }

    /// v0.2.0：探测结论 → 握手该连哪个地址。
    static func preferredPeerIP() -> String {
        let loopback = lockdownQueryType(ip: "127.0.0.1")
        if loopback.contains("握手可用") { return "127.0.0.1" }
        return choosePeer { _, _ in }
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
                // v0.2.0：先判断握手该连哪个地址（回环直连优先，隧道对端兜底）
                let peerIP = Self.choosePeer(log: lg)
                await m.core.bindConnectionConfig(ConnectionConfigBinding(
                    setTunnelIfaceIp: { _ in },
                    setTunnelPeerIp: { _ in },
                    setTunnelPeerSubnetMask: { _ in },
                    setTunnelPeerReachable: { _ in },
                    setTunnelIfaceSubnetMask: { _ in },
                    getRemoteServerIp: { "" },
                    setRemoteReachable: { _ in },
                    getOverrideTunnelPeerIp: { peerIP },
                    setOverrideTunnelPeerReachable: { _ in },
                    getConnectionMode: { .localVPN }
                ))
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
                // v0.1.4：开 C 库调试输出（stderr 已重定向进 pallas.log），
                // 握手失败的具体错误码会在崩溃前落盘，供下一轮精确修复
                setenv("IDEVICE_DEBUG", "1", 1)
                setenv("USBMUXD_DEBUG", "1", 1)
                // v0.1.7：调试开关改由 CPallas 真调用（dlsym 因 dead-strip 取不到符号）
                #if canImport(PallasCore)
                lg("C 库调试开关：\(PallasBridge.enableDebug() == 1 ? "idevice 调试已开" : "失败")", false)
                // v0.2.1：StartSession 需要 SystemBUID（跳过 ValidatePair 后由我们自己起会话）
                PallasBridge.setSystemBUID(Self.pairingValue("SystemBUID"))
                lg("SystemBUID：\(Self.pairingValue("SystemBUID") == nil ? "缺失" : "已装载")", false)
                #endif
                lg("lockdown 直探 本机127.0.0.1: \(Self.lockdownQueryType(ip: "127.0.0.1"))", false)
                lg("握手地址选定：\(peerIP)", false)
                lg("预检：tunnel=\(tunnelUp()) muxerPort=\(Self.muxerPortUp()) peer27015=\(Self.peerPortUp())", false)
                // v0.2.5：先起自己的 usbmuxd（27015）再启动 minimuxer，
                // 保证 libimobiledevice 第一次取地址时看到的就是我们；
                // minimuxer 自己的假 usbmuxd 在构建时被挪到 27017，不会再抢这个端口。
                let earlyUDID = Self.pairingUDID()
                let muxOK = PallasMux.shared.configure(pairingPath: pairingPath,
                                                       udid: earlyUDID ?? "",
                                                       buid: Self.pairingValue("SystemBUID"))
                setenv("USBMUXD_SOCKET_ADDRESS", PallasMux.socketAddress, 1)
                lg(muxOK ? "PallasMux 已就位（\(PallasMux.socketAddress)），C 库走自建 usbmuxd"
                         : "PallasMux 启动失败：\(PallasMux.socketAddress) 被占用？", !muxOK)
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

                // v0.2.4：minimuxer 启动过程中会把 USBMUXD_SOCKET_ADDRESS 写回自己的地址，
                // 这里再压一次，确保后续 C 调用走我们自己的 27015。
                setenv("USBMUXD_SOCKET_ADDRESS", PallasMux.socketAddress, 1)
                lg("C 库地址已锁定：\(PallasMux.socketAddress)", false)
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
            // v0.2.8：② 不再依赖假 usbmuxd（C 侧自造网络设备直连 10.7.0.1:62078），
            // 这里只等隧道生效，等不到也照连，让 C 侧把真实错误打出来
            var waited = 0
            while !TunnelProbe.shared.tunnelUp() && waited < 8 {
                Thread.sleep(forTimeInterval: 1); waited += 1
            }
            // v0.2.9：库里开 TLS 必须能读到配对记录，缺文件就没必要往下试
            let missingPairing = !TunnelProbe.shared.hasPairing
            lg("隧道检查：tunnel=\(TunnelProbe.shared.tunnelUp())  配对文件=\(TunnelProbe.shared.hasPairing ? "在" : "缺失")", missingPairing)
            if missingPairing {
                lg("配对文件没了（重装会清空 Documents）：把 pallas.mobiledevicepairing 存进「文件 → 我的 iPhone → Pallas Tunnel」，或从微信直接「用其他应用打开」导进来，再点 ②", true)
                return
            }
            setenv("PALLAS_PEER_IP", TunnelProbe.chosenPeer, 1)
            lg("C 侧对端：\(TunnelProbe.chosenPeer)（服务端口也走这个地址）", false)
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