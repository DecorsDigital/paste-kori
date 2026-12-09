import Foundation
import SQLite3
import CryptoKit
import UniformTypeIdentifiers

struct LegacyClip: Decodable {
    let text: String
    let pinned: Bool
}

struct LibraryItem {
    let id: String
    let kind: String
    let title: String
    let bytes: Int64
    let pinned: Bool
    let added: Date
    let asset: String
}

final class Library {
    private static let ocrRevision = 1
    private let database: OpaquePointer
    private let originals: URL
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let files = FileManager.default

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        originals = root.appendingPathComponent("Originals", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let result = sqlite3_open(root.appendingPathComponent("Library.sqlite3").path, &handle)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileReadUnknown)
        }
        database = handle
        sqlite3_busy_timeout(database, 5000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA foreign_keys=ON")
        try execute("""
            CREATE TABLE IF NOT EXISTS items (
                id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL,
                body TEXT NOT NULL, bytes INTEGER NOT NULL,
                pinned INTEGER NOT NULL DEFAULT 0, added REAL NOT NULL
            )
            """)
        if try scalar("SELECT count(*) FROM pragma_table_info('items') WHERE name='asset'") == 0 {
            try execute("BEGIN IMMEDIATE")
            do {
                if try scalar("SELECT count(*) FROM pragma_table_info('items') WHERE name='asset'") == 0 {
                    try execute("ALTER TABLE items ADD COLUMN asset TEXT NOT NULL DEFAULT ''")
                    try execute("UPDATE items SET asset=id WHERE kind != 'text'")
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
        try execute("CREATE INDEX IF NOT EXISTS library_asset ON items(asset) WHERE asset != ''")
        try execute("CREATE INDEX IF NOT EXISTS library_recency ON items(added DESC, id)")
        try execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY)")
        try execute("""
            CREATE TABLE IF NOT EXISTS clip_tags (
                clip_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                key TEXT NOT NULL, label TEXT NOT NULL, PRIMARY KEY (clip_id, key)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS image_text (
                asset TEXT PRIMARY KEY, text TEXT NOT NULL, revision INTEGER NOT NULL DEFAULT 0
            )
            """)
        if try scalar("SELECT count(*) FROM pragma_table_info('image_text') WHERE name='revision'") == 0 {
            try execute("BEGIN IMMEDIATE")
            do {
                if try scalar("SELECT count(*) FROM pragma_table_info('image_text') WHERE name='revision'") == 0 {
                    try execute("ALTER TABLE image_text ADD COLUMN revision INTEGER NOT NULL DEFAULT 0")
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
        try execute("CREATE INDEX IF NOT EXISTS clip_tags_by_key ON clip_tags(key, clip_id)")
        try execute("CREATE INDEX IF NOT EXISTS image_items_by_asset ON items(asset) WHERE kind = 'image'")
        let legacy = root.appendingPathComponent("history.json")
        if files.fileExists(atPath: legacy.path),
           try scalar("SELECT count(*) FROM settings WHERE key='legacyImported'") == 0 {
            let clips = try JSONDecoder().decode([LegacyClip].self, from: Data(contentsOf: legacy))
            try execute("BEGIN IMMEDIATE")
            do {
                for clip in clips.reversed() { try addText(clip.text, pinned: clip.pinned, added: Date(timeIntervalSince1970: 0)) }
                try execute("INSERT INTO settings VALUES ('legacyImported')")
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    deinit { sqlite3_close(database) }

    private var error: NSError {
        NSError(domain: "PasteKori.Library", code: Int(sqlite3_errcode(database)),
            userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
    }

    private func statement<T>(_ sql: String, _ args: [String], _ work: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK,
              let prepared else { throw error }
        defer { sqlite3_finalize(prepared) }
        for (index, value) in args.enumerated() {
            let result = value.withCString {
                sqlite3_bind_text(prepared, Int32(index + 1), $0, Int32(value.utf8.count), transient)
            }
            guard result == SQLITE_OK else { throw error }
        }
        return try work(prepared)
    }

    private func column(_ row: OpaquePointer, _ index: Int32) -> String {
        guard let data = sqlite3_column_text(row, index) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: data, count: Int(sqlite3_column_bytes(row, index))), as: UTF8.self)
    }

    private func execute(_ sql: String, _ args: [String] = []) throws {
        try statement(sql, args) { row in
            var result = sqlite3_step(row)
            while result == SQLITE_ROW { result = sqlite3_step(row) }
            guard result == SQLITE_DONE else { throw error }
        }
    }

    private func scalar(_ sql: String, _ args: [String] = []) throws -> Int64 {
        try statement(sql, args) { row in
            guard sqlite3_step(row) == SQLITE_ROW else { throw error }
            return sqlite3_column_int64(row, 0)
        }
    }

    var totals: (Int64, Int64) {
        get throws {
            try statement("""
                SELECT (SELECT count(*) FROM items),
                    coalesce((SELECT sum(bytes) FROM
                        (SELECT max(bytes) AS bytes FROM items GROUP BY CASE WHEN asset = '' THEN id ELSE asset END)), 0)
                """, []) { row in
                guard sqlite3_step(row) == SQLITE_ROW else { throw error }
                return (sqlite3_column_int64(row, 0), sqlite3_column_int64(row, 1))
            }
        }
    }

    static func keywords(in query: String) -> [String] { ClipSearch(query).words }

    func page(query: String, offset: Int, limit: Int, now: Date = .now) throws -> [LibraryItem] {
        let search = ClipSearch(query, now: now)
        var arguments: [String] = []
        var conditions: [String] = []
        for word in search.words {
            arguments.append(word)
            let term = "?\(arguments.count)"
            arguments.append(ClipSearch.tagKey(word))
            conditions.append("""
                (instr(lower(title), lower(\(term))) > 0 OR instr(lower(body), lower(\(term))) > 0
                OR EXISTS (SELECT 1 FROM clip_tags WHERE clip_id=items.id AND instr(key, ?) > 0)
                OR EXISTS (SELECT 1 FROM image_text WHERE asset=items.asset AND revision=\(Self.ocrRevision) AND instr(lower(text), lower(\(term))) > 0))
                """)
        }
        for tag in search.tags {
            conditions.append("EXISTS (SELECT 1 FROM clip_tags WHERE clip_id=items.id AND key=?)")
            arguments.append(tag)
        }
        if search.favorites { conditions.append("pinned = 1") }
        let overnight = search.endMinute.map { $0 < (search.startMinute ?? 0) } ?? false
        if let day = search.day {
            let start = String(day.start.timeIntervalSince1970)
            let end = String(day.end.timeIntervalSince1970)
            if overnight, let first = search.startMinute, let last = search.endMinute,
               let nextEnd = Calendar.current.date(byAdding: .day, value: 1, to: day.end) {
                conditions.append("""
                    ((added >= CAST(? AS REAL) AND added < CAST(? AS REAL) AND \(Self.localMinute) >= ?)
                    OR (added >= CAST(? AS REAL) AND added < CAST(? AS REAL) AND \(Self.localMinute) < ?))
                    """)
                arguments += [start, end, Self.clock(first), end, String(nextEnd.timeIntervalSince1970), Self.clock(last)]
            } else {
                conditions.append("added >= CAST(? AS REAL) AND added < CAST(? AS REAL)")
                arguments += [start, end]
            }
        }
        if let first = search.startMinute, !(search.day != nil && overnight) {
            conditions.append("added > 0")
            if let last = search.endMinute {
                let join = overnight ? "OR" : "AND"
                conditions.append("(\(Self.localMinute) >= ? \(join) \(Self.localMinute) < ?)")
                arguments += [Self.clock(first), Self.clock(last)]
            } else if search.wholeHour {
                conditions.append("substr(\(Self.localMinute), 1, 2) = ?")
                arguments.append(String(format: "%02d", first / 60))
            } else {
                conditions.append("\(Self.localMinute) = ?")
                arguments.append(Self.clock(first))
            }
        }
        let predicate = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        let sql = """
            SELECT id, kind, title, bytes, pinned, added, asset FROM items
            \(predicate)
            ORDER BY added DESC, id LIMIT ? OFFSET ?
            """
        return try statement(sql, arguments + [String(limit), String(offset)]) { row in
            var items: [LibraryItem] = []
            var result = sqlite3_step(row)
            while result == SQLITE_ROW {
                items.append(LibraryItem(id: column(row, 0), kind: column(row, 1), title: column(row, 2),
                    bytes: sqlite3_column_int64(row, 3), pinned: sqlite3_column_int(row, 4) != 0,
                    added: Date(timeIntervalSince1970: sqlite3_column_double(row, 5)), asset: column(row, 6)))
                result = sqlite3_step(row)
            }
            guard result == SQLITE_DONE else { throw error }
            return items
        }
    }

    private static let localMinute = "strftime('%H:%M', CAST(added AS INTEGER), 'unixepoch', 'localtime')"

    private static func clock(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    func tags(for item: LibraryItem) throws -> [String] {
        try statement("SELECT label FROM clip_tags WHERE clip_id=? ORDER BY key", [item.id]) { row in
            var tags: [String] = []
            var result = sqlite3_step(row)
            while result == SQLITE_ROW {
                tags.append(column(row, 0))
                result = sqlite3_step(row)
            }
            guard result == SQLITE_DONE else { throw error }
            return tags
        }
    }

    func setTags(_ labels: [String], for item: LibraryItem) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM clip_tags WHERE clip_id=?", [item.id])
            for label in labels {
                let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = ClipSearch.tagKey(title)
                if !key.isEmpty {
                    try execute("INSERT OR IGNORE INTO clip_tags VALUES (?, ?, ?)", [item.id, key, title])
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func imagesNeedingText(limit: Int) throws -> [(asset: String, url: URL)] {
        try statement("""
            SELECT asset, min(title) FROM items
            WHERE kind='image' AND asset != '' AND NOT EXISTS (SELECT 1 FROM image_text WHERE asset=items.asset AND revision=\(Self.ocrRevision))
            GROUP BY asset ORDER BY max(added) DESC LIMIT ?
            """, [String(limit)]) { row in
            var images: [(String, URL)] = []
            var result = sqlite3_step(row)
            while result == SQLITE_ROW {
                let asset = column(row, 0)
                images.append((asset, location(id: asset, title: column(row, 1))))
                result = sqlite3_step(row)
            }
            guard result == SQLITE_DONE else { throw error }
            return images
        }
    }

    func saveRecognizedText(_ text: String, asset: String) throws {
        try execute("""
            INSERT INTO image_text(asset, text, revision)
            SELECT ?, ?, \(Self.ocrRevision) WHERE EXISTS (SELECT 1 FROM items WHERE asset=? AND kind='image')
            ON CONFLICT(asset) DO UPDATE SET text=excluded.text, revision=excluded.revision
                WHERE image_text.revision < excluded.revision
            """, [asset, text, asset])
    }

    func updateRecognizedText(_ text: String, asset: String) throws {
        try execute("""
            INSERT INTO image_text(asset, text, revision)
            SELECT ?, ?, \(Self.ocrRevision) WHERE EXISTS (SELECT 1 FROM items WHERE asset=? AND kind='image')
            ON CONFLICT(asset) DO UPDATE SET text=excluded.text, revision=excluded.revision
            """, [asset, text, asset])
    }

    func recognizedText(for item: LibraryItem) throws -> String? {
        try statement("SELECT text FROM image_text WHERE asset=? AND revision=\(Self.ocrRevision)", [item.asset]) { row in
            switch sqlite3_step(row) {
            case SQLITE_ROW: return column(row, 0)
            case SQLITE_DONE: return nil
            default: throw error
            }
        }
    }

    func addText(_ text: String, pinned: Bool = false, added: Date = .now) throws {
        let title = String(text.prefix(300)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        try insert(id: "text-" + UUID().uuidString, kind: "text",
            title: title.isEmpty ? "(Whitespace)" : title, body: text, bytes: text.utf8.count, pinned: pinned, added: added)
    }

    func addImage(_ data: Data, extension suffix: String, added: Date = .now) throws {
        let id = "image-" + digest(SHA256.hash(data: data)) + "." + suffix
        let title = "Clipboard image." + suffix
        let destination = location(id: id, title: title)
        try store(id: UUID().uuidString, asset: id, kind: "image", title: title, bytes: data.count, added: added, at: destination) {
            try data.write(to: destination, options: .atomic)
        }
    }

    @discardableResult
    func importFile(_ source: URL, copiedAt: Date? = nil) throws -> URL? {
        let info = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        let staging = originals.appendingPathComponent(".import-" + UUID().uuidString)
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: source, to: staging)
        let file = try FileHandle(forReadingFrom: staging)
        defer { try? file.close() }
        var hash = SHA256()
        var bytes = 0
        while let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty {
            hash.update(data: block)
            bytes += block.count
        }
        let suffix = source.pathExtension.lowercased()
        let kind = UTType(filenameExtension: suffix)?.conforms(to: .image) == true ? "image" : "file"
        let label = digest(SHA256.hash(data: Data(source.lastPathComponent.utf8))).prefix(16)
        let id = kind + "-" + digest(hash.finalize()) + "-" + label
        let destination = location(id: id, title: source.lastPathComponent)
        try store(id: copiedAt == nil ? id : UUID().uuidString, asset: id, kind: kind,
            title: source.lastPathComponent, bytes: bytes, added: copiedAt ?? .now, at: destination) {
            try files.moveItem(at: staging, to: destination)
        }
        return destination
    }

    private func digest(_ hash: SHA256.Digest) -> String {
        hash.map { String(format: "%02x", $0) }.joined()
    }

    private func store(id: String, asset: String, kind: String, title: String, bytes: Int, added: Date, at url: URL,
                       write: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        var created = false
        do {
            if !files.fileExists(atPath: url.path) {
                try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try write()
                created = true
            }
            try insert(id: id, kind: kind, title: title, body: "", bytes: bytes, pinned: false, added: added, asset: asset)
            try execute("COMMIT")
        } catch {
            if created { try? files.removeItem(at: url.deletingLastPathComponent()) }
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func insert(id: String, kind: String, title: String, body: String, bytes: Int,
                        pinned: Bool, added: Date, asset: String = "") throws {
        try execute("""
            INSERT INTO items (id, kind, title, body, bytes, pinned, added, asset) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET added=excluded.added, pinned=max(items.pinned, excluded.pinned)
            """, [id, kind, title, body, String(bytes), pinned ? "1" : "0", String(added.timeIntervalSince1970), asset])
    }

    func body(_ item: LibraryItem) throws -> String {
        try statement("SELECT body FROM items WHERE id=?", [item.id]) { row in
            guard sqlite3_step(row) == SQLITE_ROW else { throw error }
            return column(row, 0)
        }
    }

    private func location(id: String, title: String) -> URL {
        originals.appendingPathComponent(id, isDirectory: true).appendingPathComponent(title, isDirectory: false)
    }

    func location(_ item: LibraryItem) -> URL { location(id: item.asset, title: item.title) }

    func togglePin(_ item: LibraryItem) throws {
        try execute("UPDATE items SET pinned=1-pinned WHERE id=?", [item.id])
    }

    func delete(_ item: LibraryItem) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM items WHERE id=?", [item.id])
            if !item.asset.isEmpty, try scalar("SELECT count(*) FROM items WHERE asset=?", [item.asset]) == 0 {
                try execute("DELETE FROM image_text WHERE asset=?", [item.asset])
                let location = location(item).deletingLastPathComponent()
                if files.fileExists(atPath: location.path) {
                    try files.trashItem(at: location, resultingItemURL: nil)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
