import AppKit
import CoreServices
import Security
import os

struct Catalog: Sendable {
    var apps: [AppInfo] = []
    var complete = true
    let places: Places
    private struct Mark: Equatable, Sendable {
        let inode: UInt64, seconds: Int, nanos: Int
        init?(_ url: URL) {
            guard FS.physical(url), let s = FS.info(url) else { return nil }
            inode = s.st_ino; seconds = s.st_ctimespec.tv_sec; nanos = s.st_ctimespec.tv_nsec
        }
    }
    private var observed: [(URL, Mark?)] = []

    init(_ places: Places, forAction: Bool = false, usage: Bool = true, including extra: URL? = nil) {
        self.places = places
        let policy = SafetyGuard(places: places)
        var locations: [URL] = []
        let homeDevice = FS.info(places.home)?.st_dev
        func visit(_ root: URL) {
            guard policy.sameDisk(root) else { complete = false; return }
            if forAction { observed.append((root, Mark(root))) }
            guard let children = try? FS.children(root) else { complete = false; return }
            for url in children {
                // The parent has passed the physical same-volume check. lstat never follows a link.
                guard let st = FS.info(url), st.st_mode & S_IFMT == S_IFDIR, st.st_dev == homeDevice else { continue }
                if url.pathExtension.lowercased() == "app" {
                    if forAction {
                        let info = url.child("Contents/Info.plist")
                        observed.append((info, Mark(info)))
                    }
                    locations.append(url)
                } else if !policy.blocked(url), !Self.package(url) { visit(url) }
            }
        }
        for (i, root) in places.appRoots.enumerated() {
            if FS.physical(root.parent), FS.info(root) != nil { visit(root) }
            else {
                if forAction { observed.append((root, nil)) }
                if i == 0 { complete = false }
            }
        }
        let metadata = Self.parallelRead(locations) { Self.metadata($0, policy: policy, usage: usage && !forAction) }
        apps = metadata.compactMap { $0 }
        if apps.count != locations.count { complete = false }
        if let extra, !apps.contains(where: { $0.url.key == extra.key }),
           let app = Self.dropped(extra, policy: policy, usage: usage && !forAction) {
            apps.append(app)
            if forAction {
                let info = extra.child("Contents/Info.plist")
                observed.append((info, Mark(info)))
            }
        }
    }
    private static func parallelRead<Input: Sendable, Value: Sendable>(_ items: [Input], _ read: @escaping @Sendable (Input) -> Value) -> [Value] {
        let workers = min(items.count, 8)
        guard workers > 1 else { return items.map(read) }
        let output = OSAllocatedUnfairLock(initialState: Array(repeating: [Value](), count: workers))
        DispatchQueue.concurrentPerform(iterations: workers) { i in
            let range = (items.count * i / workers)..<(items.count * (i + 1) / workers)
            let part = items[range].map(read)
            output.withLock { $0[i] = part }
        }
        return output.withLock { $0.flatMap { $0 } }
    }
    func unchanged() -> Bool { observed.allSatisfy { Mark($0.0) == $0.1 } }
    static func package(_ url: URL) -> Bool {
        if ["app", "bundle", "framework", "xpc", "plugin", "photoslibrary", "photolibrary", "fcpbundle", "xcodeproj"].contains(url.pathExtension.lowercased()) { return true }
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }
    static func dropped(_ url: URL, policy: SafetyGuard, usage: Bool = true) -> AppInfo? {
        guard policy.acceptsDroppedApp(url), let app = metadata(url, policy: policy, usage: usage),
              !app.bundleID.isEmpty, app.lock == nil else { return nil }
        return app
    }
    private static func metadata(_ url: URL, policy: SafetyGuard, usage: Bool) -> AppInfo? {
        guard let plist = FS.plist(url.child("Contents/Info.plist")),
              (plist["CFBundlePackageType"] as? String ?? "APPL") == "APPL" else { return nil }
        let id = plist["CFBundleIdentifier"] as? String ?? ""
        let executable = plist["CFBundleExecutable"] as? String ?? ""
        let name = plist["CFBundleDisplayName"] as? String ?? plist["CFBundleName"] as? String ?? url.deletingPathExtension().leaf
        let version = plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String ?? "未记录"
        let lock = policy.applicationLock(url, info: plist)
        var lastUsed: Date?, size: Int64?
        if usage, !policy.places.simulated, let item = MDItemCreateWithURL(nil, url as CFURL),
           let values = MDItemCopyAttributes(item, [kMDItemLastUsedDate!, kMDItemFSSize!] as CFArray) as? [String: Any] {
            lastUsed = values[kMDItemLastUsedDate as String] as? Date
            size = (values[kMDItemFSSize as String] as? NSNumber)?.int64Value
        }
        return AppInfo(url: url, name: name, bundleID: id, executable: executable, version: version,
                       lastUsed: lastUsed, bundleName: plist["CFBundleName"] as? String, sizeHint: size, lock: lock)
    }
    // Only an app declaring an existing group can require comparison with co-owners.
    func checkingGroups(for url: URL, coOwners: Bool = true) -> Self {
        guard let index = apps.firstIndex(where: { $0.url.key == url.key }), apps[index].lock == nil else { return self }
        var copy = self
        let groups = Self.signedGroups(url)
        copy.apps[index].groups = groups
        let root = places.library.child(Shelf.groups.rawValue)
        if coOwners, groups.contains(where: { !$0.contains("/") && FS.physical(root.child($0)) }) {
            let others = apps.indices.filter { $0 != index }
            let claims = Self.parallelRead(others.map { apps[$0].url }) { Self.signedGroups($0) }
            for (i, claim) in zip(others, claims) { copy.apps[i].groups = claim }
        }
        return copy
    }
    private static func signedGroups(_ url: URL) -> Set<String> {
        var code: SecStaticCode?, dict: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dict) == errSecSuccess,
              let ent = (dict as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return [] }
        return Set(ent["com.apple.security.application-groups"] as? [String] ?? [])
    }
    static func itemID(_ url: URL, _ shelf: Shelf) -> String {
        var n = url.leaf.lowercased()
        let suffix = shelf == .saved ? ".savedstate" : shelf == .preferences || shelf == .agents ? ".plist" : ""
        if !suffix.isEmpty && n.hasSuffix(suffix) { n.removeLast(suffix.count) }
        return n
    }
    func owners(_ url: URL, _ shelf: Shelf) -> [AppInfo] {
        let id = Self.itemID(url, shelf)
        let matchesName = [.support, .caches, .logs].contains(shelf)
        if matchesName, ["adobe","google","microsoft","apple","data","shared","logs","cache","electron","helper","plugins","updater","app"].contains(id) {
            return []
        }
        if shelf == .agents, let plist = FS.plist(url) {
            let label = (plist["Label"] as? String ?? "").lowercased()
            let program = (plist["Program"] as? String) ?? (plist["ProgramArguments"] as? [String])?.first ?? ""
            if program.hasPrefix("/") {
                let executable = URL(fileURLWithPath: program)
                return apps.filter { executable.within($0.url.child("Contents")) }
            }
            // A filename alone does not establish who owns a launch service.
            guard label == id else { return [] }
        }
        return apps.filter { app in
            if shelf == .groups { return app.groups.contains { $0.lowercased() == id } }
            if id == app.bundleID.lowercased() { return true }
            return matchesName && !id.contains(".") && app.ownershipNames.contains { $0.lowercased() == id }
        }
    }
    func protectedOwner(of url: URL) -> Bool {
        guard url.within(places.library) else { return false }
        let parts = url.relative(to: places.library).split(separator: "/")
        guard parts.count >= 2, let shelf = Shelf(rawValue: String(parts[0])) else { return false }
        let top = places.library.child(shelf.rawValue).child(String(parts[1]))
        return owners(top, shelf).contains { $0.lock != nil }
    }
    func orphan(_ url: URL, _ shelf: Shelf) -> Bool {
        guard complete, shelf.orphanScope, owners(url, shelf).isEmpty else { return false }
        let id = Self.itemID(url, shelf)
        guard id.range(of: #"^(com|org|net|io|app|dev|cn)\.[a-z0-9-]+\.[a-z0-9.-]+$"#, options: .regularExpression) != nil,
              !(shelf == .preferences && url.pathExtension.lowercased() != "plist") else { return false }
        let vendor = id.split(separator: ".").prefix(2).joined(separator: ".") + "."
        guard !["com.apple.", "com.google.", "com.microsoft.", "com.adobe.", "org.webkit."].contains(vendor),
              !apps.contains(where: { $0.bundleID.lowercased().hasPrefix(vendor) }),
              !SafetyGuard.identity(id), !SafetyGuard.browserIdentity(id) else { return false }
        if !places.simulated && NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil { return false }
        return true
    }
}
