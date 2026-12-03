import Foundation
import Darwin

struct Storage: Sendable {
    let places: Places
    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return e
    }
    private var decoder: JSONDecoder {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }
    func prepare(_ dir: URL) throws {
        guard dir.key == places.storage.key || dir.key == places.disabled.key,
              SafetyGuard(places: places).sameDisk(places.storage.parent) else { throw Issue("Sweep的资料夹不可用。") }
        for component in dir.key == places.storage.key ? [places.storage] : [places.storage, places.disabled] {
            if FS.info(component) == nil {
                do { try FileManager.default.createDirectory(at: component, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                catch { if !FS.directory(component) { throw error } }
            }
            guard FS.directory(component), SafetyGuard(places: places).sameDisk(component), FS.info(component)?.st_uid == getuid() else {
                throw Issue("资料夹归属异常，请在访达里检查。")
            }
        }
    }
    private func write<T: Encodable>(_ value: T, name: String, mode: mode_t) throws {
        try prepare(places.storage)
        let url = places.storage.child(name)
        if FS.info(url) != nil && (!FS.regular(url) || !FS.physical(url)) { throw Issue("本地记录路径异常。") }
        // Create the private inode with its final permissions, then publish it atomically.
        let tmp = places.storage.child(".write-" + UUID().uuidString)
        let data = try encoder.encode(value)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Issue("无法创建本地记录。") }
        var published = false
        defer {
            close(fd)
            // This removes only our newly created, unpublished writer scratch inode.
            if !published { _ = unlink(tmp.path) }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard fchmod(fd, mode) == 0, rename(tmp.path, url.path) == 0 else { throw Issue("本地记录未能保存。") }
        published = true
    }
    func summary(_ data: DiskSummary) throws { try write(data, name: "disk-summary.json", mode: 0o400) }
    func snapshot(_ snapshot: ScanSnapshot) throws {
        try write(snapshot, name: "scan-cache.json", mode: 0o600)
    }
    func snapshot() throws -> ScanSnapshot? {
        let url = places.storage.child("scan-cache.json")
        guard FS.physical(places.storage.parent) else { return nil }
        guard FS.info(places.storage) != nil else { return nil }
        guard FS.physical(places.storage) else { throw Issue("扫描快照目录不可用。") }
        guard let info = FS.info(url) else { return nil }
        guard FS.physical(url), FS.regular(url), info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size <= 32_000_000 else { throw Issue("扫描快照不可用，可以重新扫描。") }
        return try decoder.decode(ScanSnapshot.self, from: Data(contentsOf: url)).validated(for: places)
    }
    func history() throws -> [HistoryRecord] {
        let url = places.storage.child("history.json")
        guard FS.info(url) != nil else { return [] }
        guard FS.physical(url), FS.regular(url) else { throw Issue("清理记录路径异常。") }
        let records = try decoder.decode([HistoryRecord].self, from: Data(contentsOf: url))
        guard records.contains(where: { $0.pending != nil }) else { return records }
        // A process may have stopped between the native Trash move and saving
        // its returned URL. Recover by volume and inode, even after a name collision.
        let trash = (try? FS.children(places.trash, hidden: true)) ?? []
        return records.compactMap { record in
            guard let pending = record.pending else { return record }
            var recovered = record
            if let dest = trash.first(where: pending.matches) {
                recovered.files.append(HistoryFile(source: pending.source, destination: dest.path, bytes: pending.bytes))
                recovered.pending = nil
            } else {
                let source = URL(fileURLWithPath: pending.source)
                if FS.physical(source), pending.matches(source) { recovered.pending = nil }
            }
            return recovered.pending == nil && recovered.files.isEmpty ? nil : recovered
        }
    }
    func save(_ records: [HistoryRecord]) throws { try write(records, name: "history.json", mode: 0o600) }
    // Multiple app instances must never interleave history writes or startup changes.
    func exclusive<T>(_ work: () throws -> T) throws -> T {
        let fd = try acquireLock()
        defer { close(fd) }
        return try work()
    }
    func exclusiveAsync<T>(_ work: () async throws -> T) async throws -> T {
        let fd = try acquireLock()
        defer { close(fd) }
        return try await work()
    }
    private func acquireLock() throws -> Int32 {
        try prepare(places.storage)
        let fd = open(places.storage.child(".operation-lock").path, O_CREAT | O_NOFOLLOW | O_RDWR | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Issue("无法锁定本次操作。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw Issue("另一项操作正在进行，请稍后再试。")
        }
        return fd
    }
}
