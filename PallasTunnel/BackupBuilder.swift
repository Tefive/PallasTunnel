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
    static func build(files: [File], lockdown: [String: String]? = nil,
                      keybag: Data? = nil) throws -> URL {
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

        func insert(domain: String, path: String, flags: Int, size: Int, mode: Int) throws {
            let key = domain + "|" + path
            if inserted.contains(key) { return }
            inserted.insert(key)
            let fileID = hex(sha1(Data((domain + "-" + path).utf8)))
            let meta: [String: Any] = [
                "Birth": now,
                "Flags": flags,
                "GroupID": 501,
                "InodeNumber": 0,
                "LastModified": now,
                "LastStatusChange": now,
                "Mode": mode,
                "ProtectionClass": 3,
                "RelativePath": path,
                "Size": size,
                "UserID": 501,
            ]
            let blob = px(meta)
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
            let parts = f.path.split(separator: "/").map(String.init)
            if parts.count > 1 {
                for i in 1..<parts.count {
                    try insert(domain: mapped, path: parts[0..<i].joined(separator: "/"),
                               flags: 2, size: 0, mode: 0o40755)
                }
            }
            try insert(domain: mapped, path: f.path, flags: 1,
                       size: f.data.count, mode: 0o100644)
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
