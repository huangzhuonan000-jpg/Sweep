import Foundation
import Darwin
import DiskWalk

enum FS {
    static func info(_ url: URL) -> stat? {
        var s = stat()
        return lstat(url.path, &s) == 0 ? s : nil
    }
    static func directory(_ url: URL) -> Bool { info(url).map { ($0.st_mode & S_IFMT) == S_IFDIR } ?? false }
    static func regular(_ url: URL) -> Bool { info(url).map { ($0.st_mode & S_IFMT) == S_IFREG } ?? false }

    // Launch Services spells /private/tmp and /private/var using the system's
    // short aliases. Expand only these known links, never resolve arbitrary paths.
    static func workspaceBundle(_ url: URL) -> URL {
        guard url.isFileURL, let first = url.pathComponents.dropFirst().first, ["tmp", "var"].contains(first),
              let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/" + first),
              link == "private/" + first || link == "/private/" + first else { return url }
        return URL(fileURLWithPath: "/private" + url.path)
    }

    // Check the lexical chain before performing even a read. Resolving an alias first
    // would already access its destination, which could be a mounted NAS.
    static func physical(_ url: URL) -> Bool {
        guard url.isFileURL, !url.pathComponents.contains(".."), !url.pathComponents.contains("."),
              !url.key.hasPrefix("/volumes/"), url.key != "/volumes",
              !url.key.hasPrefix("/system/volumes/") else { return false }
        var prefix = ""
        for component in url.pathComponents where component != "/" {
            prefix += "/" + component
            var s = stat()
            guard lstat(prefix, &s) == 0, s.st_mode & S_IFMT != S_IFLNK else { return false }
        }
        return true
    }
    static func children(_ url: URL, hidden: Bool = false) throws -> [URL] {
        guard physical(url), directory(url) else { throw Issue("目录不可读取或是替身。") }
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: hidden ? [] : [.skipsHiddenFiles])
    }
    static func plist(_ url: URL) -> [String: Any]? {
        guard physical(url), let s = info(url), s.st_mode & S_IFMT == S_IFREG, s.st_size <= 8_000_000,
              let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
    // Both modes fingerprint the entire physical tree and reject unreadable entries
    // and nested mounts. Only unowned trees need the additional child-name policy.
    static func measure(_ url: URL, inspectingChildNames: Bool) -> MCMeasure {
        mc_measure(url.path, inspectingChildNames ? guardChild : nil, nil)
    }
}

private func guardChild(_ name: UnsafePointer<CChar>?, _ path: UnsafePointer<CChar>?, _ directory: Bool,
                        _ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let name, let path else { return -1 }
    let component = String(cString: name).lowercased()
    if SafetyGuard.privateName(component) || SafetyGuard.identity(component) || SafetyGuard.projectName(component)
        || (directory && SafetyGuard.browserIdentity(component)) { return 1 }
    return directory && component.hasSuffix(".app") ? checkEmbeddedApp(path) : 0
}

private func checkEmbeddedApp(_ path: UnsafePointer<CChar>) -> Int32 {
    let url = URL(fileURLWithPath: String(cString: path))
    guard let info = FS.plist(url.child("Contents/Info.plist")) else { return -1 }
    if SafetyGuard.protectedBundle(info) { return 1 }
    return (info["CFBundleIdentifier"] as? String ?? "").isEmpty ? -1 : 0
}

struct SafetyGuard: Sendable {
    static let local = SafetyGuard(places: .local)
    let places: Places
    private let hardKeys: [String]
    private let cacheRoots: [URL]
    private let stopDirectories: Set<String>
    init(places: Places) {
        self.places = places
        let hard = ["/System", "/usr", "/bin", "/sbin", "/Library/Apple", "/Volumes"]
        let homes = ["Documents", "Desktop", ".ssh", ".gnupg", ".secrets", "Library/Keychains",
                     "Library/Application Support/Google/Chrome"]
        hardKeys = hard.map { $0.lowercased() } + homes.map { places.home.child($0).key } + [places.storage.key]
            + (places.simulated ? hard.map { places.machine.child(String($0.dropFirst())).key } : [])
        cacheRoots = Self.browserRoots.map { places.library.child("Caches").child($0) }
        stopDirectories = Set(hardKeys + cacheRoots.map(\.key))
    }
    static let groups = [
        "macOS 与苹果自带软件", "Sweep 自身与本地记录", "浏览器与登录资料",
        "桌面、文稿与密钥", "外接硬盘与网络磁盘"
    ]
    static func identity(_ name: String) -> Bool {
        let value = name.lowercased()
        let bundleID = SweepIdentity.bundleID
        return ["sweep", "sweep.app", "sweepoperations", bundleID].contains(value)
            || value.hasPrefix(bundleID + ".")
            || value.hasPrefix("com.apple.") || value.contains(".com.apple.") || value.hasPrefix("group.apple.")
    }
    static func privateName(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["cookies", "login data", "local storage", "session storage", "indexeddb", "web data", "bookmarks",
                "keychains", "local state", "logins.json", "key4.db", "network persistent state", "sessionstore.jsonlz4"].contains(where: { n == $0 || n.hasPrefix($0 + "-") || n.hasPrefix($0 + ".") })
            || [".ssh", ".gnupg", ".secrets", ".env", "credentials", "token", "tokens", "stored_tokens", "id_rsa", "id_ed25519"].contains(where: { n == $0 || n.hasPrefix($0 + ".") })
            || n.hasSuffix("-secrets") || n.hasSuffix(".keychain-db") || n.hasSuffix(".p12") || n.hasSuffix(".pem") || n.hasSuffix(".key")
    }
    static func projectName(_ lower: String) -> Bool {
        ["presets", "user presets", "lut", "luts", "motion graphics templates"].contains(lower)
            || [".prproj", ".aep", ".drp", ".dra", ".fcpxml", ".fcpbundle", ".psd", ".psb", ".xcodeproj", ".logicx"].contains(where: lower.hasSuffix)
    }
    static let browserNames = ["chrome", "chromium", "edgemac", "microsoft edge", "msedge", "firefox", "mozilla", "safari", "brave", "vivaldi", "com.microsoft.edge", "company.thebrowser"]
    static func browserIdentity(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["google", "edge", "edge.app", "arc", "arc.app"].contains(n) || browserNames.contains(where: n.contains)
    }
    static func protectedBundle(_ info: [String: Any]) -> Bool {
        ["CFBundleIdentifier", "CFBundleName", "CFBundleDisplayName"].contains { field in
            guard let value = info[field] as? String else { return false }
            return identity(value) || browserIdentity(value)
        }
    }
    func applicationLock(_ url: URL, info: [String: Any]? = nil, expectedID: String? = nil) -> String? {
        if blocked(url) { return ItemRestriction.core }
        guard url.pathExtension.lowercased() == "app", sameDisk(url), FS.directory(url),
              let plist = info ?? FS.plist(url.child("Contents/Info.plist")),
              (plist["CFBundlePackageType"] as? String ?? "APPL") == "APPL" else { return "无法核实归属" }
        if Self.protectedBundle(plist) { return ItemRestriction.core }
        guard let id = plist["CFBundleIdentifier"] as? String, !id.isEmpty,
              expectedID == nil || id == expectedID else { return "无法核实归属" }
        return nil
    }
    static let browserRoots = ["Google", "Microsoft Edge"]
    func browserRoot(_ url: URL) -> URL? {
        let key = url.key
        return cacheRoots.first { key == $0.key || key.hasPrefix($0.key + "/") }
    }
    func webCache(_ url: URL) -> Bool {
        guard let root = browserRoot(url), url.key != root.key else { return false }
        let parts = url.relative(to: root).lowercased().split(separator: "/").map(String.init)
        guard !parts.contains(where: Self.privateName), !parts.contains(where: { $0.hasPrefix(".") }),
              parts.count >= 2 else { return false }
        let end = Array(parts.suffix(2))
        return end == ["cache", "cache_data"] || end == ["code cache", "js"] || end == ["code cache", "wasm"]
    }
    func blocked(_ url: URL, web: Bool = false) -> Bool {
        let key = url.key
        if hardKeys.contains(where: { key == $0 || key.hasPrefix($0 + "/") }) { return true }
        if browserRoot(url) != nil { return !(web && webCache(url)) }
        if places.simulated && !url.within(places.machine) { return true }
        let parts = places.simulated ? url.relative(to: places.machine).split(separator: "/").map(String.init) : url.pathComponents
        return parts.contains(where: { Self.identity($0) || Self.privateName($0) || Self.browserIdentity($0) })
    }
    func canSelect(_ entry: Entry) -> Bool {
        guard entry.url.isFileURL, !entry.url.pathComponents.contains(".."), entry.lock == nil,
              !blocked(entry.url, web: entry.origin == .health(.browser)) else { return false }
        switch entry.origin {
        case .application: return applicationLock(entry.url) == nil
        case let .residue(owner, shelf):
            return entry.url.parent.key == places.library.child(shelf.rawValue).key && applicationLock(owner) == nil
        default: return true
        }
    }
    // The physical walker calls this before descending, so every ancestor has
    // already passed the same gate. Full path validation still runs on results.
    func stopDescending(_ url: URL) -> Bool {
        let name = url.leaf.lowercased()
        return stopDirectories.contains(url.key) || Self.identity(name) || Self.privateName(name) || Self.browserIdentity(name)
    }
    func sameDisk(_ url: URL) -> Bool {
        guard FS.physical(url), let a = FS.info(url), let b = FS.info(places.home) else { return false }
        return a.st_dev == b.st_dev
    }
    func mayReadRadar(_ url: URL) -> Bool {
        guard url.within(places.home), !url.within(places.library), !blocked(url),
              !url.relative(to: places.home).split(separator: "/").contains(where: { $0.hasPrefix(".") }),
              !places.appRoots.contains(where: { url.within($0) }) else { return false }
        return sameDisk(url)
    }
    // A drop authorizes one local bundle, never its enclosing directory.
    func acceptsDroppedApp(_ url: URL) -> Bool {
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost", url.pathExtension.lowercased() == "app", !blocked(url),
              sameDisk(url), FS.directory(url),
              (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false else { return false }
        var ancestor = url.parent
        while ancestor.path.count > 1 {
            if ancestor.leaf.hasPrefix(".") || Catalog.package(ancestor) { return false }
            ancestor = ancestor.parent
        }
        return true
    }

    func processTargetInfo(_ url: URL, expectedID: String) -> stat? {
        guard acceptsDroppedApp(url), applicationLock(url, expectedID: expectedID) == nil else { return nil }
        return FS.info(url)
    }

    // Inspect the actual running binary and its enclosing bundles as well as
    // the selected app. A protected helper can have an ordinary filename.
    func processLock(executable: URL, bundleURL: URL?, bundleID: String?) -> String? {
        if let bundleID, Self.identity(bundleID) || Self.browserIdentity(bundleID) { return ItemRestriction.core }
        if let bundleURL, blocked(bundleURL) { return ItemRestriction.core }
        guard !blocked(executable) else { return ItemRestriction.core }
        guard sameDisk(executable), FS.regular(executable) else { return "无法核实进程路径" }
        var directory = executable.parent
        while directory.path != "/" {
            switch directory.pathExtension.lowercased() {
            case "app":
                if let lock = applicationLock(directory) { return lock }
            case "xpc", "appex":
                guard let plist = FS.plist(directory.child("Contents/Info.plist")),
                      plist["CFBundleIdentifier"] is String else { return "无法核实辅助进程归属" }
                if Self.protectedBundle(plist) { return ItemRestriction.core }
            default: break
            }
            directory = directory.parent
        }
        if let bundleURL, bundleURL.pathExtension.lowercased() == "app" {
            return applicationLock(bundleURL, expectedID: bundleID)
        }
        return nil
    }

    func plainBranch(_ url: URL, within root: URL) -> Bool {
        guard url.within(root), url.key != root.key,
              !url.relative(to: root).split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return false }
        var parent = url.parent
        while parent.key != root.key {
            guard parent.path.count > 1, !Catalog.package(parent) else { return false }
            parent = parent.parent
        }
        return true
    }
    // A launch configuration refers to executables and arguments. Running /bin/sh or
    // a vendor updater does not grant Sweep any right to modify those paths.
    private static func coreService(_ text: String) -> Bool {
        let words = text.split { !($0.isLetter || $0.isNumber || "._-".contains($0)) }
        return words.contains { identity(String($0)) }
    }

    private func guardedAgentPath(_ path: String) -> Bool {
        let value = path.lowercased()
        if Self.coreService(value) { return true }
        if hardKeys.contains(where: { key in
            // System command paths are common launch arguments.
            guard key.hasPrefix(places.home.key + "/") || key == "/volumes" || key == "/library/apple" else { return false }
            return value == key || value.contains(key + "/")
        }) { return true }
        return value.split(separator: "/").contains { Self.privateName(String($0)) }
    }

    // Follow executable symlinks a component at a time. Check the next target
    // before touching it, including vendor "Current" links and external mounts.
    private func executableLock(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var parts = path.split(separator: "/").map(String.init)
        if places.simulated && !URL(fileURLWithPath: path).within(places.machine) {
            parts = places.machine.pathComponents.filter { $0 != "/" } + parts
        }
        var current = URL(fileURLWithPath: "/"), links = 0
        while !parts.isEmpty {
            let component = parts.removeFirst()
            if component == "." { continue }
            if component == ".." { current = current.parent; continue }
            current = current.child(component)
            if guardedAgentPath(current.path) || current.key.hasPrefix("/system/volumes/") { return ItemRestriction.core }
            if places.simulated, !current.within(places.machine) {
                if places.machine.within(current) { continue }
                return "路径超出核验范围"
            }
            guard let st = FS.info(current) else { return nil } // A removed vendor binary can leave a valid plist.
            if st.st_mode & S_IFMT == S_IFLNK {
                guard links < 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else { return ItemRestriction.unreadable }
                links += 1
                current = target.hasPrefix("/") ? URL(fileURLWithPath: "/") : current.parent
                parts = target.split(separator: "/").map(String.init) + parts
            } else if current.pathExtension.lowercased() == "app" {
                guard let id = FS.plist(current.child("Contents/Info.plist"))?["CFBundleIdentifier"] as? String else { return "无法核实归属" }
                if id.lowercased().hasPrefix("com.apple.") || Self.coreService(id) { return ItemRestriction.core }
            }
        }
        return nil
    }

    func validAgent(_ url: URL) -> (label: String, lock: String?) {
        let fileID = url.deletingPathExtension().leaf
        guard url.pathExtension.lowercased() == "plist", sameDisk(url), let dict = FS.plist(url) else {
            return (fileID, "无法核实归属")
        }
        let label = dict["Label"] as? String
        let names = [fileID, label ?? ""]
        if names.contains(where: { $0.lowercased().hasPrefix("com.apple.") }) { return (label ?? fileID, "系统只读") }
        if names.contains(where: Self.coreService) { return (label ?? fileID, ItemRestriction.core) }
        guard let label, label.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil else {
            return (fileID, dict.isEmpty ? "空配置" : "无法核实归属")
        }
        func protected(_ value: Any) -> Bool {
            if let s = value as? String {
                return guardedAgentPath(s.replacingOccurrences(of: "~/", with: places.home.path + "/"))
            }
            if let a = value as? [Any] { return a.contains(where: protected) }
            if let d = value as? [String: Any] { return d.contains { protected($0.key) || protected($0.value) } }
            return false
        }
        if protected(dict) { return (label, ItemRestriction.core) }
        let paths = [dict["Program"] as? String, (dict["ProgramArguments"] as? [String])?.first]
        for path in paths.compactMap({ $0 }) {
            if let lock = executableLock(path) { return (label, lock) }
        }
        return (label, nil)
    }
}
