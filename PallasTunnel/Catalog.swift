import Foundation

/// 在线版本清单：与电脑端同一个数据源、同一套解析规则。
/// delay（延迟天数）由清单直接给出，不在本机另算，保证两端一致。
struct Target: Identifiable {
    let id = UUID()
    let os: String          // iOS / iPadOS
    let version: String     // 18.7.8
    let build: String       // 22H352
    let delay: Int
    let alternate: Bool     // 旧版目录（需要 audience）
    let latest: Bool

    var label: String {
        "\(os) \(version) (\(build)) · 延迟\(delay)天 · \(alternate ? "旧版目录" : "主更新目录")"
    }
}

struct Catalog {

    static let url = "https://dhinakg.github.io/check-pallas/minified-v3.json"

    /// 拉清单并过滤出本机类型（iPhone→iOS / iPad→iPadOS）的条目
    static func fetch(completion: @escaping (Result<[Target], Error>) -> Void) {
        var req = URLRequest(url: URL(string: url)!)
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { data, _, err in
            if let err = err {
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }
            do {
                guard let data = data,
                      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw NSError(domain: "Pallas", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "清单格式不对"])
                }
                let wantOS = DeviceInfo.isIPad ? "iPadOS" : "iOS"
                var out: [Target] = []
                for (group, value) in root {
                    if group.hasPrefix("_") { continue }
                    guard group.hasPrefix("iOS") || group.hasPrefix("iPadOS")
                            || group.hasPrefix("September"),
                          let entries = value as? [[String: Any]] else { continue }
                    for e in entries {
                        guard let name = e["name"] as? String,
                              let t = parseName(name), t.0 == wantOS else { continue }
                        out.append(Target(os: t.0, version: t.1, build: t.2,
                                          delay: (e["delay"] as? Int) ?? 0,
                                          alternate: (e["alternate"] as? Bool) ?? false,
                                          latest: (e["latest"] as? Bool) ?? false))
                    }
                }
                // 同版本多个延迟天数时全部保留，探测时从小到大试（与电脑端 resolve_entry 一致）
                out.sort { versionTuple($0.version) > versionTuple($1.version) }
                DispatchQueue.main.async { completion(.success(out)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }.resume()
    }

    /// "iOS 18.7.8 (22H352)" → (iOS, 18.7.8, 22H352)
    static func parseName(_ name: String) -> (String, String, String)? {
        let re = try? NSRegularExpression(pattern: "^(iOS|iPadOS)\\s+([\\d.]+)\\s+\\((\\w+)\\)")
        let range = NSRange(name.startIndex..., in: name)
        guard let m = re?.firstMatch(in: name, range: range), m.numberOfRanges == 4,
              let r0 = Range(m.range(at: 1), in: name),
              let r1 = Range(m.range(at: 2), in: name),
              let r2 = Range(m.range(at: 3), in: name) else { return nil }
        return (String(name[r0]), String(name[r1]), String(name[r2]))
    }

    static func versionTuple(_ s: String) -> (Int, Int, Int) {
        var parts = s.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        while parts.count < 3 { parts.append(0) }
        return (parts[0], parts[1], parts[2])
    }
}
