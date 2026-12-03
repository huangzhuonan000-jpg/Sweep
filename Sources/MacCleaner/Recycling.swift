import AppKit
import Darwin
import DiskWalk

struct PinnedItem: Codable, Sendable {
    let identity: String, originalPath: String
    init?(_ url: URL) {
        guard let reference = CFURLCreateFileReferenceURL(nil, url as CFURL, nil)?.takeRetainedValue(),
              CFURLIsFileReferenceURL(reference), let string = CFURLGetString(reference) as String?,
              let path = URLComponents(string: string)?.path, path.hasPrefix("/.file/id="),
              let physical = CFURLCreateFilePathURL(nil, reference, nil)?.takeRetainedValue() else { return nil }
        identity = string
        originalPath = (physical as URL).path
    }
    var current: URL? {
        guard let reference = CFURLCreateWithString(nil, identity as CFString, nil),
              let path = CFURLCreateFilePathURL(nil, reference, nil)?.takeRetainedValue() else { return nil }
        return path as URL
    }
}

enum Recycling {
    static func workspace(_ reference: PinnedItem) async throws -> URL {
        // The callback can contain a valid move even when Finder also supplies an error.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.main.async {
                MCRecycleReference(reference.identity, reference.originalPath) { destination, error in
                    if let destination {
                        continuation.resume(returning: (destination as NSURL).filePathURL ?? destination)
                    } else {
                        continuation.resume(throwing: error ?? NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError))
                    }
                }
            }
        }
    }

    static func errors(_ error: Error) -> [NSError] {
        var result = [error as NSError]
        while result.count < 6, let child = result.last?.userInfo[NSUnderlyingErrorKey] as? NSError,
              !result.contains(where: { $0 === child }) { result.append(child) }
        return result
    }
    static func cancelled(_ errors: [NSError]) -> Bool {
        errors.contains { ($0.domain == NSCocoaErrorDomain && $0.code == NSUserCancelledError)
            || ($0.domain == NSOSStatusErrorDomain && [-128, -60006].contains($0.code)) }
    }
    static func busy(_ errors: [NSError]) -> Bool {
        errors.contains { ($0.domain == NSPOSIXErrorDomain && [Int(EBUSY), Int(ETXTBSY)].contains($0.code))
            || ($0.domain == NSOSStatusErrorDomain && $0.code == -47) }
    }
    static func permission(_ errors: [NSError]) -> Bool {
        errors.contains { ($0.domain == NSCocoaErrorDomain && [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains($0.code))
            || ($0.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains($0.code))
            || ($0.domain == NSOSStatusErrorDomain && [-54, -61, -5000, -10004, -1743].contains($0.code)) }
    }
    static func shouldAskFinder(_ error: Error, entry: Entry, places: Places) -> Bool {
        let errors = errors(error)
        guard !cancelled(errors), !busy(errors) else { return false }
        if permission(errors) { return true }
        guard entry.origin == .application, entry.url.within(places.appRoots[0]),
              FS.info(entry.url)?.st_uid == 0 || FS.physical(entry.url.child("Contents/_MASReceipt/receipt")) else { return false }
        // AppKit can omit or wrap the error for receipt-bearing or root-owned apps.
        // The caller checks the pin and the complete policy again before retrying.
        return true
    }
    static func shouldAskAdministrator(_ error: Error, entry: Entry, places: Places) -> Bool {
        let chain = errors(error)
        guard !chain.contains(where: { $0.domain == NSOSStatusErrorDomain && [-1743, -43].contains($0.code) }),
              !cancelled(chain), !busy(chain) else { return false }
        switch entry.origin {
        case .application: guard entry.url.within(places.appRoots[0]) else { return false }
        case .residue: break
        default: return false
        }
        return permission(chain) || (chain.contains { $0.domain == NSOSStatusErrorDomain && $0.code == -10000 }
                                     && shouldAskFinder(error, entry: entry, places: places))
    }
    static func guidance(_ error: Error) -> String {
        let chain = errors(error)
        if cancelled(chain) { return "已取消授权。准备好后可以重新选择。" }
        if chain.contains(where: { $0.domain == NSOSStatusErrorDomain && $0.code == -1743 }) {
            return "请在「系统设置 → 隐私与安全性 → 自动化」允许 Sweep 控制访达，再试一次。"
        }
        if permission(chain) { return "macOS 拒绝了文件操作。沙盒资料请检查「完全磁盘访问权限」，应用本体请检查「隐私与安全性 → App 管理」并重新打开 Sweep。" }
        if busy(chain) { return "文件正在使用，请先退出该软件再试。" }
        if chain.contains(where: { $0.domain == NSOSStatusErrorDomain && $0.code == -43 }) { return "文件位置已变化，请重新扫描。" }
        return error.localizedDescription
    }

    // osascript cannot coerce /.file/id=… directly to an alias on all macOS
    // releases. Make a Finder alias and verify its native identity inside the script.
    static let aliasHandler = """
    use framework "Foundation"
    use scripting additions
    on pinnedAlias(expectedPath, expectedID)
        set targetItem to (POSIX file expectedPath) as alias
        set actualPath to POSIX path of targetItem
        if actualPath ends with "/" then set actualPath to text 1 thru -2 of actualPath
        if actualPath is not expectedPath then error number -43
        set actualURL to current application's NSURL's fileURLWithPath:actualPath
        set actualRef to actualURL's fileReferenceURL()
        if actualRef is missing value then error number -43
        if (actualRef's absoluteString() as text) is not expectedID then error number -43
        return targetItem
    end pinnedAlias
    """

    static func finder(_ reference: PinnedItem) throws -> URL {
        // Pass the pinned file ID as argv. Finder owns Trash/Put Back and authentication.
        guard reference.current?.path == reference.originalPath else { throw Issue("文件位置已变化，请重新扫描。") }
        let script = aliasHandler + "\n" + """
        on run argv
            try
                set targetItem to my pinnedAlias(item 1 of argv, item 2 of argv)
                tell application id "com.apple.finder" to set movedItem to delete targetItem
                return POSIX path of (movedItem as alias)
            on error errText number errNumber
                return "SWEEP_ERROR " & errNumber
            end try
        end run
        """
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, "--", reference.originalPath, reference.identity]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var result = String(decoding: data, as: UTF8.self)
        if result.hasSuffix("\n") { result.removeLast() }
        if result.hasPrefix("SWEEP_ERROR "), let code = Int(result.dropFirst("SWEEP_ERROR ".count)) {
            throw NSError(domain: NSOSStatusErrorDomain, code: code)
        }
        guard process.terminationStatus == 0, result.hasPrefix("/") else { throw Issue("访达未返回移入结果，请检查废纸篓。") }
        return URL(fileURLWithPath: result)
    }
}
