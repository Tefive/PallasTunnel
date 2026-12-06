import Foundation

/// 最小 CIDR 端点解析（只保留隧道需要的部分）。
struct CIDREndpoint {
    let ip: String
    let prefix: Int
    let subnetMask: String

    init(_ input: String, defaultPrefix: Int = 32) {
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", omittingEmptySubsequences: false)
        let ipPart = String(parts.first ?? "")
        self.ip = ipPart.isEmpty ? "0.0.0.0" : ipPart
        if parts.count == 2, let p = Int(parts[1]), (0...32).contains(p) {
            self.prefix = p
        } else {
            self.prefix = defaultPrefix
        }
        let mask: UInt32 = prefix == 0 ? 0 : (prefix >= 32 ? 0xFFFFFFFF : ~((1 << (32 - prefix)) - 1))
        self.subnetMask = "\((mask >> 24) & 0xFF).\((mask >> 16) & 0xFF).\((mask >> 8) & 0xFF).\(mask & 0xFF)"
    }
}