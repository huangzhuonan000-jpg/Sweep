import Foundation

enum HealthArea: CaseIterable, Sendable { case caches, tools, browsers, logs, downloads }
struct ScanRows: Sendable {
    var rows: [Entry] = []
    var limited: Set<String> = []
}

enum ScanJobs {
    // Each worker owns its Scanner. Bound concurrent disk walks.
    private static func collect<Key: Sendable>(_ keys: [Key], _ read: @escaping @Sendable (Key) -> ScanRows) async -> ScanRows {
        await withTaskGroup(of: ScanRows.self) { group in
            var next = keys.makeIterator(), result = ScanRows()
            for _ in 0..<min(6, keys.count) {
                if let key = next.next() { group.addTask { read(key) } }
            }
            for await part in group {
                result.rows += part.rows
                result.limited.formUnion(part.limited)
                if !Task.isCancelled, let key = next.next() { group.addTask { read(key) } }
            }
            result.rows.sort { $0.bytes == $1.bytes ? $0.url.path < $1.url.path : $0.bytes > $1.bytes }
            return result
        }
    }

    static func health(_ places: Places) async -> Report {
        let catalog = Catalog(places)
        async let trash = Task.detached(priority: .utility) {
            let s = Scanner(places)
            return (s.trashSize(), s.limited)
        }.value
        let found = await collect(HealthArea.allCases) { area in
            let s = Scanner(places)
            return ScanRows(rows: s.health(catalog, area: area), limited: s.limited)
        }
        let (size, problems) = await trash
        var r = Report()
        r.health = found.rows
        r.limited = found.limited.union(problems)
        if !catalog.complete { r.limited.insert("部分应用") }
        r.trashBytes = size
        r.summary.appCount = catalog.apps.count
        r.summary.unusedOver30DaysCount = catalog.apps.filter { (daysSince($0.lastUsed) ?? 0) > 30 }.count
        r.updateTotals()
        Scanner.capacity(places, &r.summary)
        return r
    }
    static func orphans(_ places: Places) async -> ScanRows {
        let catalog = Catalog(places, usage: false)
        guard catalog.complete else { return ScanRows(limited: ["部分应用"]) }
        return await collect(Shelf.allCases.filter(\.orphanScope)) { shelf in
            let s = Scanner(places)
            return ScanRows(rows: s.orphans(catalog, shelf: shelf), limited: s.limited)
        }
    }
    static func radar(_ places: Places, downloads: Bool, minimum: Int64) async -> ScanRows {
        let s = Scanner(places)
        let branches = s.children(downloads ? places.downloads : places.home, "大文件目录")
        var result = await collect(branches) { url in
            let reader = Scanner(places)
            return ScanRows(rows: reader.radarBranch(url, minimum: minimum), limited: reader.limited)
        }
        result.limited.formUnion(s.limited)
        return result
    }
    static func discovery(_ app: AppInfo, catalog: Catalog) async -> AppInfo {
        guard app.lock == nil else { return app }
        let owners = catalog.checkingGroups(for: app.url, coOwners: false)
        guard var current = owners.apps.first(where: { $0.url.key == app.url.key }) else { return app }
        let target = current
        let matches = await collect(Shelf.allCases) { shelf in
            ScanRows(rows: Scanner(owners.places).related(target, catalog: owners, shelf: shelf))
        }
        current.files = matches.rows
        return current
    }
    static func checkedDetail(_ app: AppInfo, catalog: Catalog, access: DiskAccess = .unknown, verifiedBody: Entry? = nil) async -> AppInfo {
        let places = catalog.places
        guard app.lock == nil else { return app }
        async let body = Task.detached(priority: .userInitiated) { verifiedBody ?? Scanner(places).checkedEntry(app.url, .application) }.value
        let hasGroup = app.files.contains { $0.origin == .residue(app.url, .groups) }
        let owners = hasGroup ? catalog.checkingGroups(for: app.url) : catalog
        let files = await collect(app.files) { row in
            let checked = Scanner(places).checkedEntry(row.url, row.origin, catalog: owners, access: access)
            return ScanRows(rows: [checked])
        }
        let bundle = await body
        var result = app
        result.body = bundle.lock == nil ? bundle : nil
        result.lock = bundle.lock
        result.files = files.rows
        return result
    }
}

extension Report {
    mutating func updateTotals() {
        summary.protectedGroupCount = SafetyGuard.groups.count
        summary.recommendedReclaimableBytes = 0
        summary.reviewBytes = trashBytes ?? 0
        for e in health where e.lock == nil {
            guard case let .health(k) = e.origin else { continue }
            if k.review { summary.reviewBytes += e.bytes }
            else { summary.recommendedReclaimableBytes += e.bytes }
        }
    }
}
