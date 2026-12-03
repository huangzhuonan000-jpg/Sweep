import AppKit
import Darwin
import DiskWalk

// Both ends accept a typed operation, never a command or a destination from the UI.
enum AdminRequest: Codable {
    case trash(PinnedItem, Entry, Intent)
    case startup(AgentItem)
    case terminateProcesses(ProcessTarget, [AppProcess], requester: pid_t)
}
struct AdminEnvelope: Codable { let uid: uid_t, request: AdminRequest }
private enum AdminReply: Codable { case success(String), failure(String) }

enum AdminAuthorization {
    // Only Apple executables run until a private, root-owned copy of the worker
    // matches the SHA-256 embedded in the running signed executable. A writable installation or a
    // replacement during the password prompt can't substitute a privileged binary.
    static let stageWorker = #"""
    set -efu
    umask 077
    cd /
    stage=$(/usr/bin/mktemp -d /private/tmp/\#(SweepIdentity.bundleID).XXXXXXXX)
    trap '/bin/unlink "$stage/SweepOperations" 2>/dev/null || :; /bin/rmdir "$stage"' EXIT
    /bin/cat "$1" > "$stage/SweepOperations"
    actual=$(/usr/bin/shasum -a 256 < "$stage/SweepOperations")
    [ "${actual%% *}" = "$2" ] || exit 70
    /bin/chmod 0500 "$stage/SweepOperations"
    /usr/bin/codesign --verify --strict "$stage/SweepOperations"
    /bin/launchctl asuser "$4" "$stage/SweepOperations" --authorized-operation "$3"
    """#
    static let script = """
    on run argv
        set commandText to "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c"
        repeat with argument in items 1 thru 6 of argv
            set commandText to commandText & " " & quoted form of (contents of argument)
        end repeat
        try
            return do shell script commandText with administrator privileges with prompt (item 7 of argv)
        on error errText number errNumber
            return "SWEEP_ERROR " & errNumber
        end try
    end run
    """
    static func arguments(worker: URL, digest: String, envelope: AdminEnvelope, prompt: String) throws -> [String] {
        guard digest.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }) else { throw Issue("授权组件校验信息无效。") }
        let data = try JSONEncoder().encode(envelope)
        guard data.count <= 64_000 else { throw Issue("授权请求过大。") }
        return ["-e", script, "--", stageWorker, "Sweep", worker.path, digest, data.base64EncodedString(), String(envelope.uid), prompt]
    }

    static func run(_ request: AdminRequest, prompt: String) throws -> String {
        guard getuid() != 0, !ProcessInfo.processInfo.arguments.contains("--read-only"),
              let digest = MCPackagedWorkerDigest() else {
            throw Issue("请从已打包的 Sweep.app 中执行授权操作。")
        }
        let worker = Bundle.main.bundleURL.child("Contents/Helpers/SweepOperations")
        let proc = Process(), pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = try arguments(worker: worker, digest: digest, envelope: AdminEnvelope(uid: getuid(), request: request), prompt: prompt)
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("SWEEP_ERROR "), let n = Int(text.dropFirst(12)) {
            if [-128, -60006].contains(n) { throw NSError(domain: NSOSStatusErrorDomain, code: n) }
            throw Issue("系统授权未完成（\(n)），请检查管理员授权或重新打开已安装的 Sweep。")
        }
        guard proc.terminationStatus == 0, let raw = Data(base64Encoded: text),
              let reply = try? JSONDecoder().decode(AdminReply.self, from: raw) else { throw Issue("未收到授权操作结果，请核对原位置并刷新。") }
        switch reply { case .success(let value): return value; case .failure(let reason): throw Issue(reason) }
    }

    // Dedicated CLI entry point. No window, user defaults, operation journal, or
    // privileged service is created. The calling user's app owns the transaction.
    static func worker(_ input: String) {
        let reply: AdminReply
        do {
            guard getuid() == 0, geteuid() == 0, input.utf8.count <= 90_000, let raw = Data(base64Encoded: input) else { throw Issue("无效的授权请求。") }
            let plan = try JSONDecoder().decode(AdminEnvelope.self, from: raw)
            guard plan.uid != 0, FS.info(URL(fileURLWithPath: "/dev/console"))?.st_uid == plan.uid,
                  let account = getpwuid(plan.uid)?.pointee else { throw Issue("当前登录用户已变化，请重新确认。") }
            let places = try Places.loginHome(String(cString: account.pw_dir), uid: plan.uid)
            switch plan.request {
            case let .terminateProcesses(target, members, requester):
                try AppProcessManager(places).terminateAuthorized(target, members: members, requester: requester)
                reply = .success("")
            case .startup(let item):
                guard item.system, let (scope, _) = AgentScope.location(item.url, places), scope != .personal else { throw Issue("授权范围仅限系统第三方自启目录。") }
                reply = .success(try AgentService(places, uid: plan.uid).change(item))
            case .trash(let pin, let entry, let intent):
                // Resolve Trash and validate the original selection with the login
                // user's identity. Keep that real UID for the native Trash operation.
                guard setenv("HOME", places.home.path, 1) == 0, setenv("CFFIXED_USER_HOME", places.home.path, 1) == 0,
                      setreuid(plan.uid, 0) == 0, seteuid(plan.uid) == 0 else { throw Issue("无法核验当前用户的废纸篓。") }
                let expected = try authorizedTrash(pin, entry, intent, places: places)
                guard seteuid(0) == 0 else { throw Issue("系统未授予文件移动权限。") }
                let actual = try nativeTrash(for: entry.url, places: places)
                guard actual.path == expected.path, pin.current?.path == entry.url.path else { throw Issue("文件或废纸篓位置已变化。") }
                var destination: NSURL?, error: NSError?
                guard MCTrashReference(pin.identity, entry.url.path, &destination, &error), let destination else {
                    throw error ?? Issue("系统未能将项目移入废纸篓。")
                }
                let moved = destination.filePathURL ?? (destination as URL)
                guard moved.parent.path == places.trash.path else { throw Issue("请在废纸篓核对本次移动。") }
                reply = .success(moved.path)
            }
        } catch { reply = .failure(Recycling.guidance(error)) }
        if let data = try? JSONEncoder().encode(reply) { print(data.base64EncodedString()) }
    }

    private static func nativeTrash(for source: URL, places: Places) throws -> URL {
        let url = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: source, create: false)
        guard url.path == places.trash.path, FS.info(url)?.st_uid == getuid(),
              FS.directory(url), SafetyGuard(places: places).sameDisk(url) else {
            throw Issue("系统返回的废纸篓与当前用户不符，已保留原件。")
        }
        return url
    }

    static func authorizedTrash(_ pin: PinnedItem, _ entry: Entry, _ intent: Intent, places: Places) throws -> URL {
        let owner: URL
        switch (intent, entry.origin) {
        case let (.uninstall(app), .application) where app.within(places.appRoots[0]): owner = app
        case let (.uninstall(app), .residue), let (.cache(app), .residue): owner = app
        default: throw Issue("此项不属于已确认的授权卸载范围。")
        }
        guard pin.originalPath == entry.url.path, pin.current?.path == pin.originalPath,
              SafetyGuard(places: places).canSelect(entry) else { throw Issue("所选项目已变化或受到核心保护。") }
        var catalog = Catalog(places, forAction: true, including: owner)
        if entry.origin == .residue(owner, .groups) { catalog = catalog.checkingGroups(for: owner) }
        if entry.origin != .application, Scanner(places).candidate(owner, .application) == nil { throw Issue("所属软件未通过安全核验。") }
        try Actions(places).verify(entry, intent: intent, catalog: catalog)
        if places.simulated { return places.trash }
        return try nativeTrash(for: entry.url, places: places)
    }
}
