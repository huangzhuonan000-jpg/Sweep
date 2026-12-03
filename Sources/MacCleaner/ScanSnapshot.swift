import Foundation

struct ScanDates: Codable, Sendable {
    var health: Date?, apps: Date?, orphans: Date?
}
struct RadarSnapshot: Codable, Sendable {
    var rows: [Entry], limited: Set<String>
    let downloads: Bool, threshold: Int, at: Date
}
struct ScanSnapshot: Codable, Sendable {
    let version: Int, home: String
    var dates: ScanDates
    var summary: DiskSummary
    var health: [Entry], apps: [AppInfo], orphans: [Entry]
    var trashBytes: Int64?, limited: Set<String>, radar: RadarSnapshot?
    var orphanLimits: Set<String>
    init(places: Places, report: Report, dates: ScanDates, radar: RadarSnapshot?, orphanLimits: Set<String> = []) {
        version = 2
        home = places.home.path
        self.dates = dates
        summary = report.summary
        health = report.health
        apps = report.apps.map { app in
            var row = app
            row.sizeHint = app.body?.bytes ?? app.sizeHint
            row.body = nil
            row.files = []
            row.groups = []
            return row
        }
        orphans = report.orphans
        trashBytes = report.trashBytes
        limited = report.limited
        self.radar = radar
        self.orphanLimits = orphanLimits
    }

    func validated(for places: Places) throws -> Self {
        let policy = SafetyGuard(places: places)
        let invalid = Issue("上次扫描快照不可用，可以重新扫描。")
        guard version == 2, home == places.home.path, summary.totalBytes >= 0,
              (0...summary.totalBytes).contains(summary.availableBytes), (0...Int64(1 << 50)).contains(trashBytes ?? 0) else { throw invalid }
        func valid(_ rows: [Entry], where match: (Entry) -> Bool) -> Bool {
            rows.count < 100_000 && Set(rows.map(\.url.key)).count == rows.count && rows.allSatisfy {
                $0.url.isFileURL && !$0.url.pathComponents.contains("..") && $0.url.within(places.home)
                    && (0...Int64(1 << 44)).contains($0.bytes)
                    && !policy.blocked($0.url, web: $0.origin == .health(.browser)) && match($0)
            }
        }
        guard valid(health, where: { if case .health = $0.origin { return true }; return false }),
              valid(orphans, where: { if case let .orphan(shelf) = $0.origin { return shelf.orphanScope && $0.url.parent.key == places.library.child(shelf.rawValue).key }; return false }),
              Set(apps.map(\.url.key)).count == apps.count else { throw invalid }
        if let radar {
            guard [100, 200, 500, 1000].contains(radar.threshold),
                  valid(radar.rows, where: { $0.origin == .radar(.classify($0.url)) && (!radar.downloads || $0.url.within(places.downloads)) }) else { throw invalid }
        }
        var clean = self
        clean.apps = try apps.map { row in
            guard row.url.isFileURL, !row.url.pathComponents.contains(".."), row.url.pathExtension.lowercased() == "app", (0...Int64(1 << 50)).contains(row.sizeHint ?? 0),
                  places.appRoots.contains(where: { row.url.within($0) }) else { throw invalid }
            var a = row
            a.files = []; a.body = nil; a.groups = []
            // A v2 snapshot can contain a transient detail/permission lock. Only
            // identity locks are valid before the new live detail check.
            a.lock = policy.applicationLock(a.url, expectedID: a.bundleID)
            return a
        }
        return clean
    }
}
