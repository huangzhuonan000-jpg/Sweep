import XCTest
import Darwin
@testable import MacCleaner

final class Fixture: Sendable {
    let root: URL, p: Places
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/sweep-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        p = try Places.fixture(root)
        for url in [p.home, p.downloads, p.trash] + p.appRoots + Shelf.allCases.map({ p.library.child($0.rawValue) }) {
            try dir(url)
        }
    }
    func finish() throws {
        // Test-only teardown, exclusively the root created by this instance.
        guard root.parent.path == "/private/tmp", root.leaf.hasPrefix("sweep-test-"),
              FS.physical(root) else { throw Issue("测试现场边界异常。") }
        try FileManager.default.removeItem(at: root)
    }
    func dir(_ url: URL) throws {
        guard url.within(root) else { throw Issue("超出模拟目录。") }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func write(_ u: URL, _ data: Data = Data(repeating: 1, count: 4100)) throws {
        try dir(u.parent); try data.write(to: u)
    }
    func plist(_ u: URL, _ obj: [String: Any]) throws {
        try write(u, PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0))
    }
    @discardableResult func app(_ name: String = "Palette", _ id: String = "com.example.palette") throws -> URL {
        let u = p.appRoots[0].child(name + ".app")
        try plist(u.child("Contents/Info.plist"), ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": name, "CFBundleShortVersionString": "2.1", "CFBundlePackageType": "APPL"])
        return u
    }
    func full() async -> Report {
        let catalog = Catalog(p)
        var report = await ScanJobs.health(p)
        for app in catalog.apps {
            let found = await ScanJobs.discovery(app, catalog: catalog)
            report.apps.append(await ScanJobs.checkedDetail(found, catalog: catalog))
        }
        report.orphans = await ScanJobs.orphans(p).rows
        return report
    }
    func actions() throws -> Actions {
        try Actions(fixture: p) { input in
            let to = self.p.trash.child(UUID().uuidString + "-" + input.leaf)
            try FileManager.default.moveItem(at: input, to: to)
            return to
        }
    }
}
private func assertRefused(_ operation: @autoclosure () async throws -> Outcome, file: StaticString = #filePath, line: UInt = #line) async {
    do {
        let result = try await operation()
        XCTAssertEqual(result.count, 0, file: file, line: line)
        XCTAssertFalse(result.skipped.isEmpty, file: file, line: line)
    } catch { /* Invalid previews are rejected before creating a batch. */ }
}
final class CleanerTests: XCTestCase {
    func fixture(_ work: (Fixture) async throws -> Void) async throws {
        let f = try Fixture()
        addTeardownBlock { try f.finish() }
        try await work(f)
    }
    func testHardProtectionOnBothSides() async throws {
        try await fixture { f in
            let g = SafetyGuard(places: f.p)
            let system = ["System", "usr", "bin", "sbin", "Library/Apple", "Volumes/External", "Volumes/Network"]
            let personal = ["Documents/Work", "Desktop/Project", ".ssh", ".gnupg", ".secrets", "Work/project-secrets",
                            "Library/Keychains", "Library/Application Support/Google/Chrome", "Library/Caches/Google"]
            let protectedIDs = ["com.apple.mail", "group.apple.notes", SweepIdentity.bundleID,
                                SweepIdentity.bundleID + ".operations", SweepIdentity.bundleID + ".snapshots",
                                "Sweep.app", "SweepOperations"]
            var all = system.map { f.p.machine.child($0) } + personal.map { f.p.home.child($0) }
                + [f.p.storage] + protectedIDs.map { f.p.library.child("Caches").child($0) }
            for url in all { try f.write(url.child("sample")) }
            let browser = f.p.library.child("Caches/Google/Chrome/Default")
            for n in ["Cookies", "Login Data", "Local Storage", "Bookmarks"] {
                try f.write(browser.child(n)); all.append(browser.child(n))
            }
            let engine = try f.actions()
            for u in all {
                XCTAssertTrue(g.blocked(u), u.path)
                let forged = Entry(url: u, bytes: 1, seal: 0, origin: .health(.cache))
                await assertRefused(try await engine.perform(Actions.preview(.health, [forged])))
                XCTAssertNotNil(FS.info(u))
            }
            let health = await f.full().health
            XCTAssertTrue(health.isEmpty)
            XCTAssertTrue(try FS.children(f.p.trash).isEmpty)
        }
    }
    func testParentLinksLateChangeAndTamperedIntent() async throws {
        try await fixture { f in
            let root = f.p.library.child("Caches"), dir = root.child("ArtTool")
            try f.write(dir.child("cache"))
            let linked = root.child("redirect")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: f.p.home.child("Documents"))
            try f.write(f.p.home.child("Documents/private"))
            XCTAssertFalse(FS.physical(linked.child("private")))
            let scan = Scanner(f.p), c = try XCTUnwrap(scan.candidate(dir, .health(.cache)))
            let engine = try f.actions()
            await assertRefused(try await engine.perform(Actions.preview(.radar, [c])))
            XCTAssertThrowsError(try Actions.preview(.health, [c,c]))
            try f.write(dir.child("nested/Local Storage/login"))
            XCTAssertNil(Scanner(f.p).candidate(dir, .health(.cache)))
            await assertRefused(try await engine.perform(Actions.preview(.health, [c])))
            XCTAssertNotNil(FS.info(dir))
        }
    }
    func testBrowserLeavesRequireOptInAndCredentialsAreLocked() async throws {
        try await fixture { f in
            let root = f.p.library.child("Caches/Google/Chrome/Default")
            let leaf = root.child("Cache/Cache_Data")
            try f.write(leaf.child("data_0")); try f.write(root.child("Cookies")); try f.write(root.child("Local Storage/data"))
            let report = await f.full()
            XCTAssertEqual(report.health.map(\.url.key), [leaf.key])
            XCTAssertEqual(report.health.first?.origin, .health(.browser))
            XCTAssertEqual(report.summary.recommendedReclaimableBytes, 0)
            let item = try XCTUnwrap(report.health.first)
            let outcome = try await f.actions().perform(Actions.preview(.health, [item]))
            XCTAssertEqual(outcome.count, 1)
            XCTAssertNotNil(FS.info(root.child("Cookies"))); XCTAssertNotNil(FS.info(root.child("Local Storage/data")))
        }
    }
    func testAppOwnershipOrphansAndNineLocations() async throws {
        try await fixture { f in
            let app = try f.app()
            try f.app("Shared", "com.example.sibling")
            try f.app("Innocent", SweepIdentity.bundleID)
            for shelf in Shelf.allCases {
                let root = f.p.library.child(shelf.rawValue)
                switch shelf {
                case .agents: try f.plist(root.child("com.example.palette.plist"), ["Label":"com.example.palette", "Program":"Palette"])
                case .preferences: try f.plist(root.child("com.example.palette.plist"), ["example":1])
                case .saved: try f.write(root.child("com.example.palette.savedState/data"))
                default: try f.write(root.child("com.example.palette/data"))
                }
            }
            try f.write(f.p.library.child("Application Support/com.example"))
            try f.write(f.p.library.child("Caches/com.oldvendor.retired/data"))
            try f.write(f.p.library.child("Application Support/com.example.palettehelper/data"))
            try f.write(f.p.library.child("Caches/Innocent/data"))
            let scan = await f.full(), a = try XCTUnwrap(scan.apps.first { $0.url.key == app.key })
            XCTAssertEqual(a.files.count, 9) // Unsigned mock has no entitlement for the group container.
            XCTAssertEqual(scan.orphans.map(\.url.leaf), ["com.oldvendor.retired"])
            XCTAssertFalse(scan.health.contains { $0.url.leaf == "Innocent" })
            XCTAssertNotNil(scan.apps.first(where: { $0.name == "Innocent" })?.lock)
            let prefs = try XCTUnwrap(a.files.first { $0.origin == .residue(a.url,.preferences) })
            await assertRefused(try await f.actions().perform(Actions.preview(.cache(a.url), [prefs])))
            let caches = a.files.filter { if case let .residue(_, s) = $0.origin { s.cacheOnly } else { false } }
            let cacheMove = try await f.actions().perform(Actions.preview(.cache(a.url), caches))
            XCTAssertEqual(cacheMove.count, 2)
            XCTAssertNotNil(FS.info(a.url)); XCTAssertNotNil(FS.info(prefs.url))
            let uninstall = try await f.actions().perform(Actions.preview(.uninstall(a.url), [try XCTUnwrap(a.body), prefs]))
            XCTAssertEqual(uninstall.count, 2)
            XCTAssertNil(FS.info(a.url)); XCTAssertNil(FS.info(prefs.url))
            XCTAssertNotNil(FS.info(f.p.library.child("Application Support/com.example.palette")))
            XCTAssertEqual(try Storage(places: f.p).history().flatMap(\.files).count, 4)
        }
    }
    func testOrphanRecheckedAfterInstallAndMissingMetadata() async throws {
        try await fixture { f in
            try f.write(f.p.library.child("Caches/com.gone.editor/data"))
            let report = await f.full(), item = try XCTUnwrap(report.orphans.first)
            try f.app("Returned", "com.gone.editor")
            await assertRefused(try await f.actions().perform(Actions.preview(.orphans, [item])))
            XCTAssertNotNil(FS.info(item.url))
            XCTAssertNil(daysSince(nil))
            XCTAssertEqual(daysSince(Date(timeIntervalSince1970: 1), now: Date(timeIntervalSince1970: 35*86400+1)), 35)
        }
    }
    func testStartupBackupEnableRollbackAndProtection() async throws {
        try await fixture { f in
            let normal = f.p.agents.child("helper.plist")
            try f.plist(normal, ["Label":"com.fixture.helper","Program":"fixture"])
            try f.plist(f.p.agents.child("innocent.plist"), ["Label":"com.apple.fixture.daemon"])
            try f.plist(f.p.agents.child("also.plist"), ["Label":"app.fake", "ProgramArguments":["wrapper",SweepIdentity.bundleID + ".snapshots"]])
            let system = f.p.machine.child("Library/LaunchDaemons/third.plist")
            try f.plist(system, ["Label":"com.fixture.system"])
            var calls: [LaunchAction] = [], isLoaded = true, failLoad = false
            let service = try AgentService(fixture: f.p) { action,_,_ in
                calls.append(action)
                switch action {
                case .loaded: return isLoaded
                case .load: if failLoad { throw Issue("模拟失败") }; isLoaded = true
                case .unload: isLoaded = false
                }
                return true
            }
            let all = service.list(), row = try XCTUnwrap(all.first { $0.url.key == normal.key })
            for locked in all where locked.lock != nil {
                let forged = AgentItem(url: locked.url, label: locked.label, owner: "", lock: nil, disabled: false, system: false)
                XCTAssertThrowsError(try service.toggle(forged))
            }
            XCTAssertTrue(calls.isEmpty)
            let data = try Data(contentsOf: normal)
            try service.toggle(row)
            let backup = try XCTUnwrap(service.list().first(where: \.disabled))
            XCTAssertNil(FS.info(normal)); XCTAssertFalse(isLoaded)
            XCTAssertEqual(try Data(contentsOf: backup.url), data)
            failLoad = true
            XCTAssertThrowsError(try service.toggle(backup))
            XCTAssertNotNil(FS.info(backup.url)); XCTAssertNil(FS.info(normal))
            failLoad = false
            XCTAssertThrowsError(try service.toggle(backup)) // Rollback changed the old snapshot.
            try service.toggle(XCTUnwrap(service.list().first(where: \.disabled)))
            XCTAssertTrue(isLoaded); XCTAssertEqual(try Data(contentsOf: normal), data); XCTAssertNil(FS.info(backup.url))
        }
    }
    func testRadarThresholdPackagesLinksAndTypes() async throws {
        try await fixture { f in
            for rel in ["Downloads/clip.mov","Downloads/install.pkg","Downloads/image.iso","Downloads/other.txt","Documents/private.mov","Library/huge.mov","Desktop/Project/protected.mov",".hidden/huge.mov","Downloads/Wrapper.app/Contents/private.mov"] {
                let url = f.p.home.child(rel)
                try f.write(url)
                let h = try FileHandle(forWritingTo: url)
                try h.truncate(atOffset: 210_000_000); try h.close()
            }
            let rows = await ScanJobs.radar(f.p, downloads: false, minimum: 200_000_000).rows
            XCTAssertEqual(rows.count, 4)
            XCTAssertEqual(Set(rows.map(\.origin)), Set(RadarType.allCases.map(Origin.radar)))
            let large = await ScanJobs.radar(f.p, downloads: true, minimum: 500_000_000)
            XCTAssertTrue(large.rows.isEmpty)
            let radarMove = try await f.actions().perform(Actions.preview(.radar, [rows[0]]))
            XCTAssertEqual(radarMove.count, 1)
        }
    }
    func testSummaryIsPrivateAtomicReadOnlyAndHasOnlyWhitelistedFields() async throws {
        try await fixture { f in
            try f.app("Private Account", "com.fixture.secret")
            let storage = Storage(places: f.p), url = f.p.storage.child("disk-summary.json")
            let report = await f.full()
            try storage.summary(report.summary); try storage.summary(report.summary)
            let data = try Data(contentsOf: url), json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["totalBytes","availableBytes","recommendedReclaimableBytes","reviewBytes","protectedGroupCount","appCount","unusedOver30DaysCount","updatedAt"])
            XCTAssertEqual(json["appCount"] as? Int, 1)
            XCTAssertNotNil(ISO8601DateFormatter().date(from: try XCTUnwrap(json["updatedAt"] as? String)))
            XCTAssertEqual(try XCTUnwrap(FS.info(url)).st_mode & 0o777, 0o400)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Private Account"))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(f.root.path))
        }
    }
    func testPartialTrashFailureKeepsOriginalsAndRecordsMovedFiles() async throws {
        try await fixture { f in
            for n in ["One","Two","Three"] { try f.write(f.p.library.child("Caches").child(n).child("data")) }
            let entries = await f.full().health
            var attempts = 0
            let engine = try Actions(fixture: f.p) { u in
                attempts += 1
                if attempts == 1 { throw Issue("模拟失败") }
                let to = f.p.trash.child(u.leaf); try FileManager.default.moveItem(at: u, to: to); return to
            }
            let result = try await engine.perform(Actions.preview(.health, entries))
            XCTAssertNotNil(result.problem); XCTAssertEqual(result.count, 2)
            XCTAssertEqual(result.skipped.count, 1); XCTAssertEqual(attempts, 3)
            let records = try Storage(places: f.p).history()
            XCTAssertEqual(records.count, 1); XCTAssertEqual(records.first?.files.count, 2)
            let saved = try String(contentsOf: f.p.storage.child("history.json"), encoding: .utf8)
            XCTAssertTrue(saved.contains("Z\""))
            XCTAssertEqual(entries.filter { FS.info($0.url) != nil }.count, 1)
        }
    }
    func testAgesProtectedOwnersAndModelCredentials() async throws {
        try await fixture { f in
            let old = time(nil) - 20 * 86400
            let logs = f.p.library.child("Logs"), downloads = f.p.downloads
            try f.app("OrdinaryName", SweepIdentity.bundleID + ".snapshots")
            let eligible = [logs.child("Editor/old.log"), downloads.child("archive/old.dmg")]
            let forbidden = [logs.child("OrdinaryName/old.log"), downloads.child(".hidden/old.dmg"),
                             downloads.child("Mask.app/Contents/old.dmg")]
            for url in eligible + forbidden {
                try f.write(url)
                var times = [timeval(tv_sec: old, tv_usec: 0), timeval(tv_sec: old, tv_usec: 0)]
                XCTAssertEqual(utimes(url.path, &times), 0)
            }
            try f.write(downloads.child("new.pkg")); try f.write(logs.child("today.log"))
            let model = f.p.home.child(".cache/huggingface")
            try f.write(model.child("token")); try f.write(model.child("stored_tokens")); try f.write(model.child("hub/model/weights"))
            let report = await f.full()
            XCTAssertEqual(Set(report.health.map(\.url.key)), Set((eligible + [model.child("hub")]).map(\.key)))
            for u in forbidden + [model] {
                let kind: Kind = u == model ? .developer : u.pathExtension == "log" ? .logs : .installer
                let e = Entry(url: u, bytes: 1, seal: FS.measure(u, inspectingChildNames: false).signature, origin: .health(kind))
                await assertRefused(try await f.actions().perform(Actions.preview(.health, [e])))
            }
            XCTAssertNotNil(FS.info(model.child("token")))
        }
    }
    func testSharedSignedGroupsAndConflictingAgentOwnership() async throws {
        try await fixture { f in
            let first = try f.app(), second = try f.app("Canvas", "com.example.canvas")
            var catalog = Catalog(f.p)
            let group = f.p.library.child("Group Containers/team.palette.shared")
            for i in catalog.apps.indices { catalog.apps[i].groups = [group.leaf] }
            XCTAssertEqual(Set(catalog.owners(group, .groups).map(\.url.key)), Set([first.key,second.key]))
            let a = f.p.agents.child("com.example.palette.plist")
            try f.plist(a, ["Label":"com.example.canvas.worker", "Program": second.child("Contents/MacOS/Canvas").path])
            XCTAssertEqual(catalog.owners(a,.agents).map(\.url.key), [second.key])
        }
    }
    func testEmbeddedHelpersBelongToBundleButUnownedTreesStillCheckThem() async throws {
        try await fixture { f in
            let app = try f.app()
            try f.write(app.child("Contents/Resources/Presets/Example.prproj"))
            let initial = await f.full()
            let original = try XCTUnwrap(initial.apps.first)
            XCTAssertNil(original.lock)
            let embedded = app.child("Contents/Helpers/Utility.app/Contents/Info.plist")
            try f.plist(embedded, ["CFBundleIdentifier":SweepIdentity.bundleID])
            let changed = await f.full()
            XCTAssertNotNil(try XCTUnwrap(changed.apps.first).body)
            let stale = try XCTUnwrap(original.body)
            await assertRefused(try await f.actions().perform(Actions.preview(.uninstall(app), [stale])))
            XCTAssertTrue(FS.regular(embedded))
            let unowned = f.p.library.child("Caches/com.retired.product")
            try f.plist(unowned.child("Helpers/Utility.app/Contents/Info.plist"), ["CFBundleIdentifier":SweepIdentity.bundleID])
            for origin in [Origin.orphan(.caches), .health(.cache)] {
                XCTAssertEqual(Scanner(f.p).checkedEntry(unowned, origin).lock, ItemRestriction.core)
            }
        }
    }
    func testInterruptedJournalRecoversOnlyTheMatchingTrashItem() async throws {
        try await fixture { f in
            let src = f.p.library.child("Caches/example"), store = Storage(places: f.p)
            try f.write(src)
            let stat = try XCTUnwrap(FS.info(src))
            let pending = PendingFile(source: src.path, bytes: 4100, inode: stat.st_ino, device: stat.st_dev)
            var batch = HistoryRecord(title: "模拟中断"); batch.pending = pending
            try store.save([batch])
            XCTAssertTrue(try store.history().isEmpty)
            try f.write(f.p.trash.child(src.leaf))
            let actual = f.p.trash.child("example 2")
            try FileManager.default.moveItem(at: src, to: actual)
            let recovered = try XCTUnwrap(store.history().first)
            XCTAssertNil(recovered.pending); XCTAssertEqual(recovered.files.first?.destination, actual.path)
            XCTAssertEqual(recovered.bytes, 4100)
        }
    }
    func testConcurrentInstallStopsSecondOrphanMove() async throws {
        try await fixture { f in
            try f.write(f.p.library.child("Caches/com.retired.first/file"))
            try f.write(f.p.library.child("Caches/com.retired.second/file"))
            let rows = await f.full().orphans
            XCTAssertEqual(rows.count, 2)
            let actions = try Actions(fixture: f.p) { u in
                let dest = f.p.trash.child(u.leaf)
                try FileManager.default.moveItem(at: u, to: dest)
                try f.app("Just Installed", "com.retired.second")
                return dest
            }
            let outcome = try await actions.perform(Actions.preview(.orphans, rows))
            XCTAssertNotNil(outcome.problem); XCTAssertEqual(outcome.count, 1)
            XCTAssertEqual(try Storage(places: f.p).history().first?.files.count, 1)
        }
    }
}

extension CleanerTests {
    func testSelectAllRespectsGuardAndKeepsChoicesOutsideVisibleCategory() async throws {
        try await fixture { f in
            let policy = SafetyGuard(places: f.p)
            let safe = Entry(url: f.p.downloads.child("installer.dmg"), bytes: 123, seal: 1, origin: .health(.installer))
            var busy = Entry(url: f.p.downloads.child("busy.dmg"), bytes: 456, seal: 2, origin: .health(.installer))
            busy.lock = "正在使用"
            let forged = Entry(url: f.p.home.child("Documents/secret.dmg"), bytes: 1000, seal: 0, origin: .radar(.install))
            let outside = f.p.library.child("Caches/Other"), rows = [safe, busy, forged]
            let before: Set<URL> = [outside, busy.url, forged.url]
            let selected = SelectionScope(rows, selection: before, guard: policy).toggled(before)
            XCTAssertEqual(selected, [outside, safe.url])
            let scope = SelectionScope(rows, selection: selected, guard: policy)
            XCTAssertTrue(scope.allSelected); XCTAssertEqual(scope.bytes, 123)
            XCTAssertEqual(scope.rows.count, 3); XCTAssertEqual(scope.picked.count, 1)
            XCTAssertEqual(scope.toggled(selected), [outside])
            XCTAssertFalse(SelectionScope([busy, forged], selection: [], guard: policy).selectable)
        }
    }

    func testPermissionFallbackMovesOnlyVerifiedFileAndKeepsProcessing() async throws {
        try await fixture { f in
            let permissions = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            let cancelled = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
            let root = f.p.library.child("Caches")
            for name in ["A-denied", "B-cancel", "C-authorize", "D-normal"] { try f.write(root.child(name).child("data")) }
            let rows = await ScanJobs.health(f.p).health
            var primary: [String] = [], finder: [String] = []
            func move(_ url: URL) throws -> URL {
                let dest = f.p.trash.child(url.leaf)
                try FileManager.default.moveItem(at: url, to: dest)
                return dest
            }
            let engine = try Actions(fixture: f.p, finder: { url in
                finder.append(url.leaf)
                if url.leaf == "A-denied" { throw permissions }
                return try move(url)
            }, mover: { url in
                primary.append(url.leaf)
                switch url.leaf {
                case "A-denied", "C-authorize": throw permissions
                case "B-cancel": throw cancelled
                default: return try move(url)
                }
            })
            let result = try await engine.perform(Actions.preview(.health, rows))
            XCTAssertEqual(primary, ["A-denied", "B-cancel", "C-authorize", "D-normal"])
            XCTAssertEqual(finder, ["A-denied", "C-authorize"])
            XCTAssertEqual(result.count, 2); XCTAssertEqual(result.skipped.count, 2)
            XCTAssertEqual(result.bytes, rows.filter { ["C-authorize", "D-normal"].contains($0.url.leaf) }.reduce(0) { $0 + $1.bytes })
            XCTAssertEqual(try Storage(places: f.p).history().first?.bytes, result.bytes)
            XCTAssertTrue(FS.directory(root.child("A-denied"))); XCTAssertTrue(FS.directory(root.child("B-cancel")))
        }
    }

    func testPermissionRetryPinsIdentityAndRechecksNestedProtection() async throws {
        try await fixture { f in
            let dir = f.p.library.child("Caches/Palette")
            try f.write(dir.child("data"))
            let row = try XCTUnwrap(Scanner(f.p).candidate(dir, .health(.cache)))
            var contactedFinder = false
            let engine = try Actions(fixture: f.p, finder: { _ in
                contactedFinder = true; throw Issue("不得进入访达")
            }, mover: { url in
                try f.write(url.child("Cookies"))
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            })
            let result = try await engine.perform(Actions.preview(.health, [row]))
            XCTAssertEqual(result.count, 0); XCTAssertEqual(result.skipped.count, 1)
            XCTAssertFalse(contactedFinder); XCTAssertTrue(FS.regular(dir.child("Cookies")))
            XCTAssertTrue(try Storage(places: f.p).history().isEmpty)
        }
    }

    func testAppStoreReceiptFallbackAndDiagnosticDenialDoNotBlockBundle() async throws {
        try await fixture { f in
            let app = try f.app("记账示例", "com.fixture.market")
            try f.write(app.child("Contents/_MASReceipt/receipt"))
            try f.write(f.p.library.child("Logs/com.fixture.market/report.ips"))
            let info = try XCTUnwrap(Catalog(f.p).apps.first)
            let found = await ScanJobs.discovery(info, catalog: Catalog(f.p))
            let detail = await ScanJobs.checkedDetail(found, catalog: Catalog(f.p))
            let body = try XCTUnwrap(detail.body)
            XCTAssertTrue(Recycling.shouldAskFinder(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError), entry: body, places: f.p))
            XCTAssertFalse(Recycling.shouldAskFinder(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY)), entry: body, places: f.p))
            var asked: [String] = []
            let engine = try Actions(fixture: f.p, finder: { u in
                asked.append(u.leaf)
                guard u.key == app.key else { throw NSError(domain: NSOSStatusErrorDomain, code: -1743) }
                let dest = f.p.trash.child(u.leaf)
                try FileManager.default.moveItem(at: u, to: dest)
                return dest
            }, mover: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError) })
            let result = try await engine.perform(Actions.preview(.uninstall(app), detail.files + [body]))
            XCTAssertEqual(asked, ["com.fixture.market", "记账示例.app"])
            XCTAssertEqual(result.count, 1); XCTAssertEqual(result.skipped.count, 1)
            XCTAssertEqual(result.bytes, body.bytes)
            XCTAssertTrue(result.skipped[0].reason.contains("自动化"))
            XCTAssertTrue(FS.regular(f.p.library.child("Logs/com.fixture.market/report.ips")))
            XCTAssertTrue(FS.directory(f.p.trash.child("记账示例.app")))
        }
    }

    func testSnapshotRoundTripAndPrivateSchemaValidation() async throws {
        try await fixture { f in
            try f.app()
            try f.write(f.p.library.child("Caches/Old/data"))
            var r = await f.full()
            let disk = Storage(places: f.p), at = Date(timeIntervalSince1970: 1_600_000_000)
            let dates = ScanDates(health: at, apps: at, orphans: at)
            let snap = ScanSnapshot(places: f.p, report: r, dates: dates, radar: RadarSnapshot(rows: [], limited: [], downloads: false, threshold: 500, at: at))
            try disk.snapshot(snap)
            let url = f.p.storage.child("scan-cache.json")
            XCTAssertEqual(try XCTUnwrap(FS.info(url)).st_mode & 0o777, 0o600)
            let copy = try XCTUnwrap(disk.snapshot())
            XCTAssertEqual(copy.health, snap.health); XCTAssertEqual(copy.dates.health, at)
            XCTAssertEqual(copy.radar?.threshold, 500); XCTAssertEqual(copy.radar?.downloads, false)
            XCTAssertNil(copy.apps[0].body); XCTAssertTrue(copy.apps[0].files.isEmpty)
            r.health.append(Entry(url: f.p.home.child(".ssh/id_rsa"), bytes: 1, seal: 0, origin: .health(.cache)))
            try disk.snapshot(ScanSnapshot(places: f.p, report: r, dates: dates, radar: nil))
            XCTAssertThrowsError(try disk.snapshot())
            try f.write(url, Data("{".utf8))
            XCTAssertThrowsError(try disk.snapshot())
        }
    }

    @MainActor
    func testWindowStartupUsesSnapshotWithoutStartingDiskWalks() async throws {
        let f = try Fixture()
        defer { try? f.finish() }
        let cache = f.p.library.child("Caches/LastScan")
        try f.write(cache.child("data"))
        let r = await ScanJobs.health(f.p)
        let disk = Storage(places: f.p), at = Date(timeIntervalSince1970: 1_600_000_000)
        try disk.snapshot(ScanSnapshot(places: f.p, report: r, dates: ScanDates(health: at), radar: nil))
        try f.write(f.p.library.child("Caches/NewSinceScan/data"))
        let model = Desk(places: f.p, readOnly: true)
        model.start()
        let deadline = ContinuousClock.now + .seconds(3)
        while model.loadingSnapshot && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.loadingSnapshot)
        XCTAssertEqual(model.report.health.map(\.url.key), [cache.key]); XCTAssertEqual(model.dates.health, at)
        XCTAssertTrue(model.working.isEmpty); XCTAssertNil(model.dates.apps)
        model.go(.radar)
        XCTAssertNil(model.radar); XCTAssertTrue(model.working.isEmpty)
        model.scan(.health)
        while model.working.contains(.health) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.report.health.count, 2)
        XCTAssertEqual(try disk.snapshot()?.dates.health, at) // Read-only review does not publish to disk.
    }

    func testDroppedBundleExactOwnershipAndForbiddenSources() async throws {
        try await fixture { f in
            let desktop = f.p.home.child("Desktop"), policy = SafetyGuard(places: f.p)
            let original = try f.app(), outside = f.p.downloads.child("Palette.app")
            try f.dir(desktop)
            try FileManager.default.moveItem(at: original, to: outside)
            try f.write(f.p.library.child("Caches/com.example.palette/data"))
            let app = try XCTUnwrap(Catalog.dropped(outside, policy: policy))
            XCTAssertTrue(Catalog(f.p).apps.isEmpty)
            let catalog = Catalog(f.p, including: outside)
            XCTAssertNil(catalog.apps[0].body)
            let related = await ScanJobs.discovery(app, catalog: catalog)
            XCTAssertEqual(related.files.count, 1)
            XCTAssertNotNil(related.files[0].lock)
            let detail = await ScanJobs.checkedDetail(related, catalog: catalog)
            XCTAssertNil(detail.files[0].lock)
            for folder in [f.p.home.child("Documents"), desktop.child("Project"), f.p.machine.child("Volumes/NAS"), f.p.downloads.child("Parent.app/Contents/Helpers")] {
                let rejected = folder.child("Palette.app")
                try f.dir(folder)
                try FileManager.default.copyItem(at: outside, to: rejected)
                XCTAssertNil(Catalog.dropped(rejected, policy: policy))
            }
            let link = f.p.downloads.child("Alias.app")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertNil(Catalog.dropped(link, policy: policy))
            let sameID = try f.app("Renamed", SweepIdentity.bundleID)
            XCTAssertNil(Catalog.dropped(sameID, policy: policy))
            let moved = try await f.actions().perform(Actions.preview(.uninstall(outside), detail.files + [try XCTUnwrap(detail.body)]))
            XCTAssertEqual(moved.count, 2)
            XCTAssertTrue(FS.directory(sameID))
        }
    }
}

extension CleanerTests {
    func testNativeFileReferenceFollowsOriginalInodeAcrossRename() async throws {
        try await fixture { f in
            let before = f.p.downloads.child("quoted ' name"), after = f.p.downloads.child("renamed")
            try f.write(before)
            let pin = try XCTUnwrap(PinnedItem(before))
            XCTAssertTrue(pin.identity.hasPrefix("file:///.file/id="))
            XCTAssertEqual(pin.current?.key, before.key)
            try FileManager.default.moveItem(at: before, to: after)
            try f.write(before)
            XCTAssertEqual(pin.current?.key, after.key)
            XCTAssertNotEqual(pin.current?.path, pin.originalPath)
        }
    }
}

extension CleanerTests {
    func testFinderAliasValidationWithQuotedPathAndReplacedFile() async throws {
        try await fixture { f in
            let url = f.p.downloads.child("资料 ' test.app")
            try f.dir(url)
            let pin = try XCTUnwrap(PinnedItem(url))
            func validate() throws -> String {
                // Execute just the identity check in the real AppleScript interpreter.
                // This script has no Finder command and never moves anything.
                let check = Recycling.aliasHandler + """

                on run argv
                    try
                        set targetItem to my pinnedAlias(item 1 of argv, item 2 of argv)
                        return "verified"
                    on error errText number errNumber
                        return errNumber as text
                    end try
                end run
                """
                let proc = Process(), pipe = Pipe()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", check, "--", pin.originalPath, pin.identity]
                proc.currentDirectoryURL = f.root
                proc.standardOutput = pipe
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            }
            XCTAssertEqual(try validate(), "verified")
            try FileManager.default.moveItem(at: url, to: f.p.downloads.child("previous.app"))
            try f.dir(url)
            XCTAssertEqual(try validate(), "-43")
        }
    }
}

extension CleanerTests {
    func testJournalWriteFailureReportsAlreadyMovedFiles() async throws {
        try await fixture { f in
            for name in ["First", "Second"] { try f.write(f.p.library.child("Caches").child(name).child("data")) }
            let rows = await ScanJobs.health(f.p).health
            let engine = try Actions(fixture: f.p) { url in
                let destination = f.p.trash.child(url.leaf)
                try FileManager.default.moveItem(at: url, to: destination)
                let journal = f.p.storage.child("history.json")
                try FileManager.default.moveItem(at: journal, to: f.p.storage.child("interrupted.json"))
                try f.dir(journal)
                return destination
            }
            let result = try await engine.perform(Actions.preview(.health, rows))
            XCTAssertEqual(result.count, 1)
            XCTAssertEqual(result.skipped.count, 1)
            XCTAssertNotNil(result.historyNotice)
            XCTAssertTrue(FS.directory(f.p.library.child("Caches/Second")))
        }
    }
}
