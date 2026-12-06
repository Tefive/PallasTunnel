import SwiftUI

@main
struct PallasTunnelApp: App {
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
