import Foundation
import CryptoKit
import SQLite3

/// 部分备份目录构造器：与电脑版 build_partial_backup() 逐字节一致。
/// 这是"手机冒充电脑"的核心道具——构造一个最小备份目录，
/// 交给 mobilebackup2 恢复进设备，落点与电脑版完全相同。
struct BackupBuilder {

    /// SQLite 需要显式声明「用完自己拷一份」
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct File {
        let domain: String
        let path: String
        let data: Data
    }

    /// 二进制 plist（电脑版 px()）
    static func px(_ dict: [String: Any]) -> Data {
        (try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)) ?? Data()
    }

    /// ConfigProfileDomain 在备份协议里的真实域名（电脑版 _map_domain）
    static func mapDomain(_ d: String) -> String {
        d == "ConfigProfileDomain"
            ? "SysSharedContainerDomain-systemgroup.com.apple.configurationprofiles" : d
    }

    private static func wstr(_ buf: inout Data, _ s: String) {
        let b = Data(s.utf8)
        var len = UInt16(b.count).bigEndian
        buf.append(Data(bytes: &len, count: 2))
        buf.append(b)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha1(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    /// files → 最小备份目录（Manifest.mbdb / Info / Status / Manifest.plist + sha1 命名的数据文件）
    /// lockdown：设备信息字典（经隧道 lockdown GetValue 取得；nil 时用空字典，与电脑版降级行为一致）
    /// keybag：nil 用内置模板（iPhone 实测可用）；iPad 需探针会话取本机 keybag（二期）
    /// udid：数据文件要按「<UDID>/<前两位>/<fileID>」摆放——设备来要的就是这个相对路径（v0.3.19 真机对照实验结论）
    static func build(files: [File], lockdown: [String: String]? = nil,
                      keybag: Data? = nil, udid: String? = nil) throws -> URL {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("PallasBackup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        var mbdb = Data([0x6D, 0x62, 0x64, 0x62, 0x05, 0x00])  // "mbdb\x05\x00"
        var rnd = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        var seenDirs = Set<String>()

        let tail16 = Data([0,0,0,0,0,0,0,0,0,0,0x01,0xF5,0,0,0x01,0xF5])
        let flags  = Data([0x04, 0x00])

        for f in files {
            let mapped = mapDomain(f.domain)
            let parts = f.path.split(separator: "/").map(String.init)
            var dirs = [""]
            for i in 1..<parts.count { dirs.append(parts[0..<i].joined(separator: "/")) }
            for d in dirs {
                let key = mapped + "|" + d
                if seenDirs.contains(key) { continue }
                seenDirs.insert(key)
                wstr(&mbdb, mapped); wstr(&mbdb, d)
                mbdb.append(Data([0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x41,0xFF]))
                mbdb.append(tail16)
                mbdb.append(rnd)
                mbdb.append(Data(count: 8))
                mbdb.append(flags)
            }
            wstr(&mbdb, mapped); wstr(&mbdb, f.path)
            mbdb.append(Data([0xFF,0xFF,0x00,0x14]))
            mbdb.append(sha1(f.data))
            mbdb.append(Data([0xFF,0xFF,0x81,0xFF]))
            mbdb.append(tail16)
            mbdb.append(rnd)
            var size = UInt64(f.data.count).bigEndian
            mbdb.append(Data(bytes: &size, count: 8))
            mbdb.append(flags)

            let name = hex(sha1(Data((mapped + "-" + f.path).utf8)))
            try f.data.write(to: out.appendingPathComponent(name))
            // v0.3.19：设备来要数据文件时带的是「<UDID>/<前两位>/<fileID>」，
            // 只有放在这个相对路径下它才找得到（放根目录会被直接跳过 → 重启没监管）
            if let udid, !udid.isEmpty {
                let deep = out.appendingPathComponent(udid).appendingPathComponent(String(name.prefix(2)))
                try? FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
                try? f.data.write(to: deep.appendingPathComponent(name))
            }
            rnd = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        }

        try mbdb.write(to: out.appendingPathComponent("Manifest.mbdb"))
        try infoPlist.write(to: out.appendingPathComponent("Info.plist"))
        try statusPlist.write(to: out.appendingPathComponent("Status.plist"))
        try manifestPlist(lockdown: lockdown, keybag: keybag)
            .write(to: out.appendingPathComponent("Manifest.plist"))
        try writeManifestDB(files: files, to: out.appendingPathComponent("Manifest.db"))
        return out
    }

    /// 诊断：Manifest.db 里到底写进去几行（0 行 = 设备拿到清单也不会来要文件）
    static func manifestRowCount(_ dbURL: URL) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return -1
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM Files", -1, &stmt, nil) == SQLITE_OK else {
            return -2
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -3 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    // MARK: - v0.3.17：Manifest.db（iOS 10+ 恢复的真清单）

    /// 诊断：每行 file 列的实际字节数（0 = 归档没生成出来，设备会一行都不认）
    static func manifestRowDebug(_ dbURL: URL) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return ["打不开 Manifest.db"]
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT domain, relativePath, flags, length(file), substr(file,1,4) FROM Files",
            -1, &stmt, nil) == SQLITE_OK else { return ["查询失败"] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let domain = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "?"
            let path = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let flags = sqlite3_column_int(stmt, 2)
            let len = sqlite3_column_int(stmt, 3)
            var head = ""
            if let raw = sqlite3_column_blob(stmt, 4), sqlite3_column_bytes(stmt, 4) > 0 {
                let ptr = raw.assumingMemoryBound(to: UInt8.self)
                head = (0..<min(4, Int(sqlite3_column_bytes(stmt, 4)))).map { String(format: "%02x", ptr[$0]) }.joined()
            }
            out.append("\(domain.prefix(12))… | \(path.isEmpty ? "(域根)" : path) | flags \(flags) | blob \(len) | \(head)")
        }
        return out
    }

    /// v0.3.23 诊断：文件行的归档结构对不对。
    /// 设备按真机格式（$objects[1] 的字典里数字内联）解析，解析不了就整行作废。
    /// 电脑版通过样本的 blob 长度是 528（文件行）/415·422·446（目录行）。
    static func manifestBlobCheck(_ dbURL: URL) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return ["打不开 Manifest.db"]
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT relativePath, file FROM Files WHERE flags=1", -1, &stmt, nil) == SQLITE_OK else {
            return ["查询失败"]
        }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let n = Int(sqlite3_column_bytes(stmt, 1))
            guard let raw = sqlite3_column_blob(stmt, 1), n > 0 else {
                out.append("\(path) → blob 为空"); continue
            }
            let data = Data(bytes: raw, count: n)
            var verdict = "解析失败"
            if let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
               let top = obj as? [String: Any] {
                let archiver = top["$archiver"] as? String ?? "无"
                let objects = top["$objects"] as? [Any] ?? []
                let meta = objects.count > 1 ? objects[1] as? [String: Any] : nil
                // 数字内联 = Birth 是普通数字；若变成 keyed-archive 的 UID，设备会认不出
                let inline = (meta?["Birth"] as? NSNumber) != nil
                var className = "?"
                if let last = objects.last as? [String: Any] {
                    className = last["$classname"] as? String ?? "?"
                }
                verdict = "archiver=\(archiver) 对象数=\(objects.count) meta键=\(meta?.count ?? 0) 数字内联=\(inline ? "是" : "否") class=\(className)"
            }
            out.append("\(path) → blob \(n) 字节，\(verdict)")
        }
        return out
    }

    // MARK: - v0.3.19：Manifest.db 的 file 列（NSKeyedArchiver / MBFile）
    /// 一行 file 列的归档数据（真机备份同构：$archiver=NSKeyedArchiver，$version=100000）
    static func archiveMBFile(relativePath: String, flags: Int, size: Int, mode: Int,
                              protectionClass: Int, digest: Data?, date: Date = Date()) -> Data {
        let obj = PallasMBFile(date: date, flags: flags, mode: mode,
                               protectionClass: protectionClass,
                               relativePath: relativePath, size: size, digest: digest)
        return (try? NSKeyedArchiver.archivedData(withRootObject: obj,
                                                 requiringSecureCoding: false)) ?? Data()
    }

    /// 设备恢复时按顺序要 Status.plist → Manifest.plist → Manifest.db，
    /// 拿到 Manifest.db 才照着它逐条来要数据文件。只给 Manifest.mbdb 会报
    /// MBErrorDomain/4「No such file or directory ... Manifest.db」。
    static func writeManifestDB(files: [File], to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if db != nil { sqlite3_close(db) }
            throw NSError(domain: "Pallas.ManifestDB", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_close(db) }

        let ddl = "CREATE TABLE Files (fileID TEXT PRIMARY KEY, domain TEXT, relativePath TEXT, flags INTEGER, file BLOB);"
        guard sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "Pallas.ManifestDB", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
        // v0.3.22：这一步是整条链路的命门。真机备份的 Manifest.db 里 user_version=2，
        // 缺了它设备读完库一个数据文件都不来要（日志表现为要完 Info.plist 就沉默），
        // 于是"恢复成功"却什么都没写进设备。电脑端 A/B 实测：只加这一句就恢复索要。
        _ = sqlite3_exec(db, """
            PRAGMA user_version = 2;
            CREATE TABLE IF NOT EXISTS Properties (key TEXT PRIMARY KEY, value BLOB);
            CREATE INDEX IF NOT EXISTS FilesDomainIdx ON Files(domain);
            CREATE INDEX IF NOT EXISTS FilesRelativePathIdx ON Files(relativePath);
            CREATE INDEX IF NOT EXISTS FilesFlagsIdx ON Files(flags);
            """, nil, nil, nil)
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO Files (fileID, domain, relativePath, flags, file) VALUES (?,?,?,?,?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "Pallas.ManifestDB", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_finalize(stmt) }

        let now = Date()
        var inserted = Set<String>()

        func insert(domain: String, path: String, flags: Int, size: Int,
                    mode: Int, digest: Data?) throws {
            let key = domain + "|" + path
            if inserted.contains(key) { return }
            inserted.insert(key)
            let fileID = hex(sha1(Data((domain + "-" + path).utf8)))
            let blob = archiveMBFile(relativePath: path, flags: 0, size: size, mode: mode,
                                     protectionClass: flags == 1 ? 3 : 0,
                                     digest: digest, date: now)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, fileID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, domain, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, path, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 4, Int32(flags))
            _ = blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 5, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "Pallas.ManifestDB", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }

        for f in files {
            let mapped = mapDomain(f.domain)
            // 域根行（relativePath 为空）。缺了它设备落盘时报
            // rename error: No such file or directory (MBErrorDomain/2)
            try insert(domain: mapped, path: "", flags: 2, size: 0, mode: 0o40755, digest: nil)
            let parts = f.path.split(separator: "/").map(String.init)
            if parts.count > 1 {
                for i in 1..<parts.count {
                    try insert(domain: mapped, path: parts[0..<i].joined(separator: "/"),
                               flags: 2, size: 0, mode: 0o40755, digest: nil)
                }
            }
            // 文件行必须带 Digest（内容 SHA-1）：少了它设备下完文件算摘要对不上，
            // 报 Digest didn't match for some files (MBErrorDomain/205)
            try insert(domain: mapped, path: f.path, flags: 1, size: f.data.count,
                       mode: 0o100644, digest: sha1(f.data))
        }
    }

    // MARK: - 固定件（与电脑版字节一致）

    static let infoPlist = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    </dict>
    </plist>
    """.utf8)

    static let statusPlist = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>BackupState</key>
    \t<string>new</string>
    \t<key>Date</key>
    \t<date>2026-01-01T00:00:00Z</date>
    \t<key>IsFullBackup</key>
    \t<true/>
    \t<key>SnapshotState</key>
    \t<string>finished</string>
    \t<key>UUID</key>
    \t<string>00000000-0000-0000-0000-000000000000</string>
    \t<key>Version</key>
    \t<string>3.3</string>
    </dict>
    </plist>
    """.utf8)

    static func manifestPlist(lockdown: [String: String]?, keybag: Data?) -> Data {
        let bag = keybag ?? Data(base64Encoded: PallasConstants.manifestKeyBagB64) ?? Data()
        let root: [String: Any] = [
            "BackupKeyBag": bag,
            "Lockdown": lockdown ?? [:],
            "SystemDomainsVersion": "20.0",
            "IsEncrypted": false,
            "WasPasscodeSet": false,
            "Version": "10.0",
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)) ?? Data()
    }
}

/// 设备端解归档用的 MBFile。类名必须正好是 MBFile：
/// 设备读到 file 列会按归档里的 "$classname" 去认自己的 MBFile 类，
/// 名字对不上就静默跳过整行（这也是"恢复成功但没监管"的直接原因之一）。
@objc(MBFile)
final class PallasMBFile: NSObject, NSCoding {
    let birth: Int
    let flags: Int
    let groupID: Int
    let inodeNumber: Int
    let lastModified: Int
    let lastStatusChange: Int
    let mode: Int
    let protectionClass: Int
    let relativePath: String
    let size: Int
    let userID: Int
    let digest: Data?

    init(date: Date, flags: Int, mode: Int, protectionClass: Int,
         relativePath: String, size: Int, digest: Data?) {
        let ts = Int(date.timeIntervalSince1970)
        birth = ts
        self.flags = flags
        groupID = 501
        inodeNumber = 147173
        lastModified = ts
        lastStatusChange = ts
        self.mode = mode
        self.protectionClass = protectionClass
        self.relativePath = relativePath
        self.size = size
        userID = 501
        self.digest = digest
        super.init()
    }

    func encode(with coder: NSCoder) {
        // v0.3.23：这里必须用「基本类型」重载，不能用 encode(NSNumber)。
        // 用 NSNumber 时归档里每个数字都变成 $objects 里的独立对象引用，
        // 设备按真机格式（数字内联在 meta 字典里）解析会失败，整张 manifest
        // 被当成空表 → 一个数据文件都不来要（就是"恢复成功但没监管"）。
        coder.encode(Int64(birth), forKey: "Birth")
        if let digest { coder.encode(digest as NSData, forKey: "Digest") }
        coder.encode(Int64(flags), forKey: "Flags")
        coder.encode(Int64(groupID), forKey: "GroupID")
        coder.encode(Int64(inodeNumber), forKey: "InodeNumber")
        coder.encode(Int64(lastModified), forKey: "LastModified")
        coder.encode(Int64(lastStatusChange), forKey: "LastStatusChange")
        coder.encode(Int64(mode), forKey: "Mode")
        coder.encode(Int64(protectionClass), forKey: "ProtectionClass")
        coder.encode(relativePath as NSString, forKey: "RelativePath")
        coder.encode(Int64(size), forKey: "Size")
        coder.encode(Int64(userID), forKey: "UserID")
    }

    required init?(coder: NSCoder) {
        birth = coder.decodeInteger(forKey: "Birth")
        flags = coder.decodeInteger(forKey: "Flags")
        groupID = coder.decodeInteger(forKey: "GroupID")
        inodeNumber = coder.decodeInteger(forKey: "InodeNumber")
        lastModified = coder.decodeInteger(forKey: "LastModified")
        lastStatusChange = coder.decodeInteger(forKey: "LastStatusChange")
        mode = coder.decodeInteger(forKey: "Mode")
        protectionClass = coder.decodeInteger(forKey: "ProtectionClass")
        relativePath = (coder.decodeObject(forKey: "RelativePath") as? String) ?? ""
        size = coder.decodeInteger(forKey: "Size")
        userID = coder.decodeInteger(forKey: "UserID")
        digest = coder.decodeObject(forKey: "Digest") as? Data
    }
}
