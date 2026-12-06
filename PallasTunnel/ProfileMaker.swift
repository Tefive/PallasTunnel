import Foundation

/// ② 描述文件：内容与电脑端 profile_for() 一字不差（同载荷、同 ID）。
struct ProfileMaker {

    static func make(version: String, delay: Int) -> Data {
        let payload: [String: Any] = [
            "PayloadType": "com.apple.applicationaccess",
            "PayloadVersion": 1,
            "PayloadIdentifier": "com.pallas.restrictions",
            "PayloadUUID": UUID().uuidString,
            "PayloadDisplayName": "Software Update Delay",
            "forceDelayedSoftwareUpdates": true,
            "enforcedSoftwareUpdateDelay": delay,
        ]
        let root: [String: Any] = [
            "PayloadContent": [payload],
            "PayloadDisplayName": "Pallas \(version)",
            "PayloadIdentifier": "com.pallas.profile",
            "PayloadType": "Configuration",
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "PayloadScope": "System",
            "PayloadRemovalDisallowed": false,
            "PayloadDescription": "延迟更新到 \(version)（受监管设备专用）",
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)) ?? Data()
    }

    /// 回读确认（隧道版）：普通签名 App 扫不了配置目录，改走隧道里的
    /// com.apple.mobile.MCInstall 服务 GetProfileList，找 com.pallas.profile。
    /// TODO(API): minimuxer .core 的 profile 接口对齐后实现；当前返回 nil 表示"未知"，
    /// 界面按"请回 App 点确认"处理，不瞎猜。
    static func isInstalled() -> Bool? {
        #if canImport(Minimuxer)
        return nil // TODO: MCInstall GetProfileList 经隧道查询
        #else
        return nil
        #endif
    }
}
