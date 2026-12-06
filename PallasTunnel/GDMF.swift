import Foundation

/// 苹果 gdmf 资产查询：与电脑端 probe_target / resolve_entry 同一套逻辑。
/// 手机本身有网，直接查，不需要经过设备代理。
struct GDMF {

    static let assetsURL = "https://gdmf.apple.com/v2/assets"
    static let releaseAudience = "01c1d682-6e8f-4908-b724-5501fe3f5e5c"
    static let altFallback     = "c724cb61-e974-42d3-a911-ffd4dce11eda"

    /// gdmf 的证书链在部分系统上不被信任，电脑端同样跳过校验（仅对该域名）
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg, delegate: InsecureGDMFDelegate(), delegateQueue: nil)
    }()

    private class InsecureGDMFDelegate: NSObject, URLSessionDelegate {
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.host == "gdmf.apple.com",
               let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }

    struct ProbeResult {
        let ok: Bool
        let message: String
        let audience: String?   // 非空 = 走旧版通道
    }

    /// 用指定延迟天数问苹果，看目标版本是否可返回。
    /// 旧版目录条目两段查：先拿 AlternateAssetAudienceUUID，再用它查一次。
    static func probe(target: Target, delay: Int,
                      completion: @escaping (ProbeResult) -> Void) {
        var req: [String: Any] = [
            "ClientVersion": 2, "CompatibilityVersion": 20,
            "AssetType": "com.apple.MobileAsset.SoftwareUpdate",
            "Supervised": true, "ProductVersion": "0", "BuildVersion": "0",
            "ProductType": DeviceInfo.productType,
            "HWModelStr": DeviceInfo.hardwareModel,
            "DeviceName": DeviceInfo.isIPad ? "iPad" : "iPhone",
            "AssetAudience": releaseAudience,
            "DelayRequested": delay > 0,
            "DelayPeriod": delay,
        ]
        query(req) { res in
            guard let assets = res?["Assets"] as? [[String: Any]], !assets.isEmpty else {
                completion(ProbeResult(ok: false,
                    message: "服务器未返回资产（机型可能不支持，或窗口已关闭）", audience: nil))
                return
            }
            if !target.alternate {
                let hit = assets.contains { ($0["Build"] as? String) == target.build }
                completion(ProbeResult(ok: hit,
                    message: hit ? "服务器可返回 \(target.version)，延迟 \(delay) 天"
                                 : "未命中目标（返回 \(summarize(assets))）",
                    audience: nil))
                return
            }
            // 旧版目录：取真实 audience 再查一次
            var alt: String?
            for a in assets {
                if (a["EnableAlternateAssetAudience"] as? Bool) == true,
                   let u = a["AlternateAssetAudienceUUID"] as? String {
                    alt = u; break
                }
            }
            guard let alt = alt else {
                completion(ProbeResult(ok: false,
                    message: "主资产未携带旧版通道信息（窗口可能已关闭）", audience: nil))
                return
            }
            req["AssetAudience"] = alt
            query(req) { res2 in
                let assets2 = res2?["Assets"] as? [[String: Any]] ?? []
                let hit = assets2.contains { ($0["Build"] as? String) == target.build }
                completion(ProbeResult(ok: hit,
                    message: hit ? "旧版通道可返回 \(target.version)，audience=\(alt)"
                                 : "旧版通道未命中（返回 \(summarize(assets2))）",
                    audience: hit ? alt : nil))
            }
        }
    }

    /// 同版本多个候选天数从小到大试，命中即停（与电脑端 resolve_entry 一致）。
    /// 全部失败时返回 nil，由界面决定是否用兜底值。
    static func resolve(target: Target, pool: [Target],
                        completion: @escaping (Int?, String?, String) -> Void) {
        var delays = Set([target.delay])
        for t in pool where t.os == target.os && t.version == target.version && t.build == target.build {
            delays.insert(t.delay)
        }
        let sorted = delays.sorted()
        var last = "没有可用的延迟天数"
        func step(_ i: Int) {
            if i >= sorted.count {
                completion(nil, nil, last)
                return
            }
            probe(target: target, delay: sorted[i]) { r in
                if r.ok {
                    completion(sorted[i], r.audience, r.message)
                } else {
                    last = r.message
                    step(i + 1)
                }
            }
        }
        step(0)
    }

    // MARK: - 底层

    private static func query(_ body: [String: Any],
                              completion: @escaping ([String: Any]?) -> Void) {
        var req = URLRequest(url: URL(string: assetsURL)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Pallas-Tool", forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        session.dataTask(with: req) { data, _, _ in
            guard let data = data, let text = String(data: data, encoding: .utf8) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            // 返回是 JWT 形态：header.payload.signature，payload 是 base64 的 JSON
            let parts = text.split(separator: ".")
            guard parts.count >= 2 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var b64 = String(parts[1])
            while b64.count % 4 != 0 { b64 += "=" }
            guard let raw = Data(base64Encoded: b64),
                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(obj) }
        }.resume()
    }

    private static func summarize(_ assets: [[String: Any]]) -> String {
        assets.prefix(4).map {
            "\(($0["OSVersion"] as? String ?? "?").replacingOccurrences(of: "9.9.", with: ""))/\($0["Build"] as? String ?? "?")"
        }.joined(separator: ", ")
    }
}
