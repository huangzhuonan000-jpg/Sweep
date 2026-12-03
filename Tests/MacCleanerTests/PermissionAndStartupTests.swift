import XCTest
import Darwin
@testable import MacCleaner

extension CleanerTests {
    func testReadOnlyAccessProbeDistinguishesMissingListableAndDenied() async throws {
        try await fixture { f in
            let before = try FS.children(f.p.home, hidden: true)
            XCTAssertEqual(DiskAccess.probe(f.p), .readable)
            XCTAssertEqual(DiskAccess.probe(f.p) { _, _ in .unavailable }, .unknown)
            XCTAssertEqual(DiskAccess.probe(f.p) { url, _ in url == f.p.trash ? .denied : .open }, .restricted)
            let shelf = f.p.library.child("Group Containers")
            XCTAssertEqual(DiskAccess.probe(f.p) { url, _ in url == shelf ? .denied : .open }, .restricted)
            XCTAssertEqual(try FS.children(f.p.home, hidden: true), before)
            XCTAssertNil(FS.info(f.p.storage))
        }
    }

    func testUnreadableContainerDoesNotBlockBodyAndAppDataCanBeLeftUnselected() async throws {
        try await fixture { f in
            let url = try f.app("LocalSend", "org.fixture.localsend")
            let folder = f.p.library.child("Containers/org.fixture.localsend")
            try f.write(folder.child("Data/file"))
            let catalog = Catalog(f.p), app = try XCTUnwrap(catalog.apps.first)
            let found = await ScanJobs.discovery(app, catalog: catalog)
            XCTAssertEqual(chmod(folder.path, 0), 0)
            defer { _ = chmod(folder.path, 0o700) }
            let denied = await ScanJobs.checkedDetail(found, catalog: catalog, access: .restricted)
            XCTAssertEqual(denied.files.first?.lock, ItemRestriction.filePermission)
            let origin = Origin.residue(url, .containers)
            XCTAssertEqual(DiskAccess.reason(EPERM, origin: origin), ItemRestriction.fullDisk)
            let cocoa = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                                userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
            XCTAssertEqual(DiskAccess.reason(cocoa, origin: origin, access: .restricted), ItemRestriction.filePermission)
            XCTAssertFalse(SafetyGuard(places: f.p).canSelect(try XCTUnwrap(denied.files.first)))
            XCTAssertNil(denied.lock)
            XCTAssertNotNil(denied.body)
            XCTAssertEqual(chmod(folder.path, 0o700), 0)
            let unlocked = await ScanJobs.checkedDetail(found, catalog: catalog, access: .readable)
            XCTAssertNil(try XCTUnwrap(unlocked.files.first).lock)
            try f.write(folder.child("Data/Local Storage/account"))
            let readable = await ScanJobs.checkedDetail(found, catalog: catalog, access: .restricted)
            XCTAssertNil(try XCTUnwrap(readable.files.first).lock)
            XCTAssertNil(readable.lock)
            let plan = try Actions.preview(.uninstall(url), [XCTUnwrap(readable.body)])
            let result = try await f.actions().perform(plan)
            XCTAssertTrue(result.skipped.isEmpty)
            XCTAssertEqual(result.files.map(\.source), [url.path])
            XCTAssertTrue(FS.regular(folder.child("Data/Local Storage/account")))
        }
    }

    func testTrashingOwnedContainerMovesLinksWithoutTraversingTheirTargets() async throws {
        try await fixture { f in
            let app = try f.app(), origin = Origin.residue(app, .containers)
            let url = f.p.library.child("Containers/com.example.palette")
            let links = ["Data/Desktop": f.p.home.child("Desktop"), "Data/Downloads": f.p.downloads,
                         "Data/Library/Keychains": f.p.library.child("Keychains")]
            let marker = "fixture.keychain-db"
            try f.write(url.child(".com.apple.containermanagerd.metadata.plist"))
            for (path, target) in links {
                try f.write(target.child(marker), Data("mock user data".utf8))
                try f.dir(url.child(path).parent)
                try FileManager.default.createSymbolicLink(at: url.child(path), withDestinationURL: target)
            }
            try f.write(url.child("Data/Library/Preferences/com.apple.security.plist"))
            let safe = Scanner(f.p).checkedEntry(url, origin, catalog: Catalog(f.p))
            XCTAssertNil(safe.lock)
            // Changing a target after preview must not change the container's fingerprint.
            for target in links.values { try f.write(target.child(marker), Data("updated".utf8)) }
            let body = try XCTUnwrap(Scanner(f.p).candidate(app, .application))
            let moved = try await f.actions().perform(Actions.preview(.uninstall(app), [safe, body]))
            XCTAssertEqual(moved.count, 2)
            let record = try XCTUnwrap(moved.files.first { $0.source == url.path })
            let destination = URL(fileURLWithPath: record.destination)
            for (path, target) in links {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destination.child(path).path), target.path)
                XCTAssertEqual(try Data(contentsOf: target.child(marker)), Data("updated".utf8))
            }
        }
    }

    func testUpdaterAndVendorAgentsSortAheadOfLockedServices() async throws {
        try await fixture { f in
            let users = ["com.google.keystone.agent", "com.google.GoogleUpdater.wake", "com.microsoft.EdgeUpdater.wake", "com.adobe.ccxprocess"]
            let system = ["org.fixture.sync", "org.fixture.backup", "com.apphousekitchen.aldente-pro.helper", "com.adobe.ccxprocess"]
            for label in users {
                try f.plist(f.p.agents.child(label + ".plist"), ["Label":label, "ProgramArguments":["/usr/bin/open","--wake"]])
            }
            let google = f.p.library.child("Application Support/Google/GoogleUpdater")
            try f.plist(google.child("42/GoogleUpdater.app/Contents/Info.plist"), ["CFBundleIdentifier":"com.google.GoogleUpdater"])
            try FileManager.default.createSymbolicLink(atPath: google.child("Current").path, withDestinationPath: "42")
            try f.plist(f.p.agents.child(users[1] + ".plist"), ["Label":users[1], "ProgramArguments":[google.child("Current/GoogleUpdater.app/Contents/MacOS/GoogleUpdater").path, "--vmodule=*/chrome/updater/*=2"]])
            for label in system {
                try f.plist(AgentScope.daemon.root(f.p).child(label + ".plist"), ["Label":label, "ProgramArguments":["/bin/sh"]])
            }
            let core = [SweepIdentity.bundleID, SweepIdentity.bundleID + ".operations",
                        SweepIdentity.bundleID + ".snapshots", "sweepoperations"]
            for label in core + ["com.apple.example"] { try f.plist(f.p.agents.child(label + ".plist"), ["Label":label]) }
            try f.plist(f.p.agents.child("com.google.keystone.empty.plist"), [:])
            try f.plist(f.p.agents.child("pretending.plist"), ["Label":"com.adobe.updater", "ProgramArguments":["/bin/sh","-c","/Library/Apple/Fixture"]])
            var calls = 0
            let service = try AgentService(fixture: f.p) { _,_,_ in calls += 1; return false }
            let rows = service.list(), allowed = rows.prefix(while: { $0.lock == nil })
            XCTAssertEqual(Set(allowed.filter { !$0.system }.map(\.label)), Set(users))
            XCTAssertEqual(Set(allowed.filter(\.system).map(\.label)), Set(system))
            XCTAssertTrue(allowed.prefix(users.count).allSatisfy { !$0.system })
            XCTAssertEqual(rows.last?.lock, "系统只读")
            XCTAssertEqual(rows.first(where: { $0.label == "com.google.keystone.empty" })?.lock, "空配置")
            for label in core + ["com.adobe.updater", "com.apple.example"] {
                var item = try XCTUnwrap(rows.first { $0.label == label })
                XCTAssertEqual(item.lock, label.hasPrefix("com.apple.") ? "系统只读" : ItemRestriction.core)
                item.lock = nil
                XCTAssertThrowsError(try service.toggle(item))
                XCTAssertTrue(FS.regular(item.url))
            }
            XCTAssertEqual(calls, 0)
        }
    }

    func testSystemBackupsStayInOriginalScopeAndForeignDuplicateCanKeepRunning() async throws {
        try await fixture { f in
            let label = "com.adobe.ccxprocess", file = label + ".plist"
            let personal = f.p.agents.child(file), system = AgentScope.systemAgent.root(f.p).child(file)
            let daemon = AgentScope.daemon.root(f.p).child(file)
            for url in [personal, system, daemon] { try f.plist(url, ["Label":label, "Program":"/bin/sh"]) }
            var loaded: Set<String> = [system.path, daemon.path], failLoad = false, stopCount = 0
            let service = try AgentService(fixture: f.p) { action, _, url in
                switch action {
                case .loaded: return loaded.contains(url.path)
                case .unload: stopCount += 1; loaded.remove(url.path)
                case .load: if failLoad { throw Issue("模拟载入失败") }; loaded.insert(url.path)
                }
                return true
            }
            func row(_ u: URL) throws -> AgentItem { try XCTUnwrap(service.list().first { $0.url.path == u.path }) }
            try service.toggle(row(personal))
            XCTAssertEqual(stopCount, 0)
            XCTAssertEqual(loaded, [system.path, daemon.path])
            let original = try Data(contentsOf: system)
            try service.toggle(row(system))
            try service.toggle(row(daemon))
            let saved = AgentScope.systemAgent.backup(f.p).child(file), savedDaemon = AgentScope.daemon.backup(f.p).child(file)
            XCTAssertEqual(try Data(contentsOf: saved), original)
            XCTAssertTrue(FS.regular(savedDaemon)); XCTAssertTrue(FS.regular(f.p.disabled.child(file)))
            XCTAssertEqual(AgentScope.systemAgent.domain(uid: 501), "gui/501"); XCTAssertEqual(AgentScope.daemon.domain(uid: 501), "system")
            failLoad = true
            XCTAssertThrowsError(try service.toggle(row(saved)))
            XCTAssertTrue(FS.regular(saved)); XCTAssertNil(FS.info(system))
            failLoad = false
            try f.write(system)
            XCTAssertThrowsError(try service.toggle(row(saved)))
            XCTAssertEqual(try Data(contentsOf: saved), original)
            try FileManager.default.moveItem(at: system, to: f.p.downloads.child("collision"))
            try service.toggle(row(saved))
            XCTAssertEqual(try Data(contentsOf: system), original)
            XCTAssertTrue(loaded.contains(system.path)); XCTAssertNil(FS.info(saved))
            let changed = try row(savedDaemon)
            XCTAssertEqual(chmod(savedDaemon.path, 0o666), 0)
            XCTAssertThrowsError(try service.toggle(changed))
            XCTAssertNotNil(try row(savedDaemon).lock)
            XCTAssertNil(FS.info(daemon))
        }
    }

    func testAdminRetryOnlyForConfirmedBodyAndNativeDestination() async throws {
        try await fixture { f in
            let app = try f.app("LocalSend", "org.fixture.localsend")
            try f.write(app.child("Contents/_MASReceipt/receipt"))
            let stopped = f.p.library.child("Containers/org.fixture.localsend/private")
            try f.write(stopped)
            let body = try XCTUnwrap(Scanner(f.p).candidate(app, .application))
            let intent = Intent.uninstall(app), pin = try XCTUnwrap(PinnedItem(app))
            let originalCollision = f.p.trash.child(app.leaf)
            try f.dir(originalCollision)
            try f.write(originalCollision.child("previous"))
            let denied = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            var order: [String] = []
            let engine = try Actions(fixture: f.p, finder: { _ in order.append("finder"); throw denied }, administrator: { source in
                order.append("administrator")
                let trash = try AdminAuthorization.authorizedTrash(pin, body, intent, places: f.p)
                XCTAssertEqual(trash.path, f.p.trash.path)
                let destination = trash.child("LocalSend 10-20-30.app")
                try FileManager.default.moveItem(at: source, to: destination)
                return destination
            }, mover: { _ in order.append("workspace"); throw denied })
            let result = try await engine.perform(Actions.preview(intent, [body]))
            XCTAssertEqual(order, ["workspace", "finder", "administrator"])
            XCTAssertEqual(result.count, 1); XCTAssertTrue(result.skipped.isEmpty)
            XCTAssertTrue(FS.regular(originalCollision.child("previous")))
            XCTAssertTrue(FS.regular(stopped))
            XCTAssertEqual(try Storage(places: f.p).history().first?.files.first?.destination, result.files[0].destination)
        }
    }

    func testAdminRetryRefusesCancellationReplacementAndForgedProtectedRequest() async throws {
        try await fixture { f in
            let app = try f.app(), body = try XCTUnwrap(Scanner(f.p).candidate(app, .application))
            let intent = Intent.uninstall(app), original = try XCTUnwrap(PinnedItem(app))
            let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            var attempts = 0
            let engine = try Actions(fixture: f.p, finder: { _ in
                try f.write(app.child("Contents/Resources/Login Data"))
                throw denied
            }, administrator: { _ in attempts += 1; throw Issue("意外授权") }, mover: { _ in throw denied })
            let result = try await engine.perform(Actions.preview(intent, [body]))
            XCTAssertEqual(result.count, 0); XCTAssertEqual(attempts, 0)
            XCTAssertThrowsError(try AdminAuthorization.authorizedTrash(original, body, intent, places: f.p))
            XCTAssertFalse(Recycling.shouldAskAdministrator(NSError(domain: NSOSStatusErrorDomain, code: -128), entry: body, places: f.p))
            XCTAssertFalse(Recycling.shouldAskAdministrator(NSError(domain: NSOSStatusErrorDomain, code: -1743), entry: body, places: f.p))
            let core = try f.app("Ordinary", SweepIdentity.bundleID), pin = try XCTUnwrap(PinnedItem(core))
            XCTAssertNil(Scanner(f.p).candidate(core, .application))
            let raw = FS.measure(core, inspectingChildNames: false)
            let forged = Entry(url: core, bytes: Int64(raw.bytes), seal: raw.signature, origin: .application)
            XCTAssertThrowsError(try AdminAuthorization.authorizedTrash(pin, forged, .uninstall(core), places: f.p))
            let outside = f.p.home.child("Documents/not-trash")
            let falseReceipt = Entry(url: outside, bytes: 0, seal: 0, origin: .application)
            XCTAssertThrowsError(try AdminAuthorization.authorizedTrash(original, falseReceipt, .uninstall(outside), places: f.p))
        }
    }

    func testAdminCommandQuotesEveryArgumentAndNeverAcceptsAShellOperation() async throws {
        try await fixture { f in
            let name = "名字 ' \" $(printf INJECTED); `printf injected`\n--flag"
            let app = try f.app(name), pin = try XCTUnwrap(PinnedItem(app))
            let body = try XCTUnwrap(Scanner(f.p).candidate(app, .application))
            let plan = AdminEnvelope(uid: getuid(), request: .trash(pin, body, .uninstall(app)))
            let args = try AdminAuthorization.arguments(worker: app, digest: String(repeating: "a", count: 64), envelope: plan, prompt: name)
            XCTAssertFalse(args[1].contains(name))
            XCTAssertFalse(AdminAuthorization.stageWorker.contains("rm "))
            XCTAssertFalse(AdminAuthorization.stageWorker.contains("/bin/mv"))
            XCTAssertTrue(AdminAuthorization.stageWorker.contains("--authorized-operation"))
            // Compile the actual admin AppleScript; run only its quoting loop.
            // The shell below simply prints the helper path. No privilege is requested.
            func run(_ executable: String, _ args: [String]) throws -> String {
                let p = Process(), out = Pipe()
                p.currentDirectoryURL = f.root
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = args; p.standardOutput = out; p.standardError = FileHandle.nullDevice
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
                XCTAssertEqual(p.terminationStatus, 0)
                return String(decoding: data, as: UTF8.self)
            }
            _ = try run("/usr/bin/osacompile", ["-o", f.root.child("authorization.scpt").path, "-e", AdminAuthorization.script])
            var inspect = args
            inspect[1] = AdminAuthorization.script.replacingOccurrences(of: "return do shell script commandText with administrator privileges with prompt (item 7 of argv)", with: "return commandText")
            var command = try run("/usr/bin/osascript", inspect)
            let prefix = "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c"
            XCTAssertTrue(command.hasPrefix(prefix))
            command = "set --" + command.dropFirst(prefix.count) + "\n/usr/bin/printf '%s' \"$3\""
            XCTAssertEqual(try run("/bin/sh", ["-c", command]), app.path)
            let data = try XCTUnwrap(Data(base64Encoded: args[7]))
            if case let .trash(decodedPin, decodedEntry, decodedIntent) = try JSONDecoder().decode(AdminEnvelope.self, from: data).request {
                XCTAssertEqual(decodedPin.identity, pin.identity); XCTAssertEqual(decodedEntry, body); XCTAssertEqual(decodedIntent, .uninstall(app))
            } else { XCTFail("应为单项移入废纸篓") }
        }
    }
}

extension CleanerTests {
    @MainActor
    func testBodyOnlyConfirmationInReadOnlyWindowNeverStartsAMove() async throws {
        let f = try Fixture()
        defer { try? f.finish() }
        let url = try f.app("LocalSend", "org.fixture.localsend")
        let catalog = Catalog(f.p), app = try XCTUnwrap(catalog.apps.first)
        let detail = await ScanJobs.checkedDetail(app, catalog: catalog)
        let desk = Desk(places: f.p, readOnly: true)
        desk.panel = .app(detail)
        desk.preview(.uninstall(url), [try XCTUnwrap(detail.body)])
        guard case let .confirm(plan) = desk.panel else { return XCTFail("应立即显示确认清单") }
        XCTAssertEqual(plan.entries.map(\.url.path), [url.path]); XCTAssertGreaterThan(plan.bytes, 0)
        desk.perform(plan)
        XCTAssertFalse(desk.busy); XCTAssertTrue(FS.directory(url))
        XCTAssertTrue(try FS.children(f.p.trash, hidden: true).isEmpty)
        XCTAssertNil(FS.info(f.p.storage))
    }
}

extension CleanerTests {
    func testSnapshotDiscardsOldDetailLocksAndKeepsVerifiedIdentityLocks() async throws {
        try await fixture { f in
            let ordinary = try f.app(), core = try f.app("Network", SweepIdentity.bundleID)
            let unknown = try f.app("Unidentified", "")
            var report = Report()
            report.apps = Catalog(f.p).apps.map {
                var row = $0
                row.lock = "旧版扫描未能核验"
                return row
            }
            let cached = try ScanSnapshot(places: f.p, report: report, dates: ScanDates(), radar: nil).validated(for: f.p)
            XCTAssertNil(try XCTUnwrap(cached.apps.first { $0.url.path == ordinary.path }).lock)
            XCTAssertEqual(try XCTUnwrap(cached.apps.first { $0.url.path == core.path }).lock, ItemRestriction.core)
            XCTAssertEqual(try XCTUnwrap(cached.apps.first { $0.url.path == unknown.path }).lock, "无法核实归属")
        }
    }
}
