import SwiftUI
import AppKit

enum Job: Hashable {
    case health, apps, orphans, radar, agents, history
    var label: String {
        switch self {
        case .health: "正在体检"; case .apps: "正在读取应用列表"; case .orphans: "正在查找孤儿残留"
        case .radar: "正在查找大文件"; case .agents: "正在读取自启项"; case .history: "正在读取清理记录"
        }
    }
}
@MainActor
final class Desk: ObservableObject {
    let places: Places, readOnly: Bool
    let policy: SafetyGuard
    @Published var page: Page = .health
    @Published var report = Report()
    @Published var dates = ScanDates()
    @Published private(set) var started = false
    @Published private(set) var loadingSnapshot = true
    @Published var busy = false
    @Published var working: Set<Job> = []
    @Published private(set) var diskAccess: DiskAccess = .unknown
    @Published var notice: String?
    @Published var panel: Panel?
    @Published var healthChoice: Set<URL> = []
    @Published var orphanChoice: Set<URL> = []
    @Published var radarChoice: Set<URL> = []
    @Published var radar: RadarSnapshot?
    @Published var downloadsOnly = true
    @Published var threshold = 200
    @Published var orphanTab = false
    @Published var orphanLimits: Set<String> = []
    @Published var records: [HistoryRecord] = []
    @Published var muted: Bool
    @Published private(set) var appActivity: [URL: AppActivity] = [:]
    private let saves = DispatchQueue(label: SweepIdentity.bundleID + ".snapshots", qos: .utility)
    private var catalog: Catalog?
    private var visited: Set<Job> = []
    private var generation = 0
    private var reviewAppName: String?
    private var processRevision = 0
    init(places: Places = .local, readOnly: Bool = ProcessInfo.processInfo.arguments.contains("--read-only")) {
        self.places = places
        self.readOnly = readOnly
        policy = SafetyGuard(places: places)
        muted = UserDefaults.standard.bool(forKey: "SweepMuted")
        // Read-only acceptance can open one page in a separate instance without
        // directing automation clicks at a user's already running copy of Sweep.
        let args = CommandLine.arguments
        if readOnly, !places.simulated, let index = args.firstIndex(of: "--read-only"), index + 1 < args.count {
            let subject = args[index + 1]
            if subject == "agents" { page = .agents }
            if subject.hasSuffix(".app"), !subject.contains("/") { reviewAppName = subject; page = .apps }
        }
    }
    var completed: Bool { dates.health != nil }
    var radarDone: Bool { radar != nil }
    var radarRows: [Entry] { radar?.rows ?? [] }
    var radarLimits: Set<String> { radar?.limited ?? [] }
    var currentJob: Job {
        switch page {
        case .health: .health; case .apps: orphanTab ? .orphans : .apps
        case .radar: .radar; case .agents: .agents; case .history: .history
        }
    }
    func toggleSound() {
        muted.toggle()
        if !readOnly { UserDefaults.standard.set(muted, forKey: "SweepMuted") }
    }
    func start() {
        guard !started else { return }
        started = true
        refreshAccess()
        let places = places
        let restore = Task.detached(priority: .userInitiated) { Result { try Storage(places: places).snapshot() } }
        Task {
            let result = await restore.value
            switch result {
            case let .success(cache?):
                report.summary = cache.summary
                report.health = cache.health
                report.apps = cache.apps
                report.orphans = cache.orphans
                report.trashBytes = cache.trashBytes
                report.limited = cache.limited
                dates = cache.dates
                orphanLimits = cache.orphanLimits
                radar = cache.radar
                downloadsOnly = radar?.downloads ?? true
                threshold = radar?.threshold ?? 200
                resetHealthChoice()
                report.updateTotals()
            case .failure: notice = "上次扫描快照无法读取，可以点击「开始体检」重建。"
            case .success(nil): break
            }
            loadingSnapshot = false
            loadVisiblePage()
            if report.summary.totalBytes == 0 {
                let capacity = await Task.detached(priority: .utility) {
                    var s = DiskSummary()
                    Scanner.capacity(places, &s)
                    return s
                }.value
                report.summary.totalBytes = capacity.totalBytes
                report.summary.availableBytes = capacity.availableBytes
            }
        }
    }
    private var accessRequest = 0
    func refreshAccess() {
        accessRequest += 1
        let places = places, request = accessRequest
        Task {
            let reading = await Task.detached(priority: .utility) { DiskAccess.probe(places) }.value
            if request == accessRequest { diskAccess = reading }
        }
    }
    func sandboxAccessDenied() {
        accessRequest += 1
        diskAccess = .restricted
    }
    func go(_ page: Page) {
        self.page = page
        loadVisiblePage()
    }
    private func loadVisiblePage() {
        guard !loadingSnapshot, !busy else { return }
        switch currentJob {
        case .apps, .agents, .history:
            if !visited.contains(currentJob) { scan(currentJob) }
        default: break
        }
    }
    func refreshCurrent() { refreshAccess(); scan(currentJob) }
    func resetRadarScope() {
        radar = nil
        radarChoice = []
        scan(.radar)
    }
    private func resetHealthChoice() {
        healthChoice = Set(report.health.filter {
            guard case let .health(k) = $0.origin else { return false }
            return !k.review && $0.lock == nil
        }.map(\.url))
    }
    func scan(_ job: Job) {
        guard !loadingSnapshot, !busy, !working.contains(job) else { return }
        working.insert(job)
        visited.insert(job)
        let places = places, token = generation, scope = downloadsOnly, mb = threshold
        Task {
            defer { if generation == token { working.remove(job) } }
            switch job {
            case .health:
                let r = await Task.detached(priority: .userInitiated) { await ScanJobs.health(places) }.value
                guard token == generation else { return }
                let previous = report.summary
                report.health = r.health; report.limited = r.limited; report.trashBytes = r.trashBytes
                report.summary = r.summary
                if dates.apps != nil {
                    report.summary.appCount = previous.appCount
                    report.summary.unusedOver30DaysCount = previous.unusedOver30DaysCount
                }
                dates.health = Date()
                resetHealthChoice()
            case .apps:
                let live = await Task.detached(priority: .userInitiated) { Catalog(places) }.value
                guard token == generation else { return }
                catalog = live
                report.apps = live.apps
                report.summary.appCount = live.apps.count
                report.summary.unusedOver30DaysCount = live.apps.filter { (daysSince($0.lastUsed) ?? 0) > 30 }.count
                dates.apps = Date()
                if let name = reviewAppName {
                    reviewAppName = nil
                    if let app = live.apps.first(where: { $0.url.leaf == name }) { panel = .app(app) }
                }
            case .orphans:
                let found = await Task.detached(priority: .userInitiated) { await ScanJobs.orphans(places) }.value
                guard token == generation else { return }
                report.orphans = found.rows; orphanLimits = found.limited; dates.orphans = Date()
                orphanChoice = []
            case .radar:
                let (found, capacity) = await Task.detached(priority: .userInitiated) {
                    let rows = await ScanJobs.radar(places, downloads: scope, minimum: Int64(mb) * 1_000_000)
                    var disk = DiskSummary()
                    Scanner.capacity(places, &disk)
                    return (rows, disk)
                }.value
                guard token == generation else { return }
                report.summary.totalBytes = capacity.totalBytes; report.summary.availableBytes = capacity.availableBytes
                radar = RadarSnapshot(rows: found.rows, limited: found.limited, downloads: scope, threshold: mb, at: Date())
                radarChoice = []
            case .agents:
                let rows = await Task.detached { AgentService(places).list() }.value
                if token == generation { report.agents = rows }
                return
            case .history:
                let result = await Task.detached { Result { try Storage(places: places).history() } }.value
                guard token == generation else { return }
                do { records = try result.get() } catch { notice = "清理记录暂时无法读取。" }
                return
            }
            persist()
        }
    }
    private func persist() {
        guard !readOnly else { return }
        report.summary.updatedAt = Date()
        let cache = ScanSnapshot(places: places, report: report, dates: dates, radar: radar, orphanLimits: orphanLimits)
        let storage = Storage(places: places)
        saves.async {
            do {
                try storage.snapshot(cache)
                if cache.summary.totalBytes > 0 { try storage.summary(cache.summary) }
            }
            catch { Task { @MainActor in self.notice = "扫描结果已显示，本地快照或磁盘摘要未能保存。" } }
        }
    }
    func catalogFor(_ app: AppInfo) async -> Catalog {
        if let catalog, catalog.apps.contains(where: { $0.url.key == app.url.key }) { return catalog }
        let places = places
        return await Task.detached { Catalog(places, usage: false, including: app.url) }.value
    }
    func drop(_ url: URL) {
        let policy = policy
        Task {
            let app = await Task.detached { Catalog.dropped(url, policy: policy) }.value
            guard let app else { notice = "请拖入本机的 .app 软件。受保护的位置、外接盘和替身会自动跳过。"; return }
            panel = .app(app)
        }
    }
    func remember(_ app: AppInfo) {
        if let i = report.apps.firstIndex(where: { $0.url.key == app.url.key }) { report.apps[i] = app }
    }
    func watchProcesses(for apps: [AppInfo]) async {
        guard !apps.isEmpty else { return }
        let manager = AppProcessManager(places)
        while !Task.isCancelled {
            let revision = processRevision
            let reading = await Task.detached(priority: .utility) { try? manager.activities(for: apps) }.value
            guard !Task.isCancelled else { return }
            if !busy && revision == processRevision {
                var states = appActivity
                for app in apps { states[app.url] = reading?[app.url] }
                if appActivity != states { appActivity = states }
            }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }
    func stopProcesses(for app: AppInfo) async throws {
        guard !busy, !readOnly else { throw Issue("当前无法结束进程。") }
        busy = true
        defer { processRevision += 1; busy = false }
        let manager = AppProcessManager(places)
        do {
            try await Task.detached(priority: .userInitiated) {
                try manager.terminate(ProcessTarget(app, policy: manager.policy))
            }.value
        } catch {
            let states = await Task.detached { try? manager.activities(for: [app]) }.value
            appActivity[app.url] = states?[app.url]
            throw error
        }
        appActivity[app.url] = nil
        if !muted { NSSound(named: "Glass")?.play() }
    }
    func preview(_ intent: Intent, _ entries: [Entry]) {
        guard !busy else { return }
        do {
            if let refused = entries.first(where: { !policy.canSelect($0) }) {
                throw Issue("“" + refused.url.leaf + "”暂不可操作（" + (refused.lock ?? ItemRestriction.core) + "）。")
            }
            var target: ProcessTarget?
            if case let .uninstall(owner) = intent {
                guard case let .app(app) = panel, app.url.path == owner.path else { throw Issue("请重新打开软件详情。") }
                target = try ProcessTarget(app, policy: policy)
            }
            panel = .confirm(try Actions.preview(intent, entries, processTarget: target))
        }
        catch { notice = error.localizedDescription }
    }
    private func invalidateWork() {
        visited.subtract(working)
        generation += 1
        working = []
    }
    func perform(_ preview: Preview, endingProcesses: Bool = false) {
        guard !busy, !readOnly, case let .confirm(current) = panel, current.id == preview.id else { return }
        busy = true
        panel = .progress(endingProcesses ? "正在结束关联进程，退出后将移入废纸篓…" : "正在核验清单并移入废纸篓…")
        invalidateWork()
        let places = places
        Task {
            do {
                let result = try await Task.detached { try await Actions(places).perform(preview, endingProcesses: endingProcesses) }.value
                if result.count > 0 {
                    if !muted { NSSound(named: "Glass")?.play() }
                    let moved = result.files.map { URL(fileURLWithPath: $0.source) }
                    func affected(_ url: URL) -> Bool { moved.contains { url.within($0) || $0.within(url) } }
                    report.health.removeAll { affected($0.url) }
                    report.orphans.removeAll { affected($0.url) }
                    radar?.rows.removeAll { affected($0.url) }
                    report.apps.removeAll { affected($0.url) }
                    appActivity = appActivity.filter { !affected($0.key) }
                    processRevision += 1
                    for i in report.apps.indices { report.apps[i].files.removeAll { affected($0.url) } }
                    healthChoice = healthChoice.filter { !affected($0) }
                    radarChoice = radarChoice.filter { !affected($0) }
                    orphanChoice = orphanChoice.filter { !affected($0) }
                    if dates.apps != nil {
                        report.summary.appCount = report.apps.count
                        report.summary.unusedOver30DaysCount = report.apps.filter { (daysSince($0.lastUsed) ?? 0) > 30 }.count
                    }
                    if report.trashBytes != nil { report.trashBytes? += result.bytes }
                    report.updateTotals()
                    catalog = nil; visited.subtract([.apps, .agents, .history])
                    persist()
                }
                busy = false; panel = .result(result)
                if page == .history || page == .apps { loadVisiblePage() }
            } catch is AppStillRunning where preview.processTarget != nil {
                // The app launched after the ordinary Trash confirmation. Ask for
                // process consent against the very same file selection.
                busy = false; panel = .confirm(preview)
            } catch {
                busy = false
                panel = .result(Outcome(skipped: preview.entries.map { SkippedFile(url: $0.url, reason: Recycling.guidance(error)) }))
            }
        }
    }
    func toggle(_ row: AgentItem) {
        guard !busy, !readOnly else { return }
        busy = true; panel = .progress(row.disabled ? "正在恢复自启项…" : "正在备份并停用自启项…")
        let places = places
        Task {
            let message = await Task.detached {
                do { return try AgentService(places).toggle(row) }
                catch { return error.localizedDescription }
            }.value
            busy = false; panel = nil; notice = message; scan(.agents)
        }
    }
}
