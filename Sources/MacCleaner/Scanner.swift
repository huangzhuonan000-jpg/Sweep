import AppKit
import Darwin
import DiskWalk

private final class FileVisitor {
    let visit: (URL, Bool) -> Bool
    init(_ visit: @escaping (URL, Bool) -> Bool) { self.visit = visit }
}

final class Scanner {
    let places: Places, policy: SafetyGuard
    let now: Date
    var limited: Set<String> = []
    init(_ places: Places = .local, now: Date = Date()) {
        self.places = places; self.policy = SafetyGuard(places: places); self.now = now
    }
    func children(_ root: URL, _ label: String) -> [URL] {
        guard FS.physical(root.parent), FS.info(root) != nil else { return [] }
        guard policy.sameDisk(root) else { return [] }
        do { return try FS.children(root) }
        catch { limited.insert(label); return [] }
    }
    static func time(_ t: timespec) -> Date { Date(timeIntervalSince1970: Double(t.tv_sec)) }
    static let developer = [".npm/_cacache", ".cache/pip", ".cache/uv", ".cache/huggingface/hub", ".cache/huggingface/xet", ".cache/huggingface/assets"]
    static let adobe = ["Media Cache", "Media Cache Files"]
    func healthKind(_ url: URL) -> Kind? {
        let name = url.leaf.lowercased(), library = places.library
        if policy.webCache(url) { return FS.directory(url) ? .browser : nil }
        guard !policy.blocked(url), !SafetyGuard.projectName(name) else { return nil }
        if url.parent.key == library.child("Caches").key {
            guard !name.hasPrefix("."), !SafetyGuard.browserIdentity(name), !Catalog.package(url) else { return nil }
            if ["updater","sparkle","squirrel"].contains(where: name.contains) { return .update }
            if ["adobe","topaz","davinci","blackmagic"].contains(where: name.contains) { return .design }
            return .cache
        }
        if Self.adobe.contains(where: { url.key == library.child("Application Support/Adobe/Common").child($0).key }) { return .design }
        if Self.developer.contains(where: { url.key == places.home.child($0).key }) { return .developer }
        guard let s = FS.info(url), s.st_mode & S_IFMT == S_IFREG else { return nil }
        if url.within(library.child("Logs")),
           (name.hasSuffix(".log") || name.hasSuffix(".ips") || name.range(of: #"\.log\.(?:[0-9]+(?:[.-][0-9]+)*(?:\.(?:gz|bz2|xz))?|gz|bz2|xz)$"#, options: .regularExpression) != nil),
           now.timeIntervalSince(Self.time(s.st_mtimespec)) > 7 * 86400, policy.plainBranch(url, within: library.child("Logs")) { return .logs }
        if url.within(places.downloads), ["dmg","pkg","iso"].contains(url.pathExtension.lowercased()),
           now.timeIntervalSince(Self.time(s.st_atimespec)) > 14 * 86400, policy.plainBranch(url, within: places.downloads) { return .installer }
        return nil
    }
    func browserBusy(_ url: URL) -> Bool {
        guard !places.simulated else { return false }
        let edge = policy.browserRoot(url)?.leaf == "Microsoft Edge"
        return NSWorkspace.shared.runningApplications.contains {
            let name = (($0.bundleIdentifier ?? "") + " " + ($0.localizedName ?? "")).lowercased()
            if edge { return name.contains("edge") }
            return name.contains("chrome") || name.contains("chromium")
        }
    }
    func candidate(_ url: URL, _ origin: Origin, lock: String? = nil) -> Entry? {
        var entry = checkedEntry(url, origin)
        guard entry.lock == nil else { return nil }
        entry.lock = lock
        return entry
    }

    private func residueLock(_ url: URL, owner: URL, shelf: Shelf, catalog: Catalog?) -> String? {
        if policy.blocked(owner) { return ItemRestriction.core }
        let unknown = "共享资料或归属不明"
        guard url.parent.key == places.library.child(shelf.rawValue).key, acceptableShelfItem(url, shelf) else { return unknown }
        let inventory: Catalog
        if let catalog {
            inventory = catalog
        } else {
            let installed = Catalog(places, usage: false, including: owner)
            inventory = shelf == .groups ? installed.checkingGroups(for: owner) : installed
        }
        let owners = inventory.owners(url, shelf)
        guard owners.count == 1, let app = owners.first, app.url.key == owner.key else { return unknown }
        // Display names and group entitlements can be shared by different bundle IDs.
        if !inventory.complete, shelf == .groups || Catalog.itemID(url, shelf) != app.bundleID.lowercased() { return unknown }
        return app.lock ?? policy.applicationLock(owner, expectedID: app.bundleID)
    }

    func checkedEntry(_ url: URL, _ origin: Origin, catalog: Catalog? = nil, access: DiskAccess = .unknown) -> Entry {
        var row = Entry(url: url, bytes: 0, seal: 0, origin: origin)
        if policy.blocked(url, web: origin == .health(.browser)) {
            row.lock = ItemRestriction.core
            return row
        }
        guard policy.sameDisk(url), let stat = FS.info(url), [S_IFDIR, S_IFREG].contains(stat.st_mode & S_IFMT) else {
            row.lock = DiskAccess.reason(errno, origin: origin)
            return row
        }
        do {
            guard try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == false else {
                row.lock = "替身或链接"; return row
            }
        } catch {
            row.lock = DiskAccess.reason(error, origin: origin, access: access)
            return row
        }
        if origin == .application || (url.pathExtension.lowercased() == "app" && stat.st_mode & S_IFMT == S_IFDIR) {
            if let lock = policy.applicationLock(url) { row.lock = lock; return row }
        }
        let inspectChildren: Bool
        switch origin {
        case .application:
            inspectChildren = false
        case let .residue(owner, shelf):
            // Only an exact, exclusive owner can account for the contents of a Library item.
            if let lock = residueLock(url, owner: owner, shelf: shelf, catalog: catalog) {
                row.lock = lock; return row
            }
            inspectChildren = false
        case .health, .orphan, .radar:
            inspectChildren = true
        }
        let m = FS.measure(url, inspectingChildNames: inspectChildren)
        guard m.allowed, m.complete else {
            if !m.complete { limited.insert("部分文件夹") }
            row.lock = m.protectedItem ? ItemRestriction.core : DiskAccess.reason(m.readError, origin: origin)
            return row
        }
        if DiskAccess.sandboxShelf(origin), stat.st_mode & S_IFMT == S_IFDIR {
            let code = DiskAccess.containerReadError(url)
            if code != 0 {
                limited.insert("部分文件夹")
                row.lock = DiskAccess.reason(code, origin: origin); return row
            }
        }
        let bytes: Int64
        if case .radar = origin { bytes = stat.st_size } else { bytes = Int64(clamping: m.bytes) }
        return Entry(url: url, bytes: bytes, seal: m.signature, origin: origin)
    }
    // Filter by age, extension or size in the physical metadata walk. Only
    // matching files enter Swift; guard directories before visiting their children.
    private func walk(_ root: URL, label: String, mode: Int32, limit: Int64, files: @escaping (URL) -> Void) {
        guard policy.sameDisk(root), !policy.blocked(root) else { return }
        let visitor = FileVisitor { [self] url, directory in
            if directory {
                guard !policy.stopDescending(url), !Catalog.package(url) else { return false }
                if mode == 0 && (url.within(places.library) || places.appRoots.contains(where: { url.within($0) })) { return false }
            } else { files(url) }
            return true
        }
        let complete = withExtendedLifetime(visitor) {
            mc_walk(root.path, mode, limit, { _, path, isDirectory, context in
                guard let path, let context else { return false }
                return autoreleasepool {
                    let visitor = Unmanaged<FileVisitor>.fromOpaque(context).takeUnretainedValue()
                    return visitor.visit(URL(fileURLWithPath: String(cString: path), isDirectory: isDirectory), isDirectory)
                }
            }, Unmanaged.passUnretained(visitor).toOpaque())
        }
        if !complete { limited.insert(label) }
    }
    func health(_ catalog: Catalog, area: HealthArea) -> [Entry] {
        var result: [Entry] = []
        func append(_ url: URL) {
            guard policy.sameDisk(url), let kind = healthKind(url) else { return }
            if kind != .browser && catalog.protectedOwner(of: url) { return }
            if let e = candidate(url, .health(kind), lock: kind == .browser && browserBusy(url) ? "浏览器使用中" : nil), e.bytes > 0 { result.append(e) }
        }
        switch area {
        case .caches:
            for url in children(places.library.child("Caches"), "软件缓存") where policy.browserRoot(url) == nil { append(url) }
        case .tools:
            for p in Self.developer { append(places.home.child(p)) }
            for p in Self.adobe { append(places.library.child("Application Support/Adobe/Common").child(p)) }
        case .browsers:
            func visitWebCaches(_ dir: URL, depth: Int) {
                for url in children(dir, "网页缓存") where FS.directory(url) && policy.sameDisk(url) {
                    if policy.webCache(url) { append(url); continue }
                    if depth < 5 && !SafetyGuard.privateName(url.leaf) { visitWebCaches(url, depth: depth + 1) }
                }
            }
            for name in SafetyGuard.browserRoots {
                let root = places.library.child("Caches").child(name)
                if policy.sameDisk(root) { visitWebCaches(root, depth: 0) }
            }
        case .logs:
            walk(places.library.child("Logs"), label: "日志", mode: 2, limit: Int64(now.timeIntervalSince1970) - 7 * 86400, files: append)
        case .downloads:
            walk(places.downloads, label: "下载目录", mode: 1, limit: Int64(now.timeIntervalSince1970) - 14 * 86400, files: append)
        }
        return result.sorted { $0.bytes > $1.bytes }
    }
    func acceptableShelfItem(_ url: URL, _ shelf: Shelf) -> Bool {
        guard url.parent.key == places.library.child(shelf.rawValue).key else { return false }
        switch shelf {
        case .agents: return policy.validAgent(url).lock == nil
        case .preferences: return url.pathExtension.lowercased() == "plist" && FS.regular(url)
        case .saved: return url.pathExtension.lowercased() == "savedstate" && FS.directory(url)
        default: return FS.directory(url) || FS.regular(url)
        }
    }
    func orphans(_ catalog: Catalog, shelf: Shelf) -> [Entry] {
        guard shelf.orphanScope else { return [] }
        return children(places.library.child(shelf.rawValue), shelf.label).compactMap { url in
            guard !policy.blocked(url), policy.sameDisk(url), catalog.orphan(url, shelf),
                  acceptableShelfItem(url, shelf) else { return nil }
            return candidate(url, .orphan(shelf))
        }
    }

    // Resolve exact names before measuring any tree. No sibling app is sized.
    func related(_ app: AppInfo, catalog: Catalog, shelf: Shelf) -> [Entry] {
        guard app.lock == nil else { return [] }
        let root = places.library.child(shelf.rawValue)
        let names: Set<String>
        if shelf == .groups {
            names = app.groups
        } else {
            let suffix = shelf == .preferences ? ".plist" : shelf == .saved ? ".savedState" : ""
            var bases = [app.bundleID]
            if [.support, .caches, .logs].contains(shelf) {
                bases += app.ownershipNames
            }
            names = Set(bases.filter { !$0.isEmpty }.map { $0 + suffix })
        }
        let urls = shelf == .agents ? children(root, shelf.label) :
            names.filter { !$0.contains("/") && !$0.hasPrefix(".") }.map { root.child($0) }
        var seen: Set<String> = []
        return urls.compactMap { url in
            guard seen.insert(url.key).inserted, catalog.owners(url, shelf).map(\.url.key) == [app.url.key],
                  FS.physical(root) else { return nil }
            let origin = Origin.residue(app.url, shelf)
            if DiskAccess.sandboxShelf(origin), FS.info(url) == nil, [EPERM, EACCES].contains(errno) {
                return Entry(url: url, bytes: 0, seal: 0, origin: origin, lock: "正在核验")
            }
            guard policy.sameDisk(url), acceptableShelfItem(url, shelf) else { return nil }
            return Entry(url: url, bytes: 0, seal: 0, origin: .residue(app.url, shelf), lock: "正在核验")
        }
    }
    func trashSize() -> Int64? {
        guard policy.sameDisk(places.trash) else { return nil }
        let t = FS.measure(places.trash, inspectingChildNames: false)
        if t.complete && t.allowed { return Int64(clamping: t.bytes) }
        limited.insert("废纸篓")
        return nil
    }
    static func capacity(_ places: Places, _ summary: inout DiskSummary) {
        if let v = try? places.home.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            summary.totalBytes = Int64(v.volumeTotalCapacity ?? 0)
            summary.availableBytes = min(summary.totalBytes, max(0, v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0)))
        }
        summary.updatedAt = Date()
    }
    func radarEntry(_ url: URL, minimum: Int64) -> Entry? {
        guard let st = FS.info(url), st.st_mode & S_IFMT == S_IFREG, st.st_size >= minimum,
              policy.mayReadRadar(url), let item = candidate(url, .radar(.classify(url))) else { return nil }
        return Entry(url: url, bytes: st.st_size, seal: item.seal, origin: item.origin, accessed: Self.time(st.st_atimespec))
    }
    func radarBranch(_ root: URL, minimum: Int64) -> [Entry] {
        guard !policy.blocked(root), policy.mayReadRadar(root), !Catalog.package(root) else { return [] }
        if !FS.directory(root) { return radarEntry(root, minimum: minimum).map { [$0] } ?? [] }
        var result: [Entry] = []
        walk(root, label: "大文件目录", mode: 0, limit: minimum) { url in
            if let item = self.radarEntry(url, minimum: minimum) { result.append(item) }
        }
        return result
    }
}
