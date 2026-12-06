import Foundation
import CPallas

/// libimobiledevice C 桥的 Swift 门面。
/// 连接自动走 minimuxer 在同进程设置的假 usbmuxd（回环隧道）。
public enum PallasBridge {

    /// 探测 mobilebackup2 服务（等价电脑版那行 Started 日志）。
    public static func probe(udid: String, log: @escaping (String, Bool) -> Void) -> Bool {
        let cb: pallas_log_cb = { msg, isErr in
            guard let msg = msg else { return }
            log(String(cString: msg), isErr != 0)
        }
        return pallas_probe(udid, cb) == 0
    }

    /// 取 lockdown 值（Manifest.plist 的 Lockdown 字典用）。
    public static func lockdownValue(udid: String, key: String) -> String? {
        var out: UnsafeMutablePointer<CChar>? = nil
        let rc = pallas_lockdown_value(udid, key, &out)
        guard rc == 0, let out = out else { return nil }
        defer { free(out) }
        return String(cString: out)
    }

    /// 部分备份恢复。reboot=true 时设备恢复后自动重启（① 必须）。
    @discardableResult
    public static func restore(dir: URL, udid: String, reboot: Bool,
                               log: @escaping (String, Bool) -> Void) -> Int32 {
        let cb: pallas_log_cb = { msg, isErr in
            guard let msg = msg else { return }
            log(String(cString: msg), isErr != 0)
        }
        return pallas_restore(dir.path, udid, reboot ? 1 : 0, cb)
    }
}