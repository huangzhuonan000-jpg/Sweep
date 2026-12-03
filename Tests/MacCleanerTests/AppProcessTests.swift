import AppKit
import XCTest
@testable import MacCleaner

@MainActor
final class AppProcessTests: XCTestCase {
    private var hasWorkspaceSession: Bool {
        ProcessInfo.processInfo.environment["SWEEP_TEST_HEADLESS"] != "1" && CGSessionCopyCurrentDictionary() != nil
    }

    private func fixture() throws -> Fixture {
        let f = try Fixture()
        addTeardownBlock { try f.finish() }
        return f
    }

    private func installExecutable(_ url: URL, in f: Fixture) throws {
        let template = f.root.child("FixtureProgram")
        if !FS.regular(template) {
            let source = try XCTUnwrap(Bundle.module.url(forResource: "ProcessFixture", withExtension: "m", subdirectory: "Fixtures"))
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compiler.arguments = ["clang", "-framework", "AppKit", source.path, "-o", template.path]
            compiler.currentDirectoryURL = f.root
            try compiler.run()
            compiler.waitUntilExit()
            guard compiler.terminationStatus == 0 else { throw Issue("模拟进程编译失败。") }
        }
        try f.dir(url.parent)
        try FileManager.default.copyItem(at: template, to: url)
    }

    private func waitFor(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Issue(message) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func prepareChild(_ binary: URL, _ mode: String, in f: Fixture) throws -> (process: Process, marker: URL) {
        guard binary.path.hasPrefix(f.root.path + "/"), FS.physical(binary) else { throw Issue("仅允许启动当前模拟目录内的文件。") }
        let process = Process(), control = Pipe(), marker = f.root.child(UUID().uuidString)
        process.executableURL = binary
        process.currentDirectoryURL = f.root
        process.arguments = [mode, marker.path, "-ApplePersistenceIgnoreState", "YES"]
        process.standardInput = control
        process.standardError = FileHandle.nullDevice
        addTeardownBlock {
            try control.fileHandleForWriting.close()
            let child = process.processIdentifier
            guard child > 0 else { return }
            var status: Int32 = 0, waited: pid_t
            repeat { waited = waitpid(child, &status, 0) } while waited < 0 && errno == EINTR
            XCTAssertTrue(waited == child || (waited < 0 && errno == ECHILD))
        }
        return (process, marker)
    }

    private func launch(_ binary: URL, _ mode: String, in f: Fixture) async throws -> (process: Process, marker: URL) {
        let child = try prepareChild(binary, mode, in: f)
        try child.process.run()
        try await waitFor("模拟进程未就绪。") { FS.regular(child.marker) }
        return child
    }

    private func target(_ url: URL, in f: Fixture) throws -> ProcessTarget {
        let app = try XCTUnwrap(Catalog(f.p).apps.first { $0.url.path == url.path })
        return try ProcessTarget(app, policy: SafetyGuard(places: f.p))
    }

    func testWorkspaceQuitDifferentNamedHelpersAndSameNameNeighbour() async throws {
        let f = try fixture(), manager = AppProcessManager(f.p)
        let app = try f.app("Palette", "org.fixture." + UUID().uuidString)
        let main = app.child("Contents/MacOS/Palette")
        let ordinary = app.child("Contents/Library/LoginItems/TrayService")
        let stubborn = app.child("Contents/Helpers/Renderer")
        let sibling = app.child("Contents-Old/Renderer")
        for binary in [main, ordinary, stubborn, sibling] { try installExecutable(binary, in: f) }
        let gui = try await launch(main, hasWorkspaceSession ? "gui" : "term", in: f)
        let tray = try await launch(ordinary, "term", in: f).process
        let renderer = try await launch(stubborn, "ignore", in: f).process
        let unrelated = try await launch(sibling, "ignore", in: f).process
        if hasWorkspaceSession {
            try await waitFor("AppKit 软件未登记。") {
                NSWorkspace.shared.runningApplications.contains { $0.processIdentifier == gui.process.processIdentifier }
            }
            let registration = try XCTUnwrap(NSWorkspace.shared.runningApplications.first { $0.processIdentifier == gui.process.processIdentifier })
            XCTAssertEqual(registration.bundleURL.map(FS.workspaceBundle)?.path, app.path)
        }
        let owner = try target(app, in: f)
        XCTAssertTrue(owner.matches(executable: nil, workspaceID: owner.bundleID, workspaceURL: nil))
        XCTAssertTrue(owner.matches(executable: nil, workspaceID: nil, workspaceURL: app.child("Contents/Plugins/Other.app")))
        XCTAssertFalse(owner.matches(executable: sibling.path, workspaceID: owner.bundleID + "2", workspaceURL: app.parent.child("Palette.app2")))
        let live = try manager.activity(owner)
        XCTAssertEqual(live.restricted, 0)
        XCTAssertEqual(Set(live.processes.map(\.pid)), [gui.process.processIdentifier, tray.processIdentifier, renderer.processIdentifier])
        XCTAssertEqual(live.badge, "运行中 · 3 个进程")
        try await Task.detached { try manager.terminate(owner) }.value
        try await waitFor("模拟进程未全部退出。") { !gui.process.isRunning && !tray.isRunning && !renderer.isRunning }
        if hasWorkspaceSession {
            XCTAssertTrue(FS.regular(URL(fileURLWithPath: gui.marker.path + ".quit")), "主程序应收到 AppKit 的正常退出事件")
        } else {
            XCTAssertEqual(gui.process.terminationStatus, SIGTERM)
        }
        XCTAssertEqual(tray.terminationStatus, SIGTERM)
        XCTAssertEqual(renderer.terminationStatus, SIGKILL)
        XCTAssertTrue(unrelated.isRunning)
        XCTAssertEqual(try manager.activity(owner).count, 0)
    }

    func testProtectedRenamedAppAndProtectedEmbeddedProcessRefuseTermination() async throws {
        let f = try fixture(), manager = AppProcessManager(f.p)
        let app = try f.app("Palette"), owner = try target(app, in: f)
        let nested = app.child("Contents/Helpers/Utility.app")
        try f.plist(nested.child("Contents/Info.plist"), ["CFBundleIdentifier": SweepIdentity.bundleID + ".operations", "CFBundleName": "Utility"])
        let binary = nested.child("Contents/MacOS/Resident")
        try installExecutable(binary, in: f)
        let child = try await launch(binary, "ignore", in: f).process
        let live = try manager.activity(owner)
        XCTAssertEqual(live.count, 1); XCTAssertFalse(live.canStop)
        XCTAssertThrowsError(try manager.terminate(owner))
        let body = try XCTUnwrap(Scanner(f.p).candidate(app, .application))
        do {
            _ = try await f.actions().perform(Actions.preview(.uninstall(app), [body]), endingProcesses: true)
            XCTFail("保护的进程应阻止整次卸载")
        } catch { XCTAssertTrue(error.localizedDescription.contains("保护")) }
        XCTAssertTrue(FS.directory(app)); XCTAssertTrue(child.isRunning)

        try f.plist(app.child("Contents/Info.plist"), ["CFBundleIdentifier": owner.bundleID, "CFBundleDisplayName": "Sweep"])
        var forged = try XCTUnwrap(Catalog(f.p).apps.first)
        forged.lock = nil
        XCTAssertThrowsError(try ProcessTarget(forged, policy: manager.policy))
        XCTAssertThrowsError(try manager.terminate(owner))
        XCTAssertNil(try manager.activities(for: [forged])[app])
        let system = f.p.machine.child("System/Library/FakeService")
        XCTAssertNotNil(manager.policy.processLock(executable: system, bundleURL: nil, bundleID: nil))
        XCTAssertTrue(child.isRunning); XCTAssertTrue(try FS.children(f.p.trash).isEmpty)
    }

    func testAdministratorChecksEntireBatchPrivatePathBirthTimeAndRequester() async throws {
        let f = try fixture(), manager = AppProcessManager(f.p)
        let app = try f.app("Widget", "org.fixture.widget"), neighbour = try f.app("Widget 2", "org.fixture.neighbour")
        let first = app.child("Contents/Helpers/Worker"), second = neighbour.child("Contents/Helpers/Worker")
        try installExecutable(first, in: f); try installExecutable(second, in: f)
        let child = try await launch(first, "ignore", in: f).process
        let other = try await launch(second, "ignore", in: f).process
        let owner = try target(app, in: f)
        let own = try XCTUnwrap(manager.activity(owner).processes.first)
        let foreign = try XCTUnwrap(manager.activity(target(neighbour, in: f)).processes.first)
        let stale = AppProcess(pid: own.pid, path: own.path, seconds: own.seconds - 1, microseconds: own.microseconds, uid: own.uid)
        let wrongPID = AppProcess(pid: foreign.pid, path: own.path, seconds: foreign.seconds, microseconds: foreign.microseconds, uid: foreign.uid)
        let myself = AppProcess(pid: getpid(), path: own.path, seconds: own.seconds, microseconds: own.microseconds, uid: own.uid)
        for bad in [foreign, stale, wrongPID, myself] {
            XCTAssertThrowsError(try manager.terminateAuthorized(owner, members: [own, bad], requester: getpid()))
            XCTAssertTrue(child.isRunning); XCTAssertTrue(other.isRunning)
        }
        XCTAssertThrowsError(try manager.terminateAuthorized(owner, members: [own], requester: own.pid))
        // Exercise the same worker validation and signalling code at the fixture user's privilege level.
        try manager.terminateAuthorized(owner, members: [own], requester: getpid())
        try await waitFor("已核验的私有进程未退出。") { !child.isRunning }
        XCTAssertEqual(child.terminationStatus, SIGKILL); XCTAssertTrue(other.isRunning)
    }

    func testUninstallAsksBeforeMovingEvenWhenOnlyAHelperStartsAfterPreview() async throws {
        let f = try fixture()
        let app = try f.app("Canvas", "org.fixture.canvas")
        let binary = app.child("Contents/Helpers/MenuService")
        try installExecutable(binary, in: f)
        let cache = f.p.library.child("Caches/org.fixture.canvas"), prefs = f.p.library.child("Preferences/org.fixture.canvas.plist")
        try f.write(cache.child("sample")); try f.plist(prefs, ["keep": true])
        let catalog = Catalog(f.p), scanner = Scanner(f.p)
        let body = scanner.checkedEntry(app, .application)
        let selected = scanner.checkedEntry(cache, .residue(app, .caches), catalog: catalog)
        let plan = try Actions.preview(.uninstall(app), [body, selected], processTarget: target(app, in: f))
        let helper = try await launch(binary, "ignore", in: f).process
        do {
            _ = try await f.actions().perform(plan)
            XCTFail("普通的移入废纸篓确认不能授权结束进程")
        } catch let running as AppStillRunning { XCTAssertEqual(running.count, 1) }
        XCTAssertTrue(helper.isRunning); XCTAssertTrue(FS.directory(app)); XCTAssertTrue(FS.directory(cache))
        XCTAssertTrue(try FS.children(f.p.trash, hidden: true).isEmpty)
        let moved = try await f.actions().perform(plan, endingProcesses: true)
        XCTAssertTrue(moved.skipped.isEmpty)
        XCTAssertEqual(moved.files.map(\.source), [cache.path, app.path])
        XCTAssertEqual(try Storage(places: f.p).history().first?.bytes, plan.bytes)
        XCTAssertTrue(FS.regular(prefs))
        try await waitFor("卸载完成时辅助进程仍在运行。") { !helper.isRunning }
    }

    func testReadOnlyDetailAndUninstallKeepFixtureProcessAlive() async throws {
        let f = try fixture(), app = try f.app()
        let binary = app.child("Contents/Helpers/Panel")
        try installExecutable(binary, in: f)
        let fixtureApp = try XCTUnwrap(Catalog(f.p).apps.first)
        let helper = try await launch(binary, "ignore", in: f).process
        let desk = Desk(places: f.p, readOnly: true)
        do { try await desk.stopProcesses(for: fixtureApp); XCTFail("只读详情不能结束进程") } catch {}
        desk.panel = .app(fixtureApp)
        desk.preview(.uninstall(app), [Scanner(f.p).checkedEntry(app, .application)])
        guard case let .confirm(plan) = desk.panel else { return XCTFail("缺少确认清单") }
        desk.perform(plan, endingProcesses: true)
        XCTAssertFalse(desk.busy); XCTAssertTrue(helper.isRunning); XCTAssertTrue(FS.directory(app))
        XCTAssertTrue(try FS.children(f.p.trash, hidden: true).isEmpty)
    }

    func testPermissionDenialRequestsOnlyTheVerifiedPrivatePIDAndSupportsCancelling() async throws {
        let f = try fixture(), app = try f.app()
        let helper = app.child("Contents/Helpers/Tray")
        try installExecutable(helper, in: f)
        let child = try await launch(helper, "ignore", in: f).process
        let manager = AppProcessManager(f.p), owner = try target(app, in: f)
        let exact = try XCTUnwrap(manager.activity(owner).processes.first)
        let cancelled = try AppProcessManager(fixture: f.p, denySignalsTo: [exact.pid]) { target, members in
            XCTAssertEqual(target.url.path, app.path); XCTAssertEqual(members, [exact])
            throw NSError(domain: NSOSStatusErrorDomain, code: -128)
        }
        XCTAssertThrowsError(try cancelled.terminate(owner)) { XCTAssertTrue(Recycling.cancelled(Recycling.errors($0))) }
        XCTAssertTrue(child.isRunning); XCTAssertTrue(FS.directory(app))
        let approved = try AppProcessManager(fixture: f.p, denySignalsTo: [exact.pid]) { target, members in
            XCTAssertEqual(members, [exact])
            try manager.terminateAuthorized(target, members: members, requester: getpid())
        }
        try approved.terminate(owner)
        try await waitFor("授权模拟结束后私有进程仍存活。") { !child.isRunning }
        XCTAssertEqual(child.terminationStatus, SIGKILL)
    }

    func testWorkspaceExactIDMatchOutsideTheSelectedCopyCannotElevate() async throws {
        let f = try fixture(), id = "org.fixture." + UUID().uuidString
        let app = try f.app("Selected", id), copy = try f.app("SecondCopy", id)
        let binary = copy.child("Contents/MacOS/SecondCopy")
        try installExecutable(binary, in: f)
        let gui = try await launch(binary, hasWorkspaceSession ? "gui-stubborn" : "ignore", in: f)
        let childPID = gui.process.processIdentifier, owner = try target(app, in: f)
        if hasWorkspaceSession {
            try await waitFor("第二份软件未登记。") {
                NSWorkspace.shared.runningApplications.contains { $0.processIdentifier == childPID && $0.bundleIdentifier == id }
            }
        }
        let workspace = hasWorkspaceSession ? nil : [childPID: (id: id, url: copy)]
        let manager = try AppProcessManager(fixture: f.p, denySignalsTo: [childPID], workspace: workspace) { _, _ in
            XCTFail("单独匹配软件标识不能请求管理员结束包外进程。")
        }
        XCTAssertEqual(try manager.activity(owner).processes.map(\.pid), [childPID])
        do {
            try await Task.detached { try manager.terminate(owner) }.value
            XCTFail("软件包外的进程不能提权。")
        } catch { XCTAssertTrue(error.localizedDescription.contains("软件包外")) }
        XCTAssertTrue(gui.process.isRunning)
    }

    func testReplacementAtTheSameAppPathInvalidatesConsentBeforeStoppingAnything() async throws {
        let f = try fixture(), app = try f.app()
        let owner = try target(app, in: f)
        let plan = try Actions.preview(.uninstall(app), [Scanner(f.p).checkedEntry(app, .application)], processTarget: owner)
        try FileManager.default.moveItem(at: app, to: f.root.child("Original.app"))
        let replacement = try f.app(), binary = replacement.child("Contents/Helpers/Service")
        try installExecutable(binary, in: f)
        let child = try await launch(binary, "term", in: f).process
        XCTAssertThrowsError(try AppProcessManager(f.p).terminate(owner))
        do {
            _ = try await f.actions().perform(plan, endingProcesses: true)
            XCTFail("旧清单不能结束后来安装的软件")
        } catch { XCTAssertTrue(error.localizedDescription.contains("替换")) }
        XCTAssertTrue(child.isRunning); XCTAssertTrue(FS.directory(replacement))
        XCTAssertTrue(try FS.children(f.p.trash, hidden: true).isEmpty)
    }

    func testHelperRelaunchAfterFirstMoveStopsRemainingFilesAndKeepsHistory() async throws {
        let f = try fixture(), app = try f.app()
        let binary = app.child("Contents/Helpers/Resident")
        try installExecutable(binary, in: f)
        let first = f.p.library.child("Caches/com.example.palette"), second = f.p.library.child("Logs/com.example.palette")
        try f.dir(first); try f.dir(second)
        let scanner = Scanner(f.p), catalog = Catalog(f.p)
        let rows = [scanner.checkedEntry(first, .residue(app, .caches), catalog: catalog),
                    scanner.checkedEntry(second, .residue(app, .logs), catalog: catalog), scanner.checkedEntry(app, .application)]
        let plan = try Actions.preview(.uninstall(app), rows, processTarget: target(app, in: f))
        let replacement = try prepareChild(binary, "ignore", in: f).process
        let result = try await Task.detached {
            let actions = try Actions(fixture: f.p) { url in
                XCTAssertEqual(url.path, first.path)
                let dest = f.p.trash.child(url.leaf)
                try FileManager.default.moveItem(at: url, to: dest)
                try await MainActor.run { try replacement.run() }
                return dest
            }
            return try await actions.perform(plan)
        }.value
        XCTAssertEqual(result.files.map(\.source), [first.path])
        XCTAssertEqual(Set(result.skipped.map(\.url)), [second, app])
        XCTAssertTrue(FS.directory(app)); XCTAssertTrue(FS.directory(second))
        XCTAssertEqual(try Storage(places: f.p).history().first?.files.map(\.source), [first.path])
    }
}
