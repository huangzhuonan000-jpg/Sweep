import XCTest
@testable import MacCleaner

extension CleanerTests {
    func testOrdinaryAppsAndTheirOwnLibraryDataPassDetailAndUninstallChecks() async throws {
        try await fixture { f in
            let products = [("Palette", "org.fixture.palette"), ("Canvas", "org.fixture.canvas"),
                            ("Photos Demo", "org.fixture.photos"), ("记账示例", "org.fixture.ledger")]
            let resources = ["Cookies", "Login Data", "Local Storage/leveldb/db", "Session Storage/db",
                             "IndexedDB/data", "Local State", "certs/cacert.pem", "certs/client.key", "token.json",
                             "Preferences/com.apple.security.plist", "plugins/sample/README.md",
                             "plugins/sample/config.txt"]
            for (name, id) in products {
                let app = try f.app(name, id)
                let container = f.p.library.child("Containers").child(id)
                try f.write(container.child(".com.apple.containermanagerd.metadata.plist"))
                for root in [app.child("Contents/Resources"), container.child("Data/Library"),
                             f.p.library.child("Application Support").child(name), f.p.library.child("Caches").child(id)] {
                    for path in resources { try f.write(root.child(path)) }
                }
            }
            let policy = SafetyGuard(places: f.p), catalog = Catalog(f.p)
            XCTAssertEqual(catalog.apps.count, products.count)
            for app in catalog.apps {
                let found = await ScanJobs.discovery(app, catalog: catalog)
                let detail = await ScanJobs.checkedDetail(found, catalog: catalog)
                XCTAssertNil(detail.lock, app.name)
                let body = try XCTUnwrap(detail.body)
                let expected = [f.p.library.child("Containers").child(app.bundleID),
                                f.p.library.child("Application Support").child(app.name),
                                f.p.library.child("Caches").child(app.bundleID)]
                XCTAssertEqual(Set(detail.files.map(\.url.key)), Set(expected.map(\.key)))
                let selected = SelectionScope(detail.files, selection: Set(detail.files.map(\.url)), guard: policy)
                XCTAssertTrue(selected.allSelected)
                XCTAssertEqual(selected.picked.count, expected.count)
                let moved = try await f.actions().perform(Actions.preview(.uninstall(app.url), selected.picked + [body]))
                XCTAssertTrue(moved.skipped.isEmpty)
                XCTAssertEqual(Set(moved.files.map(\.source)), Set((expected + [app.url]).map(\.path)))
                for file in moved.files {
                    let destination = URL(fileURLWithPath: file.destination)
                    XCTAssertEqual(destination.parent.key, f.p.trash.key)
                    let root: URL
                    switch file.source {
                    case app.url.path: root = destination.child("Contents/Resources")
                    case expected[0].path: root = destination.child("Data/Library")
                    default: root = destination
                    }
                    for path in resources { XCTAssertTrue(FS.regular(root.child(path)), path) }
                }
            }
        }
    }

    func testCoreAppNamesAndAllThreePlistFieldsProtectBodyAndOwner() async throws {
        try await fixture { f in
            let coreNames = ["Sweep", "Google Chrome", "Microsoft Edge", "Safari", "Firefox", "Brave Browser", "Arc"]
            for (i, name) in coreNames.enumerated() { try f.app(name, "org.fixture.core\(i)") }
            let identities = [("CFBundleIdentifier", "com.apple.fixture"), ("CFBundleName", "Sweep"),
                              ("CFBundleDisplayName", "Safari")]
            for (i, field) in identities.enumerated() {
                let url = try f.app("Renamed\(i)")
                var plist = ["CFBundleIdentifier": "org.fixture.renamed\(i)", "CFBundleName": "Utility",
                             "CFBundleDisplayName": "Utility", "CFBundleExecutable": "Utility"]
                plist[field.0] = field.1
                try f.plist(url.child("Contents/Info.plist"), plist)
            }
            let catalog = Catalog(f.p), policy = SafetyGuard(places: f.p), scanner = Scanner(f.p)
            XCTAssertEqual(catalog.apps.count, coreNames.count + identities.count)
            for app in catalog.apps {
                XCTAssertEqual(app.lock, ItemRestriction.core, app.name)
                let detail = await ScanJobs.checkedDetail(app, catalog: catalog)
                XCTAssertNil(detail.body)
                let folder = f.p.library.child("Containers").child(app.bundleID)
                try f.write(folder.child("fixture"))
                let intent = Intent.uninstall(app.url)
                for (url, origin) in [(app.url, Origin.application), (folder, .residue(app.url, .containers))] {
                    let row = scanner.checkedEntry(url, origin, catalog: catalog)
                    XCTAssertEqual(row.lock, ItemRestriction.core, url.leaf)
                    let raw = FS.measure(url, inspectingChildNames: false)
                    let forged = Entry(url: url, bytes: Int64(raw.bytes), seal: raw.signature, origin: origin)
                    XCTAssertFalse(policy.canSelect(forged))
                    XCTAssertThrowsError(try Actions(f.p).verify(forged, intent: intent, catalog: catalog))
                }
            }
            let utility = try f.app("Ordinary")
            try f.plist(utility.child("Contents/Info.plist"), ["CFBundleIdentifier":"org.fixture.ordinary",
                         "CFBundleName":"Ordinary", "CFBundleDisplayName":"Ordinary", "CFBundleExecutable":"sweepoperations"])
            let live = Catalog(f.p)
            let body = scanner.checkedEntry(utility, .application)
            XCTAssertNil(body.lock)
            XCTAssertNoThrow(try Actions(f.p).verify(body, intent: .uninstall(utility), catalog: live))
            var report = Report()
            report.apps = live.apps
            let restored = try ScanSnapshot(places: f.p, report: report, dates: ScanDates(), radar: nil).validated(for: f.p)
            XCTAssertEqual(restored.apps.filter { $0.lock == nil }.map(\.url.key), [utility.key])
        }
    }

    func testUnconfirmedOwnershipCannotUseAppRules() async throws {
        try await fixture { f in
            let canvas = try f.app("Canvas", "org.fixture.canvas")
            let other = try f.app("Other", "org.fixture.other")
            let support = f.p.library.child("Application Support"), cache = f.p.library.child("Caches")
            let owned = support.child("Canvas"), shared = cache.child("TEAM.shared")
            let orphan = support.child("org.former.utility")
            for root in [owned, shared, orphan] { try f.write(root.child("Local Storage/login")) }
            let group = f.p.library.child("Group Containers/team.fixture.shared")
            try f.write(group.child("Cookies"))
            var catalog = Catalog(f.p)
            for i in catalog.apps.indices { catalog.apps[i].groups = [group.leaf] }
            let scanner = Scanner(f.p)
            let wrongOwner = Origin.residue(other, .support), declared = Origin.residue(canvas, .support)
            XCTAssertNil(scanner.checkedEntry(owned, declared).lock)
            XCTAssertNotNil(scanner.checkedEntry(owned, wrongOwner).lock)
            for (url, origin) in [(owned, wrongOwner), (owned.child("Local Storage"), declared),
                                  (orphan, declared), (group, .residue(canvas, .groups))] {
                XCTAssertNotNil(scanner.checkedEntry(url, origin, catalog: catalog).lock)
                let raw = FS.measure(url, inspectingChildNames: false)
                let forged = Entry(url: url, bytes: Int64(raw.bytes), seal: raw.signature, origin: origin)
                let intent = Intent.uninstall(origin == wrongOwner ? other : canvas)
                XCTAssertThrowsError(try Actions(f.p).verify(forged, intent: intent, catalog: catalog))
            }
            XCTAssertEqual(scanner.checkedEntry(orphan, .orphan(.support)).lock, ItemRestriction.core)
            XCTAssertEqual(scanner.checkedEntry(shared, .health(.cache)).lock, ItemRestriction.core)
            let before = scanner.checkedEntry(owned, declared, catalog: catalog)
            XCTAssertNil(before.lock)
            try f.plist(canvas.child("Contents/Info.plist"), ["CFBundleIdentifier":"org.fixture.canvas", "CFBundleName":"Sweep",
                                                           "CFBundleDisplayName":"Canvas"])
            XCTAssertEqual(scanner.checkedEntry(owned, declared, catalog: catalog).lock, ItemRestriction.core)
            XCTAssertThrowsError(try Actions(f.p).verify(before, intent: .uninstall(canvas), catalog: catalog))
        }
    }

    func testSharedAliasesAndProtectedPackagesAtShelfRootsCannotBeClaimed() async throws {
        try await fixture { f in
            let app = try f.app("Canvas", "org.fixture.canvas")
            let folder = f.p.library.child("Application Support/Canvas")
            try f.write(folder.child("Cookies"))
            let scanner = Scanner(f.p), origin = Origin.residue(app, .support)
            let original = scanner.checkedEntry(folder, origin)
            XCTAssertNil(original.lock)
            var incomplete = Catalog(f.p)
            incomplete.complete = false
            XCTAssertNotNil(scanner.checkedEntry(folder, origin, catalog: incomplete).lock)

            let other = try f.app("Renamed", SweepIdentity.bundleID)
            try f.plist(other.child("Contents/Info.plist"), ["CFBundleIdentifier":SweepIdentity.bundleID,
                        "CFBundleName":"Canvas", "CFBundleDisplayName":"Renamed", "CFBundleExecutable":"Sweep"])
            let shared = f.p.library.child("Application Support/Shared")
            try f.write(shared.child("user-data"))
            let bareID = try f.app("Utility", "Shared")
            let catalog = Catalog(f.p)
            XCTAssertEqual(Set(catalog.owners(folder, .support).map(\.url.key)), [app.key, other.key])
            XCTAssertNotNil(scanner.checkedEntry(folder, origin, catalog: catalog).lock)
            XCTAssertThrowsError(try Actions(f.p).verify(original, intent: .uninstall(app), catalog: catalog))
            XCTAssertNotNil(scanner.checkedEntry(shared, .residue(bareID, .support), catalog: catalog).lock)

            let package = f.p.library.child("Caches/org.former.utility.app")
            try f.plist(package.child("Contents/Info.plist"), ["CFBundleIdentifier":"com.apple.example"])
            XCTAssertEqual(scanner.checkedEntry(package, .orphan(.caches)).lock, ItemRestriction.core)
        }
    }

    func testBrowserCacheExceptionOnlyAppliesToThreeOptInLeaves() async throws {
        try await fixture { f in
            let policy = SafetyGuard(places: f.p), scanner = Scanner(f.p)
            let app = try f.app()
            let catalog = Catalog(f.p)
            var leaves: Set<String> = []
            for name in SafetyGuard.browserRoots {
                let profile = f.p.library.child("Caches").child(name).child("Blue/Default")
                for path in ["Cache/Cache_Data", "Code Cache/js", "Code Cache/wasm"] {
                    let leaf = profile.child(path)
                    try f.write(leaf.child("data_0")); leaves.insert(leaf.key)
                    XCTAssertTrue(policy.blocked(leaf))
                    XCTAssertFalse(policy.blocked(leaf, web: true))
                }
                for path in ["Cookies", "Login Data", "IndexedDB/store", "Local Storage/Cache/Cache_Data", "GPUCache"] {
                    let item = profile.child(path)
                    try f.write(item.child("fixture"))
                    XCTAssertTrue(policy.blocked(item, web: true))
                    XCTAssertEqual(scanner.checkedEntry(item, .residue(app, .caches), catalog: catalog).lock, ItemRestriction.core)
                }
                XCTAssertTrue(policy.blocked(profile, web: true))
            }
            for name in ["Google/Chrome/Default", "Google/Chrome/Profile 1", "Microsoft Edge/Default"] {
                let profile = f.p.library.child("Application Support").child(name)
                for path in ["", "Cookies", "Login Data", "Local Storage", "Cache/Cache_Data"] {
                    let item = path.isEmpty ? profile : profile.child(path)
                    try f.dir(item)
                    XCTAssertTrue(policy.blocked(item, web: true))
                    let row = scanner.checkedEntry(item, .residue(app, .support), catalog: catalog)
                    XCTAssertEqual(row.lock, ItemRestriction.core)
                    XCTAssertFalse(policy.canSelect(row))
                }
            }
            let report = await ScanJobs.health(f.p)
            XCTAssertEqual(Set(report.health.map(\.url.key)), leaves)
            XCTAssertTrue(report.health.allSatisfy { $0.origin == .health(.browser) })
            XCTAssertEqual(report.summary.recommendedReclaimableBytes, 0)
        }
    }
}
