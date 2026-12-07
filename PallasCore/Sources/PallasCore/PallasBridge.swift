import Foundation
import CPallas

/// libimobiledevice C 桥的 Swift 门面。
/// 连接自动走 minimuxer 在同进程设置的假 usbmuxd（回环隧道）。
public enum PallasBridge {

    /// C 回调不能捕获上下文 → 用盒子对象经 void* 透传。
    private final class LogBox {
        let log: (String, Bool) -> Void
        init(_ log: @escaping (String, Bool) -> Void) { self.log = log }
    }

    private static let cb: pallas_log_cb = { msg, isErr, ctx in
        guard let msg = msg, let ctx = ctx else { return }
        let box = Unmanaged<LogBox>.fromOpaque(ctx).takeUnretainedValue()
        box.log(String(cString: msg), isErr != 0)
    }

    /// 探测 mobilebackup2 服务（等价电脑版那行 Started 日志）。
    public static func probe(udid: String, log: @escaping (String, Bool) -> Void) -> Bool {
        let box = LogBox(log)
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        return pallas_probe(udid, cb, ctx) == 0
    }

    /// v0.1.7：开启 libimobiledevice/libusbmuxd 调试输出（stderr → pallas.log）。
    public static func enableDebug() -> Int32 { pallas_enable_debug() }

    /// v0.3.0：崩溃时把调用栈写进日志（信号处理器在 C 侧安装）。
    public static func installCrashHandler() { pallas_install_crash_handler() }

    /// v0.2.1：把配对记录里的 SystemBUID 交给 C 桥（StartSession 用，跳过 ValidatePair）。
    public static func setSystemBUID(_ buid: String?) {
        if let buid = buid {
            buid.withCString { pallas_set_system_buid($0) }
        } else {
            pallas_set_system_buid(nil)
        }
    }

    /// 取 lockdown 值（Manifest.plist 的 Lockdown 字典用）。
    public static func lockdownValue(udid: String, key: String) -> String? {
        var out: UnsafeMutablePointer<CChar>? = nil
        let rc = pallas_lockdown_value(udid, key, &out)
        guard rc == 0, let out = out else { return nil }
        defer { free(out) }
        return String(cString: out)
    }

    /// 部分备份恢复。reboot=true 时设备恢复后自动重启（与电脑版一致）。
    /// system=true 走系统域；false 走用户域（v0.3.30 新增，域与重启是两个独立维度）。
    @discardableResult
    public static func restore(dir: URL, udid: String, reboot: Bool, system: Bool = true,
                               log: @escaping (String, Bool) -> Void) -> Int32 {
        let box = LogBox(log)
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        return pallas_restore(dir.path, udid, reboot ? 1 : 0, system ? 1 : 0, cb, ctx)
    }
}