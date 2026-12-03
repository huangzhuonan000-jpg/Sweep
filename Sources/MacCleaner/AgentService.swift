import Foundation
import Darwin
import DiskWalk

enum LaunchAction { case loaded, unload, load }

struct AgentService {
    let places: Places
    private let uid: uid_t
    private let control: (LaunchAction, String, URL) throws -> Bool

    init(_ places: Places = .local, uid: uid_t = getuid()) {
        self.places = places
        self.uid = uid
        self.control = { action, label, url in
            guard !places.simulated, let (scope, _) = AgentScope.location(url, places) else {
                throw Issue("模拟目录不能调用系统自启服务。")
            }
            return try Self.launch(action, label: label, origin: scope.root(places).child(url.leaf), domain: scope.domain(uid: uid))
        }
    }
    #if DEBUG
    init(fixture: Places, control: @escaping (LaunchAction, String, URL) throws -> Bool) throws {
        guard fixture.simulated else { throw Issue("需要模拟目录。") }
        self.places = fixture; self.uid = getuid(); self.control = control
    }
    #endif

    private static func launch(_ action: LaunchAction, label: String, origin: URL, domain: String) throws -> Bool {
        func run(_ args: [String], capture: Bool = false) throws -> (Int32, String) {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = args
            p.standardOutput = capture ? pipe : FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            let output = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: output, as: UTF8.self))
        }
        let (status, details) = try run(["print", domain + "/" + label], capture: true)
        let registered = status == 0
        guard registered || [3, 113].contains(status) else { throw Issue("系统暂时无法核验服务状态，请刷新列表。") }
        let isOurs: Bool
        if registered {
            // Use only launchctl's top-level configuration path. A nested environment
            // value or a sibling domain's matching label cannot authorize a bootout.
            guard let path = details.components(separatedBy: "\n").first(where: { $0.hasPrefix("\tpath = ") }) else {
                throw Issue("无法核实运行中服务的配置来源。")
            }
            isOurs = String(path.dropFirst("\tpath = ".count)) == origin.path
        } else { isOurs = false }
        switch action {
        case .loaded: return isOurs
        case .unload:
            guard isOurs else { return false }
            guard try run(["bootout", domain, origin.path]).0 == 0 else { throw Issue("系统未能停用服务，已保留原配置。") }
        case .load:
            if registered { return isOurs }
            guard try run(["bootstrap", domain, origin.path]).0 == 0 else { throw Issue("系统未能载入自启项。") }
        }
        return true
    }

    private func trusted(_ url: URL, directory: Bool) -> Bool {
        guard FS.physical(url), let st = FS.info(url),
              st.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              st.st_uid == (places.simulated ? getuid() : 0), st.st_mode & 0o022 == 0,
              directory || st.st_nlink == 1 else { return false }
        return mc_no_write_acl(url.path)
    }

    private func systemTrust(_ url: URL, scope: AgentScope) -> Bool {
        let root = scope.root(places)
        return trusted(root.parent, directory: true) && trusted(root, directory: true)
            && trusted(url.parent, directory: true) && trusted(url, directory: false)
    }

    private func row(_ url: URL, scope: AgentScope, disabled: Bool) -> AgentItem {
        let (label, policyLock) = SafetyGuard(places: places).validAgent(url)
        let system = scope != .personal
        let lock = policyLock ?? ((system && !systemTrust(url, scope: scope)) ? "配置归属或权限异常" : nil)
        let friendly = [("com.apple.", "苹果系统服务"), ("com.google.", "Google 软件"),
                        ("com.microsoft.edgeupdater.", "Edge 浏览器更新"), ("com.adobe.", "Adobe 创意软件"),
                        ("com.apphousekitchen.aldente", "AlDente")]
        let owner = friendly.first(where: { label.lowercased().hasPrefix($0.0) })?.1 ?? label
        return AgentItem(url: url, label: label, owner: owner, lock: lock, disabled: disabled, system: system,
                         seal: lock == nil ? FS.measure(url, inspectingChildNames: false).signature : 0)
    }
    func list() -> [AgentItem] {
        let policy = SafetyGuard(places: places)
        var result: [AgentItem] = []
        for scope in AgentScope.allCases {
            for disabled in [false, true] {
                let root = disabled ? scope.backup(places) : scope.root(places)
                guard policy.sameDisk(root) else { continue }
                for u in (try? FS.children(root)) ?? [] where u.pathExtension.lowercased() == "plist" {
                    result.append(row(u, scope: scope, disabled: disabled))
                }
            }
        }
        func rank(_ item: AgentItem) -> Int {
            if item.lock == nil { return item.system ? 1 : 0 }
            switch item.lock { case ItemRestriction.core: return 3; case "系统只读": return 4; default: return 2 }
        }
        return result.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            let order = $0.label.localizedStandardCompare($1.label)
            return order == .orderedSame ? $0.url.path < $1.url.path : order == .orderedAscending
        }
    }

    private func verified(_ item: AgentItem) throws -> AgentScope {
        guard item.lock == nil, let (scope, disabled) = AgentScope.location(item.url, places),
              item.system == (scope != .personal), item.disabled == disabled else { throw Issue("自启项位置或状态已变化。") }
        let live = row(item.url, scope: scope, disabled: disabled)
        guard live.label == item.label, live.lock == nil, live.seal == item.seal else {
            throw Issue(live.lock ?? "自启文件已变化，请刷新列表。")
        }
        return scope
    }

    @discardableResult func toggle(_ item: AgentItem) throws -> String {
        guard places.simulated || !ProcessInfo.processInfo.arguments.contains("--read-only") else { throw Issue("当前为只读查看。") }
        return try Storage(places: places).exclusive {
            let scope = try verified(item)
            if scope != .personal && !places.simulated {
                return try AdminAuthorization.run(.startup(item), prompt: "Sweep 要" + item.actionTitle + " " + item.label)
            }
            return try change(item)
        }
    }

    // Called again after the native authorization dialog, inside the verified worker.
    func change(_ item: AgentItem) throws -> String {
        let scope = try verified(item), from = item.url
        guard let to = item.destination(places) else { throw Issue("自启项目标位置异常。") }
        if scope == .personal {
            try Storage(places: places).prepare(places.disabled)
        } else {
            guard places.simulated || geteuid() == 0 else { throw Issue("系统级变更需要管理员授权。") }
            let backup = scope.backup(places)
            if FS.info(backup) == nil && mkdir(backup.path, 0o755) != 0 && errno != EEXIST { throw Issue("无法建立系统自启项备份目录。") }
            guard trusted(backup, directory: true) else { throw Issue("系统备份目录的归属或权限异常。") }
        }
        // Lock this launchd scope as well as the per-user transaction. Different
        // login sessions can otherwise race a system disable and restore.
        let fd = open(scope.root(places).path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Issue("自启目录无法打开。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Issue("另一个自启操作正在进行。") }
        guard FS.physical(to.parent), FS.info(to) == nil else { throw Issue("目标位置已有同名文件，已保留原件。") }
        let loaded = try control(.loaded, item.label, from)
        _ = try verified(item)
        func move(_ source: URL, _ destination: URL) throws {
            guard FS.physical(source), FS.physical(destination.parent),
                  renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw Issue("配置移动失败，请刷新并核对原位置与备份位置。")
            }
        }
        if !item.disabled {
            let stopped = loaded ? try control(.unload, item.label, from) : false
            do {
                _ = try verified(item)
                try move(from, to)
            } catch {
                if stopped {
                    _ = try verified(item)
                    _ = try control(.load, item.label, from)
                }
                throw error
            }
            return "已停用，原配置已备份，可随时恢复。"
        }
        guard let pin = PinnedItem(from) else { throw Issue("无法锁定备份配置。") }
        let contents = try Data(contentsOf: from)
        try move(from, to)
        do {
            let live = row(to, scope: scope, disabled: false)
            guard pin.current?.path == to.path, live.lock == nil, live.label == item.label,
                  try Data(contentsOf: to) == contents else { throw Issue("恢复期间配置已变化。") }
            if try control(.load, item.label, to) { return "已恢复开机自启。" }
            return "已放回原配置。同名服务正在运行，本次保留它的运行状态。"
        } catch {
            guard pin.current?.path == to.path else { throw Issue("恢复期间文件位置已变化，请刷新检查。") }
            try move(to, from)
            throw Issue("启用失败，配置已放回备份目录。")
        }
    }
}
