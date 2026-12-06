import NetworkExtension

/// 回环隧道扩展：与 SideStore/LocalDevVPN 的 TunnelProv 同原理——
/// 把进入 utun 的 IPv4 包源/目的地址对调后写回，
/// 使本机 lockdown/usbmux 服务在 peer IP 下"别名"可达。
/// 不需要 WireGuard、不需要 EMProxy、不需要电脑。
class PacketTunnelProvider: NEPacketTunnelProvider {

    static let ifaceIPKey = "TunnelIfaceIP"
    static let peerIPKey = "TunnelPeerIP"
    static let defaultIfaceIP = "10.7.1.1/32"
    static let defaultPeerIP = "10.7.0.1/32"

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let cfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let ifaceStr = options?[Self.ifaceIPKey] as? String ?? cfg?[Self.ifaceIPKey] as? String ?? Self.defaultIfaceIP
        let peerStr = options?[Self.peerIPKey] as? String ?? cfg?[Self.peerIPKey] as? String ?? Self.defaultPeerIP

        let iface = CIDREndpoint(ifaceStr, defaultPrefix: 32)
        let peer = CIDREndpoint(peerStr, defaultPrefix: 32)

        let ipv4 = NEIPv4Settings(addresses: [iface.ip], subnetMasks: [iface.subnetMask])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: peer.ip, subnetMask: peer.subnetMask)]
        ipv4.excludedRoutes = [.default()]

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peer.ip)
        settings.ipv4Settings = ipv4

        setTunnelNetworkSettings(settings) { error in
            if let error = error {
                completionHandler(error)
                return
            }
            self.swapLoop()
            completionHandler(nil)
        }
    }

    /// 读包 → IPv4 头 src/dst 对调 → 写回，递归续读。
    private func swapLoop() {
        packetFlow.readPackets { packets, protocols in
            var modified = packets
            for i in modified.indices where protocols[i].int32Value == AF_INET && modified[i].count >= 20 {
                modified[i].withUnsafeMutableBytes { bytes in
                    guard let ptr = bytes.baseAddress?.assumingMemoryBound(to: UInt32.self) else { return }
                    let src = ptr[3]
                    let dst = ptr[4]
                    ptr[3] = dst
                    ptr[4] = src
                }
            }
            self.packetFlow.writePackets(modified, withProtocols: protocols)
            self.swapLoop()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}