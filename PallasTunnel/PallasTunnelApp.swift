import SwiftUI
import Darwin

@main
struct PallasTunnelApp: App {
    init() {
        // stdout/stderr 重定向到 Documents/pallas.log：
        // minimuxer 内部只走 print，闪退后靠这份文件验尸（文件 App 可见/可拉取）
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = docs.appendingPathComponent("pallas.log").path
        freopen(path, "a", stdout)
        freopen(path, "a", stderr)
        setvbuf(stdout, nil, _IONBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)
        print("[Pallas] ==== log start \(Date()) v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") ====")

        // v0.2.6：进程一启动就把 usbmuxd 地址钉在我们自己的端口上，并立刻开始监听。
        // libimobiledevice 只在“第一次取地址”时生效，若那一刻指向一个还没监听的端口，
        // 失败结果会被它缓存，之后全部返回 -3（这就是 ② 反复 -3 的最后一环）。
        setenv("USBMUXD_SOCKET_ADDRESS", PallasMux.socketAddress, 1)
        PallasMux.shared.startEarly()
        print("[Pallas] usbmuxd 固定为 \(PallasMux.socketAddress)（应用启动即监听）")

        // v0.2.8：库里开 TLS 要读“宿主配对记录”，默认路径 /var/db/Apple/Lockdown 在 iOS 沙箱里
        // 根本不存在。我们把 userpref 的读取改成从 App 容器来（见 pallas_userpref.c）。
        let ldir = docs.appendingPathComponent("lockdown").path
        try? FileManager.default.createDirectory(atPath: ldir, withIntermediateDirectories: true)
        setenv("PALLAS_PAIRING_PATH", TunnelProbe.shared.pairingPath, 1)
        setenv("PALLAS_LOCKDOWN_DIR", ldir, 1)
        print("[Pallas] 配对记录路径=\(TunnelProbe.shared.pairingPath) 存在=\(TunnelProbe.shared.hasPairing)")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    // 「文件」App / 微信"用其他应用打开" → Pallas：直接导入配对文件
                    do {
                        try TunnelProbe.shared.importPairing(from: url)
                        NotificationCenter.default.post(name: .pallasPairingImported, object: nil)
                    } catch {
                        NotificationCenter.default.post(name: .pallasPairingImportFailed,
                                                        object: error.localizedDescription)
                    }
                }
        }
    }
}

extension Notification.Name {
    static let pallasPairingImported = Notification.Name("PallasPairingImported")
    static let pallasPairingImportFailed = Notification.Name("PallasPairingImportFailed")
}
