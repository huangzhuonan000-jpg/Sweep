import Foundation

enum SweepIdentity {
    static let bundleID = "app.sweep.mac"
}

struct Places: Sendable {
    let home: URL
    let machine: URL
    var simulated: Bool { machine.path != "/" }
    static let local = Places(home: FileManager.default.homeDirectoryForCurrentUser, machine: URL(fileURLWithPath: "/"))
    private init(home: URL, machine: URL) { self.home = home; self.machine = machine }
    // No command-line or environment override can redirect the installed application's policy.
    static func loginHome(_ path: String, uid: uid_t) throws -> Places {
        let url = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), path != "/", FS.physical(url), FS.directory(url), FS.info(url)?.st_uid == uid else {
            throw Issue("无法核实登录账号的主目录。")
        }
        return Places(home: url, machine: URL(fileURLWithPath: "/"))
    }
    static func fixture(_ dir: URL) throws -> Places {
        let root = dir
        guard root.deletingLastPathComponent().path == "/private/tmp",
              root.lastPathComponent.hasPrefix("sweep-test-"), FS.physical(root), FS.directory(root) else { throw Issue("测试目录不符合要求。") }
        return Places(home: root.child("Users/fixture"), machine: root)
    }
    var library: URL { home.child("Library") }
    var storage: URL { library.child("Application Support").child(SweepIdentity.bundleID) }
    var disabled: URL { storage.child("DisabledLaunchAgents") }
    var downloads: URL { home.child("Downloads") }
    var trash: URL { home.child(".Trash") }
    var appRoots: [URL] { [machine.child("Applications"), home.child("Applications")] }
    var agents: URL { library.child("LaunchAgents") }
}

extension URL {
    func child(_ relative: String) -> URL { appendingPathComponent(relative, isDirectory: false) }
    var parent: URL { deletingLastPathComponent() }
    var leaf: String { lastPathComponent }
    var key: String { path.precomposedStringWithCanonicalMapping.lowercased() }
    func within(_ root: URL) -> Bool { key == root.key || key.hasPrefix(root.key + "/") }
    func relative(to root: URL) -> String { String(path.dropFirst(root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
}

struct Issue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Kind: String, CaseIterable, Codable, Sendable {
    case update = "更新留下的安装包", design = "设计与视频缓存", cache = "软件临时缓存", logs = "一周前的日志", developer = "开发工具下载缓存"
    case browser = "浏览器网页缓存", installer = "下载的旧安装包"
    var review: Bool { self == .browser || self == .installer }
    var icon: String {
        switch self {
        case .update: "shippingbox"; case .design: "film.stack"; case .cache: "square.stack.3d.up"
        case .logs: "text.alignleft"; case .developer: "chevron.left.forwardslash.chevron.right"
        case .browser: "globe"; case .installer: "arrow.down.circle"
        }
    }
    var detail: String {
        switch self {
        case .update: "软件更新时留下的下载缓存，下次更新会按需重新下载。"
        case .design: "剪辑和设计软件生成的临时文件，重新打开素材时可能需要重建。"
        case .cache: "软件为加快打开速度存下的临时文件，下次使用会重新生成。"
        case .logs: "超过七天的运行记录。移走后仍能正常使用软件，旧故障记录会减少。"
        case .developer: "工具已下载的包和模型缓存，下次使用时可能需要联网重新下载。"
        case .browser: "只选网页图片和脚本缓存。登录状态和书签受保护，浏览器运行时会跳过。"
        case .installer: "下载后超过十四天没有访问的安装包。请先确认还用不用。"
        }
    }
}

enum Shelf: String, CaseIterable, Codable, Sendable {
    case support = "Application Support", caches = "Caches", preferences = "Preferences", containers = "Containers"
    case groups = "Group Containers", http = "HTTPStorages", saved = "Saved Application State", logs = "Logs"
    case agents = "LaunchAgents", webkit = "WebKit"
    var label: String {
        switch self {
        case .support: "软件资料"; case .caches: "临时缓存"; case .preferences: "偏好设置"
        case .containers: "独立资料夹"; case .groups: "共享资料夹"; case .http: "联网记录"
        case .saved: "上次窗口"; case .logs: "运行日志"; case .agents: "开机自启"; case .webkit: "网页资料"
        }
    }
    var cacheOnly: Bool { self == .caches || self == .logs }
    var orphanScope: Bool { [.support, .caches, .containers, .saved, .preferences].contains(self) }
}

enum RadarType: String, CaseIterable, Codable, Sendable {
    case install = "安装包", media = "视频与音频", archive = "压缩归档", other = "其他大文件"
    var icon: String {
        switch self { case .install: "shippingbox"; case .media: "play.rectangle"; case .archive: "archivebox"; case .other: "doc.on.doc" }
    }
    static func classify(_ url: URL) -> Self {
        switch url.pathExtension.lowercased() {
        case "dmg", "pkg", "mpkg": .install
        case "mov", "mp4", "mkv", "m4v", "avi", "mp3", "wav", "aif", "flac", "m4a", "webm": .media
        case "zip", "iso", "tar", "gz", "bz2", "xz", "rar", "7z", "img", "sparseimage": .archive
        default: .other
        }
    }
}

enum Origin: Hashable, Codable, Sendable {
    case health(Kind), application, residue(URL, Shelf), orphan(Shelf), radar(RadarType)
}

struct Entry: Identifiable, Hashable, Codable, Sendable {
    let url: URL
    let bytes: Int64
    let seal: UInt64
    let origin: Origin
    var accessed: Date? = nil
    var lock: String? = nil
    var id: URL { url }
    var reason: String {
        switch origin {
        case let .health(kind): kind.detail
        case .application: "软件本体将移入废纸篓。"
        case let .residue(_, shelf): "这是该软件的\(shelf.label)，移走后相关内容需重新设置或生成。"
        case .orphan: "所属未知或已卸载。请在访达确认用途后再选择。"
        case .radar: "这是你保存的大文件，请确认已经有备份，或今后用不到。"
        }
    }
}
struct AppInfo: Identifiable, Codable, Sendable {
    let url: URL, name: String, bundleID: String, executable: String, version: String
    let lastUsed: Date?
    var bundleName: String? = nil
    var sizeHint: Int64? = nil
    var groups: Set<String> = []
    var body: Entry?
    var lock: String?
    var files: [Entry] = []
    var id: URL { url }
    var ownershipNames: [String] { [name, executable, url.deletingPathExtension().leaf, bundleName].compactMap { $0 } }
    var residueBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var total: Int64 { (body?.bytes ?? sizeHint ?? 0) + residueBytes }
}
struct AgentItem: Identifiable, Codable, Sendable {
    let url: URL, label: String, owner: String
    var lock: String?
    let disabled: Bool, system: Bool
    var seal: UInt64 = 0
    var id: URL { url }
}
struct DiskSummary: Codable, Sendable {
    var totalBytes: Int64 = 0, availableBytes: Int64 = 0, recommendedReclaimableBytes: Int64 = 0
    var reviewBytes: Int64 = 0, protectedGroupCount: Int = 0, appCount: Int = 0, unusedOver30DaysCount: Int = 0
    var updatedAt = Date()
}
struct Report: Sendable {
    var health: [Entry] = [], apps: [AppInfo] = [], orphans: [Entry] = [], agents: [AgentItem] = []
    var summary = DiskSummary()
    var trashBytes: Int64?
    var limited: Set<String> = []
}
struct HistoryFile: Codable, Sendable { let source: String, destination: String, bytes: Int64 }
struct PendingFile: Codable, Sendable {
    let source: String, bytes: Int64, inode: UInt64, device: Int32
    func matches(_ url: URL) -> Bool {
        guard let s = FS.info(url) else { return false }
        return s.st_ino == inode && s.st_dev == device
    }
}
struct HistoryRecord: Identifiable, Codable, Sendable {
    var id = UUID(), at = Date()
    let title: String
    var files: [HistoryFile] = []
    var pending: PendingFile?
    var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
}
func daysSince(_ date: Date?, now: Date = Date()) -> Int? {
    guard let date else { return nil }
    return max(0, Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: date), to: Calendar.current.startOfDay(for: now)).day ?? 0)
}
func space(_ n: Int64) -> String {
    let units = [(1e12, "TB"), (1e9, "GB"), (1e6, "MB"), (1e3, "KB")]
    let amount = Double(max(0,n))
    for (scale, unit) in units where amount >= scale {
        let v = amount / scale
        return (v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)) + " " + unit
    }
    return "\(max(0,n)) B"
}

struct SelectionScope {
    let rows: [Entry]
    private let urls: Set<URL>
    let picked: [Entry]
    var allSelected: Bool { !urls.isEmpty && picked.count == urls.count }
    var selectable: Bool { !urls.isEmpty }
    var bytes: Int64 { picked.reduce(0) { $0 + $1.bytes } }

    init(_ rows: [Entry], selection: Set<URL>, guard policy: SafetyGuard = .local) {
        self.rows = rows
        let allowed = rows.filter(policy.canSelect)
        urls = Set(allowed.map(\.url))
        picked = allowed.filter { selection.contains($0.url) }
    }
    func toggled(_ selection: Set<URL>) -> Set<URL> {
        // Preserve choices in other health categories; remove stale locked choices here.
        let outside = selection.subtracting(rows.map(\.url))
        return allSelected ? outside : outside.union(urls)
    }
}

enum AgentScope: CaseIterable {
    case personal, systemAgent, daemon

    func root(_ places: Places) -> URL {
        switch self {
        case .personal: places.agents
        case .systemAgent: places.machine.child("Library/LaunchAgents")
        case .daemon: places.machine.child("Library/LaunchDaemons")
        }
    }
    func backup(_ places: Places) -> URL {
        self == .personal ? places.disabled : root(places).child(".Sweep-Disabled")
    }
    func domain(uid: uid_t) -> String { self == .daemon ? "system" : "gui/\(uid)" }
    static func location(_ url: URL, _ places: Places) -> (scope: Self, disabled: Bool)? {
        for scope in allCases {
            if url.parent.path == scope.root(places).path { return (scope, false) }
            if url.parent.path == scope.backup(places).path { return (scope, true) }
        }
        return nil
    }
}
extension AgentItem {
    var actionTitle: String { (system ? "授权" : "") + (disabled ? "恢复" : "停用") }
    func destination(_ places: Places) -> URL? {
        guard let (scope, saved) = AgentScope.location(url, places) else { return nil }
        return (saved ? scope.root(places) : scope.backup(places)).child(url.leaf)
    }
}
