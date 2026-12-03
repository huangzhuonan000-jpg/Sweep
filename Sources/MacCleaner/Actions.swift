import AppKit

enum Intent: Equatable, Codable, Sendable {
    case health, cache(URL), uninstall(URL), orphans, radar
    var title: String {
        switch self {
        case .health: "体检清理"; case .cache: "仅清软件缓存"; case .uninstall: "卸载软件与所选残留"
        case .orphans: "清理疑似孤儿残留"; case .radar: "清理所选大文件"
        }
    }
}
struct Preview: Identifiable, Sendable {
    let id = UUID()
    let intent: Intent
    let entries: [Entry]
    let processTarget: ProcessTarget?
    var bytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
}
struct SkippedFile: Identifiable, Sendable {
    let url: URL, reason: String
    var id: URL { url }
}
struct Outcome: Identifiable, Sendable {
    let id = UUID()
    var files: [HistoryFile] = [], skipped: [SkippedFile] = []
    var historyNotice: String?
    var application: URL?
    var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var count: Int { files.count }
    var problem: String? { skipped.isEmpty ? nil : skipped.map { "“\($0.url.leaf)” \($0.reason)" }.joined(separator: "\n") }
}

struct Actions {
    typealias Mover = (URL) async throws -> URL
    let places: Places
    private typealias Transport = (PinnedItem) async throws -> URL
    private let trash: Transport, finder: Transport
    private let administrator: (PinnedItem, Entry, Intent) async throws -> URL
    init(_ places: Places = .local) {
        self.places = places
        self.trash = { url in
            guard !places.simulated else { throw Issue("请使用模拟废纸篓。") }
            return try await Recycling.workspace(url)
        }
        self.finder = { url in
            guard !places.simulated else { throw Issue("模拟文件不能调用访达。") }
            return try Recycling.finder(url)
        }
        self.administrator = { pin, item, intent in
            guard !places.simulated else { throw Issue("模拟目录不能申请管理员权限。") }
            let path = try AdminAuthorization.run(.trash(pin, item, intent), prompt: "Sweep 要将“" + item.url.leaf + "”移入你的废纸篓")
            return URL(fileURLWithPath: path)
        }
    }
    #if DEBUG
    init(fixture: Places, finder: Mover? = nil, administrator: Mover? = nil, mover: @escaping Mover) throws {
        guard fixture.simulated else { throw Issue("需要模拟目录。") }
        self.places = fixture
        func sandbox(_ move: @escaping Mover) -> Transport {
            { reference in
                guard let url = reference.current, url.within(fixture.machine), FS.physical(url) else { throw Issue("超出测试边界。") }
                let result = try await move(url)
                guard result.parent.key == fixture.trash.key else { throw Issue("模拟废纸篓路径异常。") }
                return result
            }
        }
        trash = sandbox(mover)
        self.finder = sandbox(finder ?? { _ in throw Issue("模拟访达未获授权。") })
        let admin = sandbox(administrator ?? { _ in throw Issue("模拟管理员未获授权。") })
        self.administrator = { pin, _, _ in try await admin(pin) }
    }
    #endif
    static func preview(_ intent: Intent, _ entries: [Entry], processTarget: ProcessTarget? = nil) throws -> Preview {
        guard !entries.isEmpty, entries.allSatisfy({ $0.lock == nil }) else { throw Issue("请先选择可操作的项目。") }
        let ordered = entries.sorted { $0.url.key < $1.url.key }
        let paths = Set(ordered.map { $0.url.key })
        guard paths.count == ordered.count, !ordered.contains(where: { e in
            var parent = e.url.parent
            while parent.path.count > 1 {
                if paths.contains(parent.key) { return true }
                parent = parent.parent
            }
            return false
        }) else { throw Issue("清单里有重复或重叠的项目，请刷新。") }
        if case let .uninstall(owner) = intent {
            guard entries.contains(where: { $0.origin == .application && $0.url.key == owner.key }) else { throw Issue("卸载清单缺少软件本体。") }
        }
        return Preview(intent: intent, entries: ordered, processTarget: processTarget)
    }
    func verify(_ e: Entry, intent: Intent, catalog: Catalog) throws {
        let scanner = Scanner(places), g = scanner.policy, u = e.url
        let refusal = Issue("“\(u.leaf)”的归属、内容或使用状态已变化，已跳过。请重新扫描。")
        guard e.lock == nil, !g.blocked(u, web: e.origin == .health(.browser)), g.sameDisk(u),
              (try? u.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false else { throw refusal }
        func available(_ owner: URL) throws -> Bool {
            guard let a = catalog.apps.first(where: { $0.url.key == owner.key }), a.lock == nil,
                  g.applicationLock(owner, expectedID: a.bundleID) == nil else { return false }
            let activity = try AppProcessManager(places).activity(ProcessTarget(a, policy: g))
            try activity.checkProtection()
            if activity.count > 0 { throw AppStillRunning(name: a.name, count: activity.count) }
            return true
        }
        switch (intent, e.origin) {
        case let (.health, .health(kind)):
            guard scanner.healthKind(u) == kind, kind != .browser || !scanner.browserBusy(u) else { throw refusal }
            guard kind == .browser || !catalog.protectedOwner(of: u) else { throw refusal }
        case let (.uninstall(owner), .application):
            guard u.key == owner.key, try available(owner) else { throw refusal }
        case let (.cache(owner), .residue(ref, shelf)), let (.uninstall(owner), .residue(ref, shelf)):
            guard owner.key == ref.key, try available(owner), intent != .cache(owner) || shelf.cacheOnly else { throw refusal }
        case let (.orphans, .orphan(shelf)):
            guard scanner.acceptableShelfItem(u, shelf), catalog.orphan(u, shelf) else { throw refusal }
        case let (.radar, .radar(kind)):
            guard g.mayReadRadar(u), FS.regular(u), let st = FS.info(u), st.st_size >= 100_000_000,
                  kind == RadarType.classify(u) else { throw refusal }
            guard g.plainBranch(u, within: places.home) else { throw refusal }
        default: throw refusal
        }
        let current = scanner.checkedEntry(u, e.origin, catalog: catalog)
        guard current.lock == nil, current.seal == e.seal, current.bytes == e.bytes else { throw refusal }
    }
    func perform(_ preview: Preview, endingProcesses: Bool = false) async throws -> Outcome {
        guard places.simulated || !ProcessInfo.processInfo.arguments.contains("--read-only") else { throw Issue("当前为只读查看。") }
        _ = try Self.preview(preview.intent, preview.entries)
        let store = Storage(places: places)
        let owner: URL?
        switch preview.intent {
        case let .uninstall(url), let .cache(url): owner = url
        default: owner = nil
        }
        return try await store.exclusiveAsync {
            var records = try store.history(), batch = HistoryRecord(title: preview.intent.title), result = Outcome()
            if case let .uninstall(app) = preview.intent { result.application = app }
            func liveCatalog() -> Catalog {
                let catalog = Catalog(places, forAction: true, including: owner)
                if let owner, preview.entries.contains(where: { $0.origin == .residue(owner, .groups) }) {
                    return catalog.checkingGroups(for: owner)
                }
                return catalog
            }
            var catalog = liveCatalog()
            let processes = AppProcessManager(places)
            var uninstallTarget: ProcessTarget?
            if case let .uninstall(url) = preview.intent {
                guard let app = catalog.apps.first(where: { $0.url.path == url.path }), app.lock == nil else {
                    throw Issue("软件归属已变化或受到保护。")
                }
                let target = try preview.processTarget ?? ProcessTarget(app, policy: processes.policy)
                guard target.url.path == url.path, target.bundleID == app.bundleID else { throw Issue("确认清单与软件身份不符。") }
                let state = try processes.activity(target)
                try state.checkProtection()
                uninstallTarget = target
                if state.count > 0 {
                    guard endingProcesses else { throw AppStillRunning(name: app.name, count: state.count) }
                    let body = Scanner(places).checkedEntry(url, .application)
                    guard body.lock == nil, preview.entries.contains(body) else { throw Issue("软件本体已变化，请重新确认清单。") }
                    try processes.terminate(target)
                }
            }
            // Moving the bundle last keeps ownership independently verifiable for every residue.
            let entries = preview.entries.filter { $0.origin != .application } + preview.entries.filter { $0.origin == .application }
            func check(_ e: Entry) throws {
                try uninstallTarget?.validate(processes.policy)
                if preview.intent != .radar && !catalog.unchanged() { catalog = liveCatalog() }
                if let owner {
                    guard let app = catalog.apps.first(where: { $0.url.key == owner.key }), app.lock == nil,
                          SafetyGuard(places: places).sameDisk(owner) else { throw Issue("软件归属已变化或受到保护。") }
                    if e.origin != .application, Scanner(places).candidate(owner, .application) == nil {
                        throw Issue("软件本体未通过安全核验，请重新扫描。")
                    }
                }
                try verify(e, intent: preview.intent, catalog: catalog)
            }
            func checkpoint() throws {
                let active = batch.pending != nil || !batch.files.isEmpty
                try store.save(active ? [batch] + records : records)
            }
            func journalFailure(from position: Int) -> Outcome {
                result.historyNotice = "本地记录暂时无法保存，请在废纸篓核对已移入的项目。"
                for item in entries.dropFirst(position) {
                    result.skipped.append(SkippedFile(url: item.url, reason: "未能保存还原记录，已保留原件。"))
                }
                return result
            }
            func interrupted(_ running: AppStillRunning, from index: Int) throws -> Outcome {
                if case .uninstall = preview.intent, result.count == 0, !endingProcesses { throw running }
                for item in entries.dropFirst(index) {
                    result.skipped.append(SkippedFile(url: item.url, reason: running.localizedDescription))
                }
                return result
            }
            for (index, e) in entries.enumerated() {
                let reference: PinnedItem, pending: PendingFile
                do {
                    try check(e)
                    guard let stat = FS.info(e.url), let pin = PinnedItem(e.url) else { throw Issue("系统无法锁定所选文件。") }
                    reference = pin
                    pending = PendingFile(source: e.url.path, bytes: e.bytes, inode: stat.st_ino, device: stat.st_dev)
                } catch let running as AppStillRunning {
                    return try interrupted(running, from: index)
                } catch {
                    result.skipped.append(SkippedFile(url: e.url, reason: Recycling.guidance(error)))
                    continue
                }
                func validateMove() throws {
                    try check(e)
                    guard let live = reference.current, live.key == e.url.key,
                          FS.physical(live), pending.matches(live) else { throw Issue("文件已移动或被替换，请重新扫描。") }
                }
                batch.pending = pending
                do { try checkpoint() } catch { return journalFailure(from: index) }
                do {
                    try validateMove()
                    let destination: URL
                    do { destination = try await trash(reference) }
                    catch {
                        guard Recycling.shouldAskFinder(error, entry: e, places: places) else { throw error }
                        try validateMove()
                        do { destination = try await finder(reference) }
                        catch {
                            guard Recycling.shouldAskAdministrator(error, entry: e, places: places) else { throw error }
                            try validateMove()
                            destination = try await administrator(reference, e, preview.intent)
                        }
                    }
                    guard destination.parent.path == places.trash.path,
                          FS.info(destination) == nil || pending.matches(destination), !pending.matches(e.url) else { throw Issue("请在废纸篓核对这项文件的位置。") }
                    let file = HistoryFile(source: e.url.path, destination: destination.path, bytes: e.bytes)
                    batch.files.append(file)
                    result.files.append(file)
                    batch.pending = nil
                } catch let running as AppStillRunning {
                    batch.pending = nil
                    do { try checkpoint() } catch { return journalFailure(from: index) }
                    return try interrupted(running, from: index)
                } catch {
                    if pending.matches(e.url) {
                        batch.pending = nil
                        // The app can launch between the last check and Finder's move.
                        if Recycling.busy(Recycling.errors(error)), let target = uninstallTarget,
                           let state = try? processes.activity(target), state.count > 0 {
                            do { try checkpoint() } catch { return journalFailure(from: index) }
                            return try interrupted(AppStillRunning(name: target.name, count: state.count), from: index)
                        }
                        result.skipped.append(SkippedFile(url: e.url, reason: Recycling.guidance(error)))
                    } else if let found = reference.current.flatMap({ $0.parent.path == places.trash.path ? $0 : nil })
                                ?? (try? FS.children(places.trash, hidden: true))?.first(where: pending.matches) {
                        let file = HistoryFile(source: e.url.path, destination: found.path, bytes: e.bytes)
                        batch.files.append(file)
                        result.files.append(file)
                        batch.pending = nil
                    } else {
                        // Keep the unresolved inode in the journal while processing later items.
                        records.insert(batch, at: 0)
                        batch = HistoryRecord(title: preview.intent.title)
                        result.skipped.append(SkippedFile(url: e.url, reason: "位置已变化，请按清理记录核对原处和废纸篓。"))
                    }
                }
                do { try checkpoint() } catch { return journalFailure(from: index + 1) }
            }
            return result
        }
    }
}
