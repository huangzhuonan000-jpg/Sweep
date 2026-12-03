import Foundation
import Darwin

enum ItemRestriction {
    static let core = "核心保护"
    static let fullDisk = "需完全磁盘访问权限"
    static let unreadable = "无法完整核验"
    static let filePermission = "文件读取权限不足"
}

enum DiskAccess: Equatable, Sendable {
    case unknown, readable, restricted

    enum Reading { case open, denied, unavailable }

    // Opening the directory and reading one directory entry tests enumeration.
    // No file contents, TCC database, filenames or probe results are persisted.
    static func reading(_ url: URL, places: Places) -> Reading {
        guard url.within(places.home), FS.physical(url.parent) else { return .unavailable }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return errno == EPERM ? .denied : .unavailable }
        guard st.st_mode & S_IFMT == S_IFDIR, st.st_dev == FS.info(places.home)?.st_dev else { return .unavailable }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == EPERM ? .denied : .unavailable }
        guard let dir = fdopendir(fd) else { close(fd); return .unavailable }
        defer { closedir(dir) }
        errno = 0
        if readdir(dir) != nil || errno == 0 { return .open }
        return errno == EPERM ? .denied : .unavailable
    }

    static func probe(_ places: Places, read: (URL, Places) -> Reading = reading) -> Self {
        // The two shelf roots can be listable without access to their children.
        // Mail and Trash also exercise protected directory enumeration.
        let shelves = [places.library.child("Containers"), places.library.child("Group Containers")]
        let protected = [places.trash, places.library.child("Mail")]
        var verified = false
        for url in shelves + protected {
            switch read(url, places) {
            case .denied: return .restricted
            case .open: if protected.contains(url) { verified = true }
            case .unavailable: break
            }
        }
        return verified ? .readable : .unknown
    }

    // Some app-data policies allow listing a container while denying access to
    // its OS-owned metadata. Test an open only, without reading any payload.
    static func containerReadError(_ url: URL) -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        let item = openat(fd, ".com.apple.containermanagerd.metadata.plist", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard item >= 0 else { return errno == ENOENT ? 0 : errno }
        close(item)
        return 0
    }

    static func sandboxShelf(_ origin: Origin) -> Bool {
        guard case let .residue(_, shelf) = origin else { return false }
        return shelf == .containers || shelf == .groups
    }

    static func reason(_ code: Int32, origin: Origin) -> String {
        if code == EPERM && sandboxShelf(origin) { return ItemRestriction.fullDisk }
        if code == EACCES { return ItemRestriction.filePermission }
        return ItemRestriction.unreadable
    }

    static func reason(_ error: Error, origin: Origin, access: Self) -> String {
        let errors = Recycling.errors(error)
        if let posix = errors.first(where: { $0.domain == NSPOSIXErrorDomain }) {
            return reason(Int32(clamping: posix.code), origin: origin)
        }
        if sandboxShelf(origin), access == .restricted,
           errors.contains(where: { $0.domain == NSCocoaErrorDomain && $0.code == NSFileReadNoPermissionError }) {
            return ItemRestriction.fullDisk
        }
        return ItemRestriction.unreadable
    }
}
