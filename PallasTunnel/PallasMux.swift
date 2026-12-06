//
//  PallasMux.swift
//  PallasTunnel
//
//  v0.2.4：自建的最小 usbmuxd（127.0.0.1:27016）。
//  背景：minimuxer 自带的假 usbmuxd 只在“对端接入”那一刻记下隧道 IP，
//  该值被清空后 ListDevices 会回空表，libimobiledevice 直接报 -3（no device），
//  而且我们无法从外部干预它的内部状态。这里自己起一个，只实现 libimobiledevice
//  真正用到的四条消息：ListDevices / ReadPairRecord / ReadBUID / Listen。
//  设备一律报告为 ConnectionType=Network + NetworkAddress=隧道对端，
//  这样库会直接连 10.7.0.1:端口，不经过任何端口转发。
//

import Foundation
import Network

final class PallasMux {

    static let shared = PallasMux()

    /// v0.2.5：直接占用 27015（libimobiledevice 认定/缓存的默认地址）。
    /// minimuxer 自带的假 usbmuxd 在构建时被改到 27017，不会冲突。
    static let port: UInt16 = 27015
    static var socketAddress: String { "127.0.0.1:\(port)" }

    /// 隧道对端（设备侧）地址
    private let peerIP = "10.7.0.1"

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "pallas.mux", qos: .userInitiated)
    private var udid: String = ""
    private var pairData: Data = Data()
    private var buid: String = ""

    private init() {}

    // MARK: - 生命周期

    /// 启动时立刻开始监听（此时还不知道 UDID，先空着，取到后再 configure 补上）。
    func startEarly() {
        _ = ensureListening()
    }

    @discardableResult
    func configure(pairingPath: String, udid: String, buid: String?) -> Bool {
        self.udid = udid
        self.pairData = (try? Data(contentsOf: URL(fileURLWithPath: pairingPath))) ?? self.pairData
        self.buid = buid ?? self.buid
        return ensureListening()
    }

    private func ensureListening() -> Bool {
        if listener != nil { return true }
        guard let p = NWEndpoint.Port(rawValue: Self.port) else { return false }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: p)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { state in
                if case .ready = state { NSLog("[PallasMux] listening on \(Self.socketAddress)") }
                if case .failed(let e) = state { NSLog("[PallasMux] listener failed: \(e)") }
            }
            l.start(queue: queue)
            listener = l
            return true
        } catch {
            NSLog("[PallasMux] create listener error: \(error)")
            return false
        }
    }

    // MARK: - 连接处理

    private func accept(_ conn: NWConnection) {
        NSLog("[PallasMux] accept: 有连接进来")
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: NSLog("[PallasMux] conn ready")
            case .failed(let e): NSLog("[PallasMux] conn failed: \(e)")
            case .waiting(let e): NSLog("[PallasMux] conn waiting: \(e)")
            case .cancelled: NSLog("[PallasMux] conn cancelled")
            default: break
            }
        }
        conn.start(queue: queue)
        readHeader(conn)
    }

    private func readHeader(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, err in
            guard let self = self else { return }
            if let err = err { NSLog("[PallasMux] readHeader error: \(err)"); conn.cancel(); return }
            guard let d = data, d.count == 4 else { NSLog("[PallasMux] readHeader 收到 \(data?.count ?? -1) 字节后断开"); conn.cancel(); return }
            let total = Int(d.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian })
            guard total >= 16, total < (1 << 20) else { conn.cancel(); return }
            let bodyLen = total - 4
            conn.receive(minimumIncompleteLength: bodyLen, maximumLength: bodyLen) { body, _, _, _ in
                guard let body = body, body.count == bodyLen else { conn.cancel(); return }
                var frame = d
                frame.append(body)
                self.handleFrame(frame, on: conn)
                self.readHeader(conn)
            }
        }
    }

    private func handleFrame(_ frame: Data, on conn: NWConnection) {
        guard frame.count >= 16 else { return }
        let msgType = frame.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let tag = frame.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let payload = frame.subdata(in: 16..<frame.count)

        let request = (try? PropertyListSerialization.propertyList(from: payload, options: [], format: nil)) as? [String: Any]
        let type = (request?["MessageType"] as? String) ?? ""
        NSLog("[PallasMux] msg: \(type)")

        var reply: [String: Any] = [:]

        switch type {
        case "ListDevices":
            reply = ["DeviceList": [deviceEntry()]]
        case "ReadPairRecord":
            reply = ["PairRecordData": pairData]
        case "ReadBUID":
            reply = ["BUID": buid]
        case "Listen":
            reply = ["MessageType": "Result", "Number": 0]
        default:
            reply = ["MessageType": "Result", "Number": 0]
        }

        guard let xml = try? PropertyListSerialization.data(fromPropertyList: reply, format: .xml, options: 0) else { return }
        var out = Data()
        var len = UInt32(16 + xml.count).bigEndian
        var ver = UInt32(1).bigEndian
        var msg = UInt32(msgType).bigEndian
        var tg = UInt32(tag).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &ver) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &msg) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &tg) { out.append(contentsOf: $0) }
        out.append(xml)

        conn.send(content: out, completion: .contentProcessed { _ in })
    }

    /// 一条“网络型”设备记录：库看到 ConnectionType=Network 会直接连 NetworkAddress:端口
    private func deviceEntry() -> [String: Any] {
        [
            "DeviceID": 1,
            "MessageType": "Attached",
            "Properties": [
                "ConnectionType": "Network",
                "DeviceID": 1,
                "InterfaceIndex": 0,
                "NetworkAddress": sockaddrData(peerIP),
                "SerialNumber": udid,
                "EscapedFullServiceName": "\(udid)._apple-mobdev2._tcp.local",
            ] as [String: Any],
        ]
    }

    /// 152 字节 sockaddr_storage 布局（libusbmuxd 按这个结构体解析）
    private func sockaddrData(_ ip: String) -> Data {
        var data = Data(count: 152)
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        if inet_pton(AF_INET, ip, &sa.sin_addr) == 1 {
            withUnsafeBytes(of: sa) { src in
                data.withUnsafeMutableBytes { dst in dst.copyMemory(from: src) }
            }
        }
        return data
    }
}
