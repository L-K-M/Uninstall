import Darwin
import Foundation

struct TrashRecoveryRecord: Codable, Identifiable, Sendable {
    let id: UUID
    let original: URL
    let trash: URL
    let itemIdentity: FileIdentity
    let originalParentIdentity: FileIdentity
    let trashParentIdentity: FileIdentity
    let movedAt: Date
}

enum TrashRecovery {
    struct OriginalLocation {
        let url: URL
        let itemIdentity: FileIdentity
        let parentIdentity: FileIdentity
    }

    static func capture(_ url: URL, identity: FileIdentity) -> OriginalLocation? {
        let parent = url.deletingLastPathComponent()
        guard url.isFileURL, AppScanner.isDirectPath(parent),
              let parentIdentity = AppScanner.fileIdentity(at: parent),
              parentIdentity.device == identity.device else { return nil }
        return OriginalLocation(url: url, itemIdentity: identity, parentIdentity: parentIdentity)
    }

    static func record(
        _ location: OriginalLocation,
        trash: URL?,
        trashDirectory: (URL) -> URL? = userTrashDirectory
    ) -> TrashRecoveryRecord? {
        guard let trash, trash.isFileURL, AppScanner.isDirectPath(trash),
              AppScanner.fileIdentity(at: trash) == location.itemIdentity
        else { return nil }

        let originalParent = location.url.deletingLastPathComponent()
        let trashParent = trash.deletingLastPathComponent()
        guard let expected = trashDirectory(originalParent),
              expected.resolvingSymlinksInPath().path == trashParent.resolvingSymlinksInPath().path,
              let trashIdentity = AppScanner.fileIdentity(at: trashParent),
              trashIdentity.device == location.parentIdentity.device
        else { return nil }

        return TrashRecoveryRecord(id: UUID(), original: location.url, trash: trash,
                                   itemIdentity: location.itemIdentity,
                                   originalParentIdentity: location.parentIdentity,
                                   trashParentIdentity: trashIdentity, movedAt: Date())
    }

    static func putBack(
        _ record: TrashRecoveryRecord,
        trashDirectory: (URL) -> URL? = userTrashDirectory
    ) throws {
        let originalParent = record.original.deletingLastPathComponent()
        let trashParent = record.trash.deletingLastPathComponent()
        let originalName = record.original.lastPathComponent
        let trashName = record.trash.lastPathComponent
        let unsafe = ["", ".", "..", "/"]
        guard record.original.isFileURL, record.trash.isFileURL,
              !unsafe.contains(originalName), !unsafe.contains(trashName),
              let expected = trashDirectory(originalParent),
              expected.resolvingSymlinksInPath().path == trashParent.resolvingSymlinksInPath().path,
              AppScanner.isDirectPath(originalParent), AppScanner.isDirectPath(trashParent)
        else { throw RestoreError.changedLocation }

        let from = try openDirectory(trashParent, expected: record.trashParentIdentity)
        defer { close(from) }
        let to = try openDirectory(originalParent, expected: record.originalParentIdentity)
        defer { close(to) }

        var item = stat()
        guard fstatat(from, trashName, &item, AT_SYMLINK_NOFOLLOW) == 0,
              item.st_mode & mode_t(S_IFMT) != mode_t(S_IFLNK),
              FileIdentity(item) == record.itemIdentity
        else { throw RestoreError.changedItem }

        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        guard renameatx_np(from, trashName, to, originalName, flags) == 0 else {
            let code = errno
            if code == EEXIST || code == ENOTEMPTY { throw RestoreError.occupied }
            throw fileError(code)
        }
    }

    private static func openDirectory(_ url: URL, expected: FileIdentity) throws -> Int32 {
        // Lookup and rename need directory search access without reading directory contents.
        let fd = open(url.path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fileError(errno) }

        var info = stat()
        guard fstat(fd, &info) == 0, FileIdentity(info) == expected else {
            close(fd)
            throw RestoreError.changedLocation
        }
        return fd
    }

    private static func fileError(_ code: Int32) -> any Error {
        if code == EPERM || code == EACCES { return RestoreError.accessDenied }
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func userTrashDirectory(for location: URL) -> URL? {
        try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                     appropriateFor: location, create: false)
    }

    private enum RestoreError: LocalizedError {
        case changedLocation
        case changedItem
        case occupied
        case accessDenied

        var errorDescription: String? {
            switch self {
            case .changedLocation: "The original folder or Trash location changed."
            case .changedItem: "The item in the Trash changed or is no longer there."
            case .occupied: "Another item already occupies the original path."
            case .accessDenied: "macOS denied access. Reveal the item in Finder and choose Put Back."
            }
        }
    }
}
