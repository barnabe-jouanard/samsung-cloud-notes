import Darwin
import Foundation
import SQLite3

/// Only failures involving the live Notes store should suggest changing its privacy settings.
struct AppleNotesAccess {
    let path: String
    static let folder = "Library/Group Containers/group.com.apple.notes"
    static let guidance = """
        If macOS prompts to allow access to data from other apps, allow it; or check System Settings → Privacy & Security → Files & Folders for Samsung Cloud Notes. \
        If macOS offers a folder choice, allow only the Apple Notes folder shown below. \
        If folder-specific access is unavailable, enable Full Disk Access for Samsung Cloud Notes (or leave Apple Notes sync off).
        ~/\(folder)
        """

    enum Failure: LocalizedError {
        case denied, missing

        var errorDescription: String? {
            switch self {
            case .denied: return "Access to the Apple Notes folder was denied. " + AppleNotesAccess.guidance
            case .missing: return "The Apple Notes database was not found. Open Notes once, then try again."
            }
        }
    }

    private var live: Bool { path == AppleNoteStore.defaultPath }

    private static func denied(_ code: Int32) -> Bool { code == EACCES || code == EPERM }

    /// Check access before quitting Notes. Never create, truncate or write the database here.
    func checkDatabase(writing: Bool) throws {
        _ = try checkFile("", writing: writing)
    }

    private func checkFile(_ suffix: String, writing: Bool) throws -> Bool {
        let fd = Darwin.open(path + suffix, (writing ? O_RDWR : O_RDONLY) | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT && !suffix.isEmpty { return false }
            if live && code == ENOENT { throw Failure.missing }
            if live && Self.denied(code) { throw Failure.denied }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        Darwin.close(fd)
        return true
    }

    /// Apply to operations inside the Notes folder only, never to app caches, drafts or backup destinations.
    func fileError(_ error: Error) -> Error {
        guard live else { return error }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, Self.denied(Int32(ns.code)) { return Failure.denied }
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError { return Failure.denied }
            if let cause = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
               cause.domain == NSPOSIXErrorDomain, Self.denied(Int32(cause.code)) { return Failure.denied }
        }
        return error
    }

    func modificationDates() throws -> [Date?] {
        try ["", "-wal"].map { suffix in
            do {
                return try FileManager.default.attributesOfItem(atPath: path + suffix)[.modificationDate] as? Date
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                if !suffix.isEmpty { return nil }
                if live { throw Failure.missing }
                throw error
            } catch { throw fileError(error) }
        }
    }

    func copyDatabase(to directory: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            guard try checkFile(suffix, writing: false) else { continue }
            let target = directory.appendingPathComponent("NoteStore.sqlite" + suffix)
            do { try FileManager.default.copyItem(atPath: path + suffix, toPath: target.path) }
            catch let error as CocoaError where error.code == .fileReadNoPermission { throw fileError(error) }
            catch { throw NotesError.message("Could not back up the Apple Notes database. " + error.localizedDescription) }
        }
    }

    /// SQLite's last system error can outlive the I/O failure that set it. Ignore it for unrelated SQL errors.
    func databaseError(code: Int32, system: Int32, message: String) -> Error {
        let primary = code & 0xff
        let ioFailure = [SQLITE_CANTOPEN, SQLITE_IOERR, SQLITE_READONLY].contains(primary)
        if live && (primary == SQLITE_PERM || (ioFailure && Self.denied(system))) {
            return Failure.denied
        }
        if live && primary == SQLITE_CANTOPEN && system == ENOENT { return Failure.missing }
        return NotesError.message("Apple Notes database error (SQLite \(code)): \(message)")
    }
}

extension AppleNotesSelfTest {
    static func accessChecks() throws {
        // Classify synthetic errors only. All actual file operations below use a temporary directory.
        let store = AppleNotesAccess(path: AppleNoteStore.defaultPath)
        func failure(_ code: Int32, _ system: Int32) -> Error {
            store.databaseError(code: code, system: system, message: "fixture")
        }
        let denied = AppleNotesAccess.Failure.denied
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                              userInfo: [NSUnderlyingErrorKey: POSIXError(.EPERM)])
        guard failure(SQLITE_CANTOPEN, EACCES) as? AppleNotesAccess.Failure == denied,
              failure(SQLITE_IOERR, EPERM) as? AppleNotesAccess.Failure == denied,
              failure(SQLITE_READONLY, EACCES) as? AppleNotesAccess.Failure == denied,
              failure(SQLITE_CANTOPEN, ENOENT) as? AppleNotesAccess.Failure == .missing,
              store.fileError(wrapped) as? AppleNotesAccess.Failure == denied,
              store.fileError(CocoaError(.fileWriteNoPermission)) as? AppleNotesAccess.Failure == denied,
              denied.localizedDescription.contains("~/Library/Group Containers/group.com.apple.notes") else {
            throw NotesError.message("Apple Notes access errors were misclassified.")
        }
        for (code, system) in [(SQLITE_CANTOPEN, 0), (SQLITE_IOERR, EIO), (SQLITE_READONLY, EROFS),
                               (SQLITE_BUSY, EACCES), (SQLITE_CORRUPT, EPERM), (SQLITE_FULL, ENOSPC)] {
            guard failure(code, system).localizedDescription.contains("fixture") else {
                throw NotesError.message("Lost the original SQLite error \(code).")
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scnotes-access-" + UUID().uuidString)
        let backup = root.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("NoteStore.sqlite")
        let copy = AppleNotesAccess(path: url.path)
        guard (try? copy.checkDatabase(writing: true)) == nil, !FileManager.default.fileExists(atPath: url.path),
              !(copy.fileError(POSIXError(.EACCES)) is AppleNotesAccess.Failure) else {
            throw NotesError.message("The access check created a file or suggested live permissions for a copy.")
        }
        let bytes = Data("Invalid SQLite fixture".utf8)
        try bytes.write(to: url)
        try copy.checkDatabase(writing: true)
        try copy.copyDatabase(to: backup)
        guard try Data(contentsOf: backup.appendingPathComponent("NoteStore.sqlite")) == bytes,
              try copy.modificationDates()[1] == nil else {
            throw NotesError.message("Backup failed with absent optional SQLite files.")
        }
        do {
            let database = try SQLiteDatabase(path: url.path, readOnly: true)
            try database.rows("SELECT * FROM sqlite_master")
            throw NotesError.message("An invalid SQLite database was accepted.")
        } catch where error.localizedDescription.contains("SQLite \(SQLITE_NOTADB)") {}
        print("Apple Notes permission, missing file, backup and SQLite error checks passed.")
    }
}
