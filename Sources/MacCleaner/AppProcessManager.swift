import AppKit
import Darwin
import DiskWalk

struct ProcessTarget: Hashable, Codable, Sendable {
    let url: URL, bundleID: String, name: String
    let device: dev_t, inode: ino_t

    init(_ app: AppInfo, policy: SafetyGuard) throws {
        guard app.lock == nil, let stat = policy.processTargetInfo(app.url, expectedID: app.bundleID) else {
            throw Issue("这款软件受到保护或无法核实归属。")
        }
        url = app.url; bundleID = app.bundleID; name = app.name
        device = stat.st_dev; inode = stat.st_ino
    }

    func validate(_ policy: SafetyGuard) throws {
        guard let stat = policy.processTargetInfo(url, expectedID: bundleID),
              stat.st_dev == device, stat.st_ino == inode else { throw Issue("软件已被替换或受到保护，请重新打开详情。") }
    }

    func ownsExecutable(_ path: String) -> Bool { path.hasPrefix(url.path + "/Contents/") }

    func matches(executable: String?, workspaceID: String?, workspaceURL: URL?) -> Bool {
        if let executable, ownsExecutable(executable) { return true }
        if workspaceID == bundleID { return true }
        guard let path = workspaceURL?.path else { return false }
        return path == url.path || path.hasPrefix(url.path + "/")
    }
}

struct AppProcess: Hashable, Codable, Sendable {
    let pid: pid_t, path: String, seconds: Int64, microseconds: Int32, uid: uid_t
    fileprivate var stamp: MCProcessStamp { MCProcessStamp(seconds: seconds, microseconds: microseconds, uid: uid) }

    fileprivate func stillRunning() -> Bool {
        var current = MCProcessStamp()
        return mc_process_stamp(pid, &current) == 0 && current.seconds == seconds
            && current.microseconds == microseconds && current.uid == uid
    }
}

struct AppActivity: Equatable, Sendable {
    var processes: [AppProcess] = []
    var restricted = 0
    var count: Int { processes.count + restricted }
    var canStop: Bool { count > 0 && restricted == 0 }
    var badge: String { count == 1 ? "运行中" : "运行中 · \(count) 个进程" }
    func checkProtection() throws {
        if restricted > 0 { throw Issue("有 \(restricted) 个关联进程受到保护或无法核实身份，请先从软件中退出。") }
    }
}

struct AppStillRunning: LocalizedError {
    let name: String, count: Int
    var errorDescription: String? { "“\(name)”正在运行（共 \(count) 个进程），请先结束进程。" }
}

struct AppProcessManager: Sendable {
    let policy: SafetyGuard
    private let sendSignal: @Sendable (AppProcess, Int32) -> Int32
    private let authorize: @Sendable (ProcessTarget, [AppProcess]) throws -> Void
    private let workspaceFixture: [pid_t: Registration]?

    private static func deliver(_ member: AppProcess, _ signal: Int32) -> Int32 {
        mc_signal_instance(member.pid, member.stamp, member.path, signal)
    }

    init(_ places: Places) {
        policy = SafetyGuard(places: places)
        sendSignal = Self.deliver
        workspaceFixture = nil
        authorize = { target, members in
            guard !places.simulated else { throw Issue("模拟目录不能申请管理员权限。") }
            let prompt = "“\(target.name)”有 \(members.count) 个私有进程需要管理员权限才能结束"
            _ = try AdminAuthorization.run(.terminateProcesses(target, members, requester: getpid()), prompt: prompt)
        }
    }

    #if DEBUG
    init(fixture: Places, denySignalsTo denied: Set<pid_t>,
         workspace: [pid_t: (id: String, url: URL)]? = nil,
         authorize: @escaping @Sendable (ProcessTarget, [AppProcess]) throws -> Void) throws {
        guard fixture.simulated else { throw Issue("需要模拟目录。") }
        policy = SafetyGuard(places: fixture)
        sendSignal = { member, sig in denied.contains(member.pid) ? EPERM : Self.deliver(member, sig) }
        self.authorize = authorize
        workspaceFixture = workspace?.mapValues { Registration(app: nil, id: $0.id, url: $0.url) }
    }
    #endif

    private struct Registration: Sendable {
        let app: NSRunningApplication?
        let id: String?, url: URL?
    }

    private func registrations() -> [pid_t: Registration] {
        if let workspaceFixture { return workspaceFixture }
        var result: [pid_t: Registration] = [:]
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier > 0 && !app.isTerminated {
            result[app.processIdentifier] = Registration(app: app, id: app.bundleIdentifier, url: app.bundleURL.map(FS.workspaceBundle))
        }
        return result
    }

    private func registration(_ pid: pid_t) -> Registration? {
        if let workspaceFixture { return workspaceFixture[pid] }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid && !$0.isTerminated }) else { return nil }
        return Registration(app: app, id: app.bundleIdentifier, url: app.bundleURL.map(FS.workspaceBundle))
    }

    private func allPIDs() throws -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { throw Issue("无法读取进程列表，请稍后再试。") }
        var capacity = Int(estimate) + 64
        while true {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            guard count > 0 else { throw Issue("无法核实运行状态，请稍后再试。") }
            if count < capacity { return Array(pids.prefix(Int(count))) }
            capacity *= 2
        }
    }

    private func executable(_ pid: pid_t, buffer: inout [CChar]) -> String? {
        buffer.withUnsafeMutableBufferPointer { storage in
            guard proc_pidpath(pid, storage.baseAddress, UInt32(storage.count)) > 0,
                  let address = storage.baseAddress else { return nil }
            return String(validatingCString: address)
        }
    }

    // One kernel enumeration serves the entire visible application list. Only
    // matching processes need their identity or enclosing bundle read from disk.
    func activities(for apps: [AppInfo]) throws -> [URL: AppActivity] {
        try scan(apps.compactMap { try? ProcessTarget($0, policy: policy) })
    }

    func activity(_ target: ProcessTarget) throws -> AppActivity {
        try target.validate(policy)
        return try scan([target])[target.url] ?? AppActivity()
    }

    private func scan(_ targets: [ProcessTarget]) throws -> [URL: AppActivity] {
        guard !targets.isEmpty else { return [:] }
        let byID = Dictionary(grouping: targets, by: \.bundleID)
        let byPath = Dictionary(targets.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        func enclosingTarget(_ path: String?) -> ProcessTarget? {
            guard let path else { return nil }
            var parent = path[...]
            while let slash = parent.lastIndex(of: "/") {
                if let target = byPath[String(parent)] { return target }
                parent = parent[..<slash]
            }
            return nil
        }
        let registered = registrations()
        var result: [URL: AppActivity] = [:]
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in Set(try allPIDs()).union(registered.keys).sorted() where pid > 0 {
            let path = executable(pid, buffer: &buffer), entry = registered[pid]
            var candidates = Set(entry?.id.flatMap { byID[$0] } ?? [])
            if let bundle = enclosingTarget(entry?.url?.path) { candidates.insert(bundle) }
            if let path, path.contains("/Contents/"), let bundle = enclosingTarget(path) { candidates.insert(bundle) }
            for target in candidates where target.matches(executable: path, workspaceID: entry?.id, workspaceURL: entry?.url) {
                var stamp = MCProcessStamp()
                let status = mc_process_stamp(pid, &stamp)
                if status == ESRCH { continue }
                guard status == 0, pid != getpid(), let path, path.hasPrefix("/"),
                      policy.processLock(executable: URL(fileURLWithPath: path), bundleURL: entry?.url, bundleID: entry?.id) == nil else {
                    result[target.url, default: AppActivity()].restricted += 1
                    continue
                }
                let member = AppProcess(pid: pid, path: path, seconds: stamp.seconds, microseconds: stamp.microseconds, uid: stamp.uid)
                result[target.url, default: AppActivity()].processes.append(member)
            }
        }
        return result
    }

    // A live registration can establish ownership by exact bundle ID. Elevation
    // additionally requires the kernel executable to be inside the selected bundle.
    private func check(_ member: AppProcess, target: ProcessTarget, registration: Registration?, privateOnly: Bool) throws -> Bool {
        try target.validate(policy)
        guard member.pid > 1, member.pid != getpid(), !privateOnly || target.ownsExecutable(member.path) else {
            throw Issue("该进程不属于可结束的私有进程。")
        }
        var current = MCProcessStamp()
        let status = mc_process_stamp(member.pid, &current)
        if status == ESRCH { return false }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard status == 0, current.seconds == member.seconds, current.microseconds == member.microseconds,
              current.uid == member.uid, executable(member.pid, buffer: &buffer) == member.path,
              target.matches(executable: member.path, workspaceID: registration?.id, workspaceURL: registration?.url),
              policy.processLock(executable: URL(fileURLWithPath: member.path), bundleURL: registration?.url, bundleID: registration?.id) == nil else {
            throw Issue("进程身份、路径或保护状态已变化，请刷新后再试。")
        }
        return true
    }

    private func signal(_ sig: Int32, to member: AppProcess, target: ProcessTarget, privateOnly: Bool) throws -> Int32 {
        guard try check(member, target: target, registration: registration(member.pid), privateOnly: privateOnly) else { return 0 }
        let code = sendSignal(member, sig)
        switch code {
        case 0, ESRCH: return 0
        case EPERM, EACCES: return code
        default: throw Issue("系统未能结束已核验的进程（\(code)），请刷新运行状态。")
        }
    }

    // Runs on the background operation thread (or in the separate administrator worker).
    @discardableResult
    private func poll(for seconds: TimeInterval, until finished: () throws -> Bool) rethrows -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while try !finished() {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return false }
            Thread.sleep(forTimeInterval: min(0.05, left))
        }
        return true
    }

    private func wait(_ members: [AppProcess], for seconds: TimeInterval) {
        poll(for: seconds) { !members.contains(where: { $0.stillRunning() }) }
    }

    func terminate(_ target: ProcessTarget) throws {
        guard !CommandLine.arguments.contains("--read-only"), geteuid() != 0 else { throw Issue("当前模式仅支持查看运行状态。") }
        let initial = try activity(target)
        try initial.checkProtection()
        guard initial.count > 0 else { return }

        var polite: [AppProcess] = []
        for member in initial.processes where member.uid == getuid() {
            if let reg = registration(member.pid), try check(member, target: target, registration: reg, privateOnly: false),
               reg.app?.terminate() == true { polite.append(member) }
        }
        wait(polite, for: 1.2)

        let active = try activity(target)
        try active.checkProtection()
        var denied: [AppProcess] = [], signalled: [AppProcess] = []
        for member in active.processes {
            if member.uid != getuid() { denied.append(member); continue }
            if try signal(SIGTERM, to: member, target: target, privateOnly: false) == 0 { signalled.append(member) }
            else { denied.append(member) }
        }
        wait(signalled, for: 0.5)
        for member in signalled where member.stillRunning() {
            if try signal(SIGKILL, to: member, target: target, privateOnly: false) != 0 { denied.append(member) }
        }

        denied = denied.filter { $0.stillRunning() }
        if !denied.isEmpty {
            guard denied.allSatisfy({ target.ownsExecutable($0.path) }) else { throw Issue("需要权限的进程位于软件包外，请从该软件退出。") }
            try authorize(target, denied)
        }
        var remaining = 0
        let stopped = try poll(for: 2) {
            let state = try activity(target)
            try state.checkProtection()
            remaining = state.count
            return remaining == 0
        }
        if !stopped {
            throw Issue("“\(target.name)”仍有 \(remaining) 个进程在运行，可能已被后台服务重新启动。")
        }
    }

    func terminateAuthorized(_ target: ProcessTarget, members: [AppProcess], requester: pid_t) throws {
        guard !CommandLine.arguments.contains("--read-only"), geteuid() == 0 || policy.places.simulated,
              !members.isEmpty, Set(members.map(\.pid)).count == members.count else { throw Issue("无效的进程授权请求。") }
        // Validate the whole approved batch before the first signal, then validate again per signal.
        for member in members {
            guard member.pid != requester else { throw Issue("Sweep 的进程受到保护。") }
            _ = try check(member, target: target, registration: registration(member.pid), privateOnly: true)
        }
        func deliver(_ sig: Int32, _ member: AppProcess) throws {
            if try signal(sig, to: member, target: target, privateOnly: true) != 0 {
                throw Issue("macOS 拒绝结束这个私有进程，请从软件中退出。")
            }
        }
        for member in members { try deliver(SIGTERM, member) }
        wait(members, for: 0.5)
        for member in members where member.stillRunning() { try deliver(SIGKILL, member) }
    }
}
