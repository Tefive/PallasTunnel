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
