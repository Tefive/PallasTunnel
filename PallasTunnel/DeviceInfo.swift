import Foundation

/// 本机信息：机型、系统版本、是否旧版分支（<14.5 需要写通道值）
struct DeviceInfo {

    static func sysctlString(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buf, &size, nil, 0)
        return String(cString: buf)
    }

    /// iPhone13,2 这类标识
    static var productType: String { sysctlString("hw.machine") }

    /// D53gAP 这类主板号（gdmf 查询用，大小写敏感，查询侧会做变体重试）
    static var hardwareModel: String { sysctlString("hw.model") }

    static var isIPad: Bool { productType.hasPrefix("iPad") }

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.patchVersion == 0 { return "\(v.majorVersion).\(v.minorVersion)" }
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static var osTuple: (Int, Int, Int) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return (v.majorVersion, v.minorVersion, v.patchVersion)
    }

    /// 与电脑端 is_legacy 相同：iOS < 14.5 系统不会自己查旧版通道
    static var isLegacy: Bool { osTuple < (14, 5, 0) }

    static var displayName: String {
        let names: [String: String] = [
            "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
            "iPhone11,8": "iPhone XR",
            "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
            "iPhone12,8": "iPhone SE (2nd)",
            "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
            "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
            "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
            "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,6": "iPhone SE (3rd)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
            "iPad13,1": "iPad Air (4th)", "iPad13,2": "iPad Air (4th)",
            "iPad14,1": "iPad mini (6th)", "iPad14,2": "iPad mini (6th)",
        ]
        return names[productType] ?? productType
    }
}
