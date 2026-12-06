import Foundation
import Network
import UIKit

/// 本地 HTTP 服务 + 跳 Safari：与电脑端扫码安装同一原理，
/// 只是把「局域网 IP」换成 127.0.0.1，App 自己serve自己。
final class ProfileServer {

    private var listener: NWListener?
    private var profileData = Data()
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private(set) var port: UInt16 = 0

    /// 起服务并跳 Safari。成功返回 URL；失败返回 nil。
    func serveAndOpen(profile: Data, completion: @escaping (URL?) -> Void) {
        profileData = profile

        // 跳去 Safari 后 App 会被挂起，先申请后台宽限，够下载一个 2KB 文件
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "PallasProfileServe") { [weak self] in
            self?.stop()
        }

        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            listener = l
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.port = l.port?.rawValue ?? 0
                    let url = URL(string: "http://127.0.0.1:\(self.port)/delay.mobileconfig")!
                    DispatchQueue.main.async {
                        UIApplication.shared.open(url, options: [:]) { opened in
                            completion(opened ? url : nil)
                        }
                    }
                case .failed:
                    DispatchQueue.main.async { completion(nil) }
                    self.stop()
                default:
                    break
                }
            }
            l.start(queue: DispatchQueue.global(qos: .userInitiated))
            // 兜底：3 分钟没人下载就收摊
            DispatchQueue.global().asyncAfter(deadline: .now() + 180) { [weak self] in
                self?.stop()
            }
        } catch {
            completion(nil)
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: DispatchQueue.global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, _, _ in
            guard let self = self else { conn.cancel(); return }
            // 无论请求什么路径都回描述文件（本机回环，只有 Safari 会来）
            let head = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: application/x-apple-aspen-config\r\n"
                + "Content-Length: \(self.profileData.count)\r\n"
                + "Content-Disposition: attachment; filename=\"delay.mobileconfig\"\r\n"
                + "Connection: close\r\n\r\n"
            var out = Data(head.utf8)
            out.append(self.profileData)
            conn.send(content: out, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }
}
